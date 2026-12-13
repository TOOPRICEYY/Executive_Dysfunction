#include "Workspace.h"
#include "Policy.h"
#include <algorithm>
#include <array>
#include <bitset>
#include <cctype>
#include <codecvt>
#include <ctime>
#include <iomanip>
#include <locale>
#include <memory>
#include <optional>
#include <random>
#include <set>
#include <sstream>
#include <stdexcept>

namespace holdfast {
namespace {
void Require(bool condition, const char* message) { if (!condition) throw std::runtime_error(message); }
void RequireChallengeActive(bool condition, const char* message) { if (!condition) throw ChallengeEndedError(message); }
bool Integer(const Json& value, int min, int max) { return value.is_number_integer() && value >= min && value <= max; }
// Counts UTF-16 code units (matching JavaScript String.prototype.length) and rejects invalid UTF-8.
std::optional<size_t> Utf16Length(const std::string& text) {
    size_t units = 0;
    const size_t n = text.size();
    for (size_t i = 0; i < n;) {
        const unsigned char b0 = static_cast<unsigned char>(text[i]);
        if (b0 < 0x80) {
            ++units; ++i;
        } else if ((b0 & 0xE0) == 0xC0) {
            if (i + 1 >= n) return std::nullopt;
            const unsigned char b1 = static_cast<unsigned char>(text[i + 1]);
            if ((b1 & 0xC0) != 0x80) return std::nullopt;
            const uint32_t cp = ((b0 & 0x1Fu) << 6) | (b1 & 0x3Fu);
            if (cp < 0x80) return std::nullopt;
            ++units; i += 2;
        } else if ((b0 & 0xF0) == 0xE0) {
            if (i + 2 >= n) return std::nullopt;
            const unsigned char b1 = static_cast<unsigned char>(text[i + 1]);
            const unsigned char b2 = static_cast<unsigned char>(text[i + 2]);
            if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80) return std::nullopt;
            const uint32_t cp = ((b0 & 0x0Fu) << 12) | ((b1 & 0x3Fu) << 6) | (b2 & 0x3Fu);
            if (cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF)) return std::nullopt;
            ++units; i += 3;
        } else if ((b0 & 0xF8) == 0xF0) {
            if (i + 3 >= n) return std::nullopt;
            const unsigned char b1 = static_cast<unsigned char>(text[i + 1]);
            const unsigned char b2 = static_cast<unsigned char>(text[i + 2]);
            const unsigned char b3 = static_cast<unsigned char>(text[i + 3]);
            if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80) return std::nullopt;
            const uint32_t cp = ((b0 & 0x07u) << 18) | ((b1 & 0x3Fu) << 12) | ((b2 & 0x3Fu) << 6) | (b3 & 0x3Fu);
            if (cp < 0x10000 || cp > 0x10FFFF) return std::nullopt;
            units += 2; i += 4;
        } else {
            return std::nullopt;
        }
    }
    return units;
}
std::string Text(const Json& value, size_t max = 256) {
    Require(value.is_string(), "Expected text.");
    auto text = value.get<std::string>();
    Require(text.size() <= max * 4 && text.find('\0') == std::string::npos, "Text is too long or contains a null character.");
    const auto units = Utf16Length(text);
    Require(units.has_value() && *units <= max, "Text is too long or contains invalid characters.");
    return text;
}
std::string Fold(std::string value) { for (auto& c : value) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c))); return value; }
std::string NormalizedPassage(const std::string& value) {
    std::istringstream input(value); std::string word, result;
    while (input >> word) { if (!result.empty()) result += ' '; result += Fold(word); }
    return result;
}
int Delay(const Json& policy) { return policy.at("kind") == "passage" || policy.at("kind") == "none" ? 0 : policy.at("delayDays").get<int>(); }
void ValidateChange(const Json& p) {
    const std::set<std::string> kinds{"none", "passage", "delay", "checkpoints"};
    Require(kinds.contains(Text(p.at("kind"))) && Integer(p.at("words"), 20, 300)
        && Integer(p.at("delayDays"), 0, 365), "Invalid change policy.");
}
void ValidateGroup(const Json& g) {
    Require(!Text(g.at("id"), 80).empty() && !Text(g.at("name"), 120).empty(), "A group needs an ID and name.");
    Require(g.at("enabled").is_boolean(), "Invalid enabled value.");
    ValidateChange(g.at("changePolicy"));
    const auto& t = g.at("temporaryPolicy");
    Require(t.at("allowed").is_boolean() && Integer(t.at("words"), 20, 300)
        && Integer(t.at("maximumMinutes"), 1, 480)
        && (t.at("resetDays").is_null() || Integer(t.at("resetDays"), 1, 365)), "Invalid temporary access policy (1 to 480 minutes, 20 to 300 words).");
    Require(!t.contains("waitMinutes") || Integer(t.at("waitMinutes"), 0, 1440), "Invalid temporary access wait (0 to 1440 minutes).");
    const auto& schedule = g.at("schedule");
    Require(schedule.at("mode") == "allow" || schedule.at("mode") == "block", "Invalid window mode.");
    Require(schedule.at("slots").is_array() && schedule.at("slots").size() <= 128, "Too many schedule windows.");
    for (const auto& s : schedule.at("slots")) {
        Text(s.at("id"), 80);
        Require(s.at("weekdays").is_array() && !s.at("weekdays").empty() && s.at("weekdays").size() <= 7
            && Integer(s.at("startMinutes"), 0, 1439) && Integer(s.at("endMinutes"), 0, 1440), "Invalid time window.");
        for (const auto& d : s.at("weekdays")) Require(Integer(d, 1, 7), "Invalid weekday.");
    }
    Require(g.at("domains").is_array() && g.at("domains").size() <= 256, "Invalid domains.");
    // Never silently turn a website request into an application-only rule.
    Require(g.at("domains").empty(), "Website filtering is not implemented by the Windows service. Select applications instead; no website rule was saved.");
    Require(g.at("applications").is_array() && g.at("applications").size() <= ED_GUARD_MAX_RULES, "Too many applications.");
    auto wire = std::make_unique<ED_GUARD_POLICY>();
    wire->version = ED_GUARD_POLICY_VERSION; wire->revision = 1; wire->issuedAtUnixSeconds = 100; wire->validUntilUnixSeconds = 200;
    std::wstring_convert<std::codecvt_utf8_utf16<char16_t>, char16_t> codec;
    for (const auto& app : g.at("applications")) {
        const auto path = codec.from_bytes(Text(app, ED_GUARD_MAX_PATH_CHARS * 4));
        Require(path.size() < ED_GUARD_MAX_PATH_CHARS, "Application path is too long.");
        auto& rule = wire->rules[wire->ruleCount++];
        for (size_t i = 0; i < path.size(); ++i) rule.path[i] = static_cast<ED_GUARD_CHAR>(path[i]);
    }
    Require(ValidatePolicy(*wire, sizeof(*wire), 100, 0).valid, "An application path is invalid, duplicated, or protected.");
    Require(!g.at("enabled").get<bool>() || !g.at("applications").empty(), "Choose at least one application before enabling this group.");
}
bool Superset(const Json& larger, const Json& smaller) {
    std::set<std::string> values;
    for (const auto& v : larger) values.insert(Fold(v.get<std::string>()));
    for (const auto& v : smaller) if (!values.contains(Fold(v.get<std::string>()))) return false;
    return true;
}
bool PolicyStricter(const Json& old, const Json& next) {
    if (old.at("kind") == "none") return true;
    return next.at("kind") != "none" && Delay(next) >= Delay(old) && next.at("words") >= old.at("words")
        && (old.at("kind") != "checkpoints" || next.at("kind") == "checkpoints");
}
// Saved data from before the cooling-off wait existed means no wait.
void DefaultWait(Json& g) {
    if (g.is_object() && g.contains("temporaryPolicy") && g.at("temporaryPolicy").is_object() && !g.at("temporaryPolicy").contains("waitMinutes")) g["temporaryPolicy"]["waitMinutes"] = 0;
}
int WaitMinutes(const Json& policy) { return policy.value("waitMinutes", 0); }
std::string Minutes(int64_t n) { return std::to_string(n) + (n == 1 ? " minute" : " minutes"); }
std::string Hours(int64_t n) { return std::to_string(n) + (n == 1 ? " hour" : " hours"); }
std::string DurationText(int64_t seconds) {
    const int64_t totalMinutes = std::max<int64_t>(1, (seconds + 59) / 60);
    if (totalMinutes < 60) return Minutes(totalMinutes);
    const int64_t hours = totalMinutes / 60, minutes = totalMinutes % 60;
    return minutes == 0 ? Hours(hours) : Hours(hours) + " " + Minutes(minutes);
}
Json Scalar(const Json& value) { Require(value.is_primitive(), "Expected a single value."); return value; }
Json Strings(const Json& value, size_t max) {
    Require(value.is_array(), "Expected a list.");
    Json result = Json::array();
    for (const auto& item : value) result.push_back(Text(item, max));
    return result;
}
// Rebuilt field by field: nothing the client sent beyond these values is stored.
Json CleanGroup(const Json& g) {
    const auto& schedule = g.at("schedule"); const auto& change = g.at("changePolicy"); const auto& temporary = g.at("temporaryPolicy");
    Require(schedule.at("slots").is_array(), "Invalid time window.");
    Json slots = Json::array();
    for (const auto& s : schedule.at("slots")) {
        Require(s.at("weekdays").is_array(), "Invalid weekday.");
        Json weekdays = Json::array();
        for (const auto& d : s.at("weekdays")) weekdays.push_back(Scalar(d));
        slots.push_back({{"id", Scalar(s.at("id"))}, {"weekdays", weekdays}, {"startMinutes", Scalar(s.at("startMinutes"))}, {"endMinutes", Scalar(s.at("endMinutes"))}});
    }
    Json temporaryPolicy{{"allowed", Scalar(temporary.at("allowed"))}, {"words", Scalar(temporary.at("words"))},
        {"maximumMinutes", Scalar(temporary.at("maximumMinutes"))}, {"resetDays", Scalar(temporary.at("resetDays"))}};
    if (temporary.contains("waitMinutes")) temporaryPolicy["waitMinutes"] = Scalar(temporary.at("waitMinutes"));
    Json result{{"id", Scalar(g.at("id"))}, {"name", Scalar(g.at("name"))}, {"enabled", Scalar(g.at("enabled"))},
        {"domains", Strings(g.at("domains"), 256)}, {"applications", Strings(g.at("applications"), ED_GUARD_MAX_PATH_CHARS * 4)},
        {"schedule", {{"mode", Scalar(schedule.at("mode"))}, {"slots", slots}}},
        {"changePolicy", {{"kind", Scalar(change.at("kind"))}, {"words", Scalar(change.at("words"))}, {"delayDays", Scalar(change.at("delayDays"))}}},
        {"temporaryPolicy", temporaryPolicy}};
    DefaultWait(result);
    return result;
}
// History is bounded by its serialized size as well as its count, so the
// saved file stays well under the service's 4 MiB limit. Oldest goes first.
constexpr size_t kHistoryBytes = 1024 * 1024;
void TrimHistory(Json& history) {
    size_t bytes = 0;
    for (const auto& entry : history) bytes += entry.dump().size() + 1;
    while (!history.empty() && (history.size() > 10000 || bytes > kHistoryBytes)) {
        bytes -= history.front().dump().size() + 1;
        history.erase(history.begin());
    }
}
// The temporary-access durations this host accepts (shared contract: minutes), each still
// within the group's maximum (at most 480) and its remaining session budget.
constexpr int kDurations[]{10, 30, 60, 120, 240, 480};
// Longest passage ever issued, as on Apple.
constexpr int kMaximumPassageWords = 38400;
// A request longer than an hour (120, 240 or 480 minutes) needs this many one-hour passages.
constexpr int kLongAccessPassageMultiplier = 2;
// Synthetic group for the global disable, as on Apple ("all blocks").
constexpr const char* kAllApplicationsGroupID = "00000000-0000-0000-0000-00000000E0E0";
Json Phase(const char* phase, int64_t at = 0) {
    Json result = Json::object(); result["phase"] = phase;
    if (at != 0) result["at"] = ISOTime(at);
    return result;
}
int64_t PauseUntil(const Json& doc, const std::string& id) {
    return doc.at("pauses").contains(id) ? doc.at("pauses").at(id).at("until").get<int64_t>() : 0;
}
// A pause is live (pending or open) until `until`; it unblocks only once open. Records without opensAt opened at grant.
int64_t PauseOpensAt(const Json& doc, const std::string& id) {
    return doc.at("pauses").contains(id) ? doc.at("pauses").at(id).value("opensAt", int64_t{0}) : 0;
}
bool PauseLive(const Json& doc, const std::string& id, int64_t now) { return PauseUntil(doc, id) > now; }
bool PauseOpen(const Json& doc, const std::string& id, int64_t now) { return PauseLive(doc, id, now) && PauseOpensAt(doc, id) <= now; }
std::string AlreadyScheduled(int64_t until, int64_t now) {
    return "Access is already scheduled. Request more after it ends in " + DurationText(until - now) + ".";
}
// Durations a request for this group would be granted right now: allowed, within the
// session maximum less what a live grant already used, and not leaving a gap after it.
Json Durations(const Json& doc, const Json& group, int64_t now) {
    Json result = Json::array();
    const auto& policy = group.at("temporaryPolicy");
    if (!policy.at("allowed").get<bool>()) return result;
    const auto id = group.at("id").get<std::string>();
    const bool live = PauseLive(doc, id, now);
    if (live && now + static_cast<int64_t>(WaitMinutes(policy)) * 60 > PauseUntil(doc, id)) return result;
    const int used = live ? doc.at("pauses").at(id).value("total", 0) : 0, maximum = policy.at("maximumMinutes").get<int>();
    for (const int minutes : kDurations) if (used + minutes <= maximum) result.push_back(minutes);
    return result;
}
int64_t UnlockWindowStart(const Json& unlock, const Json& policy) {
    const int days = Delay(policy);
    const int64_t defaultStart = unlock.at("started").get<int64_t>() + static_cast<int64_t>(days) * 86400;
    if (policy.at("kind") == "checkpoints") return unlock.value("completedAt", defaultStart);
    return defaultStart;
}
// Edit-unlock progress, using the same arithmetic as Workspace::Unlocked and the unlock passage.
Json UnlockState(const Json& doc, const Json& group, int64_t now) {
    const auto& policy = group.at("changePolicy");
    if (policy.at("kind") == "none") return Phase("unlocked");
    const auto id = group.at("id").get<std::string>();
    if (!doc.at("unlocks").contains(id) || doc.at("unlocks").at(id).at("policy") != policy) return Phase("idle");
    const auto& unlock = doc.at("unlocks").at(id);
    const int days = Delay(policy);
    const int64_t start = unlock.at("started").get<int64_t>();
    if (policy.at("kind") == "checkpoints") {
        const int count = unlock.at("confirmations").get<int>();
        if (count < days) {
            const int64_t due = start + static_cast<int64_t>(count + 1) * 86400;
            if (now < due) return Phase("waiting", due);
            return now <= due + 86400 ? Phase("confirmationDue", due + 86400) : Phase("cancelled");
        }
        const int64_t windowStart = UnlockWindowStart(unlock, policy);
        return now >= windowStart && now < windowStart + 86400 ? Phase("unlocked", windowStart + 86400) : Phase("idle");
    }
    const int64_t end = start + static_cast<int64_t>(days) * 86400;
    if (now < end) return Phase("waiting", end);
    return now >= end && now < end + 86400 ? Phase("unlocked", end + 86400) : Phase("idle");
}
}
std::string NewIdentifier() {
    std::random_device random; std::ostringstream output;
    output << std::hex << std::setfill('0');
    for (int i = 0; i < 4; ++i) output << std::setw(8) << static_cast<uint32_t>(random());
    return output.str();
}
std::string ISOTime(int64_t seconds) {
    const auto value = static_cast<std::time_t>(seconds); std::tm time{};
#ifdef _WIN32
    gmtime_s(&time, &value);
#else
    gmtime_r(&value, &time);
#endif
    std::ostringstream out; out << std::put_time(&time, "%Y-%m-%dT%H:%M:%SZ"); return out.str();
}
Json ParseBounded(const char* begin, const char* end) {
    // Parsing itself is iterative; containers past the limit are discarded
    // before any value is built, and the whole input is then refused.
    bool tooDeep = false;
    const Json::parser_callback_t limit = [&tooDeep](int depth, Json::parse_event_t, Json&) {
        if (depth <= MaxJsonDepth) return true;
        tooDeep = true;
        return false;
    };
    auto result = Json::parse(begin, end, limit);
    Require(!tooDeep && !result.is_discarded(), "The request nests too deeply.");
    return result;
}
Json Workspace::Empty() {
    return {{"schema", 1}, {"revision", uint64_t{1}}, {"enabled", false}, {"groups", Json::array()},
        {"pauses", Json::object()}, {"unlocks", Json::object()}, {"backoff", Json::object()}, {"history", Json::array()}};
}
Workspace::Workspace(Json document, Save save) : document_(std::move(document)), save_(std::move(save)) {
    Require(document_.at("schema") == 1 && document_.at("revision").is_number_integer() && document_.at("revision") > 0
        && document_.at("enabled").is_boolean() && document_.at("groups").is_array()
        && document_.at("groups").size() <= 256, "Invalid saved workspace. Recover its backup before changing rules.");
    for (auto& group : document_["groups"]) DefaultWait(group);
    std::set<std::string> ids;
    for (const auto& group : document_.at("groups")) { ValidateGroup(group); Require(ids.insert(group.at("id").get<std::string>()).second, "Duplicate saved group."); }
    for (const auto* key : {"pauses", "unlocks", "backoff"}) Require(document_.at(key).is_object(), "Invalid saved authorization state.");
    Require(document_.at("history").is_array() && document_.at("history").size() <= 10000, "Invalid saved history.");
}
void Workspace::Commit(Json next) {
    std::set<std::string> applications;
    for (const auto& group : next.at("groups")) for (const auto& path : group.at("applications")) applications.insert(Fold(path.get<std::string>()));
    Require(applications.size() <= ED_GUARD_MAX_RULES, "A workspace supports at most 256 distinct application paths.");
    next["revision"] = document_.at("revision").get<uint64_t>() + 1;
    TrimHistory(next["history"]);
    save_(next); // Atomic durable commit before acknowledging success or changing in-memory intent.
    document_ = std::move(next); challenges_.clear();
}
const Json& Workspace::Group(const std::string& id) const {
    for (const auto& g : document_.at("groups")) if (g.at("id") == id) return g;
    throw std::runtime_error("This blocking group no longer exists.");
}
bool Workspace::Scheduled(const Json& g, int weekday, int minute) {
    bool inside = false;
    for (const auto& s : g.at("schedule").at("slots")) {
        int start = s.at("startMinutes"), end = s.at("endMinutes");
        for (int d : s.at("weekdays")) {
            if (start < end) inside |= weekday == d && minute >= start && minute < end;
            else if (start == end) inside |= weekday == d;
            else inside |= (weekday == d && minute >= start) || (weekday == d % 7 + 1 && minute < end);
        }
    }
    return g.at("schedule").at("mode") == "allow" ? !inside : inside;
}
bool Workspace::SameOrStricter(const Json& old, const Json& next) {
    if (old.at("enabled").get<bool>() && !next.at("enabled").get<bool>()) return false;
    if (!Superset(next.at("applications"), old.at("applications")) || !Superset(next.at("domains"), old.at("domains"))) return false;
    if (!PolicyStricter(old.at("changePolicy"), next.at("changePolicy"))) return false;
    const auto& a = old.at("temporaryPolicy"); const auto& b = next.at("temporaryPolicy");
    if (b.at("allowed").get<bool>() && (!a.at("allowed").get<bool>() || b.at("words") < a.at("words")
        || b.at("maximumMinutes") > a.at("maximumMinutes") || WaitMinutes(b) < WaitMinutes(a)
        || (!a.at("resetDays").is_null() && (b.at("resetDays").is_null() || b.at("resetDays") < a.at("resetDays"))))) return false;
    for (int d = 1; d <= 7; ++d) for (int m = 0; m < 1440; ++m)
        if (Scheduled(old, d, m) && !Scheduled(next, d, m)) return false;
    return true;
}
bool Workspace::Unlocked(const Json& group, int64_t now) const {
    const auto& policy = group.at("changePolicy");
    if (policy.at("kind") == "none") return true;
    const auto id = group.at("id").get<std::string>();
    if (!document_.at("unlocks").contains(id)) return false;
    const auto& unlock = document_.at("unlocks").at(id);
    if (unlock.at("policy") != policy) return false;
    if (policy.at("kind") == "checkpoints" && unlock.at("confirmations").get<int>() < Delay(policy)) return false;
    const int64_t windowStart = UnlockWindowStart(unlock, policy);
    return now >= windowStart && now < windowStart + 86400;
}
int Workspace::PassageWords(const Json& group, int64_t now, int minutes) const {
    const auto id = group.at("id").get<std::string>(); const auto& policy = group.at("temporaryPolicy");
    int factor = 1;
    if (PauseLive(document_, id, now)) factor = 1 << std::min(11, document_.at("pauses").at(id).at("grants").get<int>());
    if (!policy.at("resetDays").is_null() && document_.at("backoff").contains(id)) {
        const auto& history = document_.at("backoff").at(id);
        if (now < history.at("started").get<int64_t>() + policy.at("resetDays").get<int64_t>() * 86400)
            factor = std::max(factor, std::min(1920, history.at("grants").get<int>()) + 1);
    }
    const int oneHour = std::min(kMaximumPassageWords, policy.at("words").get<int>() * factor);
    // An hour or less needs the one-hour passage; any longer request needs a fixed multiple of it.
    if (minutes <= 60) return oneHour;
    return std::min(kMaximumPassageWords, oneHour * kLongAccessPassageMultiplier);
}
Json Workspace::Challenge(const Json& command, int words, int64_t now, const std::string& title, const std::string& detail) {
    static constexpr const char* vocabulary[]{"river", "attention", "quiet", "return", "choice", "ground", "breathe", "time", "steady", "notice", "space", "patient", "present", "enough", "kind", "begin"};
    std::random_device random; std::string passage;
    for (int i = 0; i < words; ++i) { if (i) passage += ' '; passage += vocabulary[random() % std::size(vocabulary)]; }
    const auto id = NewIdentifier();
    if (challenges_.size() >= 16) challenges_.clear();
    constexpr int64_t lifetime = 30 * 60;
    challenges_[id] = {{"command", command}, {"words", words}, {"passage", passage}, {"expires", now + lifetime}, {"revision", document_.at("revision")}};
    const std::string standard = "Type the passage. You have 30 minutes; any saved policy change invalidates it. Blocking remains in force until the service accepts it.";
    return {{"challenge", {{"id", id}, {"title", title}, {"passage", passage}, {"expiresAt", ISOTime(now + lifetime)},
        {"detail", detail.empty() ? standard : detail + " " + standard}}}};
}
Json Workspace::ApplyChallenge(const Json& command, int64_t now) {
    const auto id = Text(command.at("challengeID"), 80);
    RequireChallengeActive(challenges_.contains(id), "This passage expired or was already used. Request a new one.");
    const auto challenge = challenges_.at(id);
    if (challenge.at("expires").get<int64_t>() <= now || challenge.at("revision") != document_.at("revision")) {
        challenges_.erase(id);
        throw ChallengeEndedError("Settings changed or the passage expired.");
    }
    Require(NormalizedPassage(Text(command.at("typed"), 400000)) == challenge.at("passage").get<std::string>(), "The passage does not match.");
    const auto& action = challenge.at("command"); const auto type = action.at("type").get<std::string>();
    auto next = document_;
    std::string message;
    if (type == "setEnforcement") {
        next["enabled"] = false; message = "Application blocking disabled. This was recorded in bypass history.";
        // The always-available fallback is never silent: each use is counted. No planned end, so a nominal minute.
        next["history"].push_back({{"id", NewIdentifier()}, {"groupID", kAllApplicationsGroupID},
            {"groupName", "All application blocks (enforcement disabled)"}, {"startedAt", ISOTime(now)}, {"endsAt", ISOTime(now + 60)}, {"reason", "unspecified"}});
    } else if (type == "requestGroupUnlock") {
        const auto groupID = action.at("groupID").get<std::string>(); const auto& group = Group(groupID); const auto& policy = group.at("changePolicy");
        auto unlock = next["unlocks"].value(groupID, Json::object());
        const int days = Delay(policy);
        bool restart = unlock.empty() || unlock.value("policy", Json()) != policy;
        if (!restart && policy.at("kind") == "checkpoints") {
            const int count = unlock.at("confirmations").get<int>();
            if (count >= days) {
                const int64_t windowStart = UnlockWindowStart(unlock, policy);
                restart = now >= windowStart + 86400;
                if (!restart) throw ChallengeEndedError("This group is already unlocked for editing.");
            } else {
                const int64_t started = unlock.at("started").get<int64_t>(), due = started + static_cast<int64_t>(count + 1) * 86400;
                // A missed checkpoint starts over.
                restart = now > due + 86400;
                if (!restart) RequireChallengeActive(now >= due, "The next confirmation is not due yet.");
            }
        } else if (!restart) restart = now >= unlock.at("started").get<int64_t>() + static_cast<int64_t>(days + 1) * 86400;
        if (restart) {
            unlock = {{"started", now}, {"confirmations", 0}, {"policy", policy}};
            if (policy.at("kind") == "checkpoints" && days == 0) unlock["completedAt"] = now;
        } else if (policy.at("kind") == "checkpoints") {
            const int nextCount = unlock.at("confirmations").get<int>() + 1;
            unlock["confirmations"] = nextCount;
            if (nextCount >= days) unlock["completedAt"] = now;
        }
        next["unlocks"][groupID] = unlock;
        const bool unlockedNow = days == 0 || (policy.at("kind") == "checkpoints" && unlock.at("confirmations").get<int>() >= days);
        message = unlockedNow ? "Editing is unlocked for 24 hours." : "Unlock request recorded. Blocking continues during the waiting period; daily policies require their checkpoints.";
    } else if (type == "requestTemporaryAccess") {
        const auto groupID = action.at("groupID").get<std::string>(); const auto& group = Group(groupID);
        RequireChallengeActive(group.at("temporaryPolicy").at("allowed").get<bool>(), "Temporary access is no longer allowed.");
        const int minutes = action.at("minutes");
        // Accept passages that are at least as long as currently required (e.g. if a live pause expired while typing).
        RequireChallengeActive(challenge.at("words").get<int>() >= PassageWords(group, now, minutes), "Passage length changed. Request a new passage.");
        const int wait = WaitMinutes(group.at("temporaryPolicy"));
        const auto existing = next["pauses"].value(groupID, Json::object()); const bool continuing = PauseLive(document_, groupID, now);
        // Time passes while typing: re-check that the wait would not leave a gap after the scheduled access.
        const int64_t previous = PauseUntil(document_, groupID), opening = now + static_cast<int64_t>(wait) * 60;
        if (continuing && opening > previous) throw ChallengeEndedError(AlreadyScheduled(previous, now));
        const int total = (continuing ? existing.at("total").get<int>() : 0) + minutes;
        RequireChallengeActive(total <= group.at("temporaryPolicy").at("maximumMinutes").get<int>(), "This allowance session would exceed its saved maximum.");
        // Stacking never opens earlier: a live pause keeps its opensAt and only extends its end.
        const int64_t opensAt = continuing ? PauseOpensAt(document_, groupID) : opening;
        const int64_t until = (continuing ? previous : opening) + static_cast<int64_t>(minutes) * 60;
        next["pauses"][groupID] = {{"opensAt", opensAt}, {"until", until}, {"total", total}, {"grants", continuing ? existing.at("grants").get<int>() + 1 : 1}};
        const auto& reset = group.at("temporaryPolicy").at("resetDays");
        if (!reset.is_null()) {
            auto history = next["backoff"].value(groupID, Json{{"started", now}, {"grants", 0}});
            if (now >= history.at("started").get<int64_t>() + reset.get<int64_t>() * 86400) history = {{"started", now}, {"grants", 0}};
            history["grants"] = std::min(38400, history.at("grants").get<int>() + 1); next["backoff"][groupID] = history;
        }
        next["history"].push_back({{"id", NewIdentifier()}, {"groupID", groupID}, {"groupName", group.at("name")},
            {"startedAt", ISOTime(std::max(now, opensAt))}, {"endsAt", ISOTime(until)}, {"reason", action.at("reason")}, {"reflection", action.at("reflection")}});
        message = wait > 0 ? "Temporary access opens in " + Minutes(wait) + " and lasts " + Minutes(minutes) + "."
            : "Temporary access granted for " + Minutes(minutes) + ".";
    } else throw std::runtime_error("Unknown passage action.");
    Commit(std::move(next)); return {{"message", message}};
}
Json Workspace::Handle(const Json& command, int64_t now, int weekday, int minute) {
    const auto type = Text(command.at("type"));
    if (type == "snapshot") return {{"snapshot", Snapshot(now, weekday, minute)}};
    Json reply;
    if (type == "submitChallenge") reply = ApplyChallenge(command, now);
    else {
        Require(command.at("revision") == std::to_string(document_.at("revision").get<uint64_t>()), "Settings changed. Close this dialog and refresh before saving.");
        if (type == "saveGroup") {
            auto group = CleanGroup(command.at("group")); ValidateGroup(group);
            auto next = document_; bool replaced = false;
            for (auto& old : next["groups"]) if (old.at("id") == group.at("id")) {
                Require(Unlocked(old, now) || SameOrStricter(old, group), "Unlock this group before weakening its restrictions.");
                old = group; replaced = true; break;
            }
            if (!replaced) { Require(next["groups"].size() < 256, "Maximum 256 groups."); next["groups"].push_back(group); }
            Commit(std::move(next)); reply["message"] = "Blocking group saved by the service.";
        } else if (type == "deleteGroup") {
            const auto id = Text(command.at("groupID")); const auto& group = Group(id);
            Require(Unlocked(group, now), "Unlock this group before deleting it.");
            auto next = document_;
            auto& groups = next["groups"]; groups.erase(std::remove_if(groups.begin(), groups.end(), [&](const auto& g){ return g.at("id") == id; }), groups.end());
            next["pauses"].erase(id); next["unlocks"].erase(id); Commit(std::move(next)); reply["message"] = "Blocking group deleted.";
        } else if (type == "setEnforcement") {
            Require(command.at("enabled").is_boolean(), "Invalid enforcement value.");
            if (command.at("enabled") == false && document_.at("enabled") == true) {
                // At least the default 80 words, and never less than the strictest enabled group's passage.
                int words = 80;
                for (const auto& g : document_.at("groups"))
                    if (g.at("enabled").get<bool>()) words = std::max(words, g.at("changePolicy").at("words").get<int>());
                return Challenge({{"type", "setEnforcement"}, {"enabled", false}}, words, now, "Disable application blocking",
                    "Turning blocking off is recorded in bypass history.");
            }
            auto next = document_; next["enabled"] = command.at("enabled"); Commit(std::move(next)); reply["message"] = "Application enforcement setting saved. Check the filter status for acknowledgement.";
        } else if (type == "requestTemporaryAccess") {
            const auto& group = Group(Text(command.at("groupID"))); const auto& policy = group.at("temporaryPolicy");
            Require(policy.at("allowed").get<bool>(), "This group's saved policy does not allow temporary access.");
            const int minutes = command.at("minutes").get<int>();
            Require(std::find(std::begin(kDurations), std::end(kDurations), minutes) != std::end(kDurations)
                && minutes <= policy.at("maximumMinutes").get<int>(), "Choose an allowed duration.");
            Require(command.at("reason") == "conscious" || command.at("reason") == "edulgence", "Choose the reason for this exception.");
            const auto reflectionText = Text(command.at("reflection"), 1120);
            std::istringstream reflection(reflectionText);
            std::string word; int count = 0; while (reflection >> word) ++count;
            Require(count >= 4, "Describe what this time is for in at least four words.");
            const auto id = group.at("id").get<std::string>(); const int wait = WaitMinutes(policy);
            const int64_t scheduled = PauseUntil(document_, id), opening = now + static_cast<int64_t>(wait) * 60;
            const bool live = PauseLive(document_, id, now);
            const int used = live ? document_.at("pauses").at(id).value("total", 0) : 0;
            Require(used + minutes <= policy.at("maximumMinutes").get<int>(), "This allowance session would exceed its saved maximum.");
            if (live && opening > scheduled) throw std::runtime_error(AlreadyScheduled(scheduled, now));
            // Only validated fields are kept with the passage.
            const Json action{{"type", "requestTemporaryAccess"}, {"groupID", id}, {"minutes", minutes},
                {"reason", command.at("reason").get<std::string>()}, {"reflection", reflectionText}};
            std::string detail;
            if (wait > 0) detail = live ? "These " + Minutes(minutes) + " extend your scheduled temporary access."
                : "Access opens " + Minutes(wait) + " after you finish the passage, then lasts " + Minutes(minutes) + ".";
            return Challenge(action, PassageWords(group, now, minutes), now, "Temporary access: " + group.at("name").get<std::string>(), detail);
        } else if (type == "requestGroupUnlock") {
            const auto& group = Group(Text(command.at("groupID")));
            if (Unlocked(group, now)) reply["message"] = "This group is already unlocked for editing.";
            else {
                const auto id = group.at("id").get<std::string>(); const auto& policy = group.at("changePolicy");
                if (document_.at("unlocks").contains(id)) {
                    const auto& unlock = document_.at("unlocks").at(id);
                    if (unlock.at("policy") == policy) {
                        const int days = Delay(policy);
                        const bool inProgress = policy.at("kind") != "checkpoints"
                            || unlock.at("confirmations").get<int>() < days;
                        if (inProgress) {
                            const auto due = unlock.at("started").get<int64_t>() + 86400 * (policy.at("kind") == "checkpoints" ? unlock.at("confirmations").get<int64_t>() + 1 : days);
                            if (now < due) return {{"message", "Blocking continues. The next unlock step is available in " + DurationText(due - now) + "."}};
                        }
                    }
                }
                return Challenge({{"type", "requestGroupUnlock"}, {"groupID", id}}, group.at("changePolicy").at("words").get<int>(), now, "Unlock group changes");
            }
        } else if (type == "cancelTemporaryAccess") {
            const auto id = Text(command.at("groupID")); Group(id);
            // Cancelling only strengthens, so a pending (not yet open) grant is cancelled without a passage. Counters are not refunded.
            const bool pending = PauseLive(document_, id, now) && !PauseOpen(document_, id, now);
            auto next = document_; next["pauses"].erase(id); Commit(std::move(next));
            reply["message"] = pending ? "Scheduled temporary access cancelled. Blocking continues." : "Temporary access ended. The normal schedule applies again.";
        } else throw std::runtime_error("This Windows capability is not available. No change was made.");
    }
    reply["snapshot"] = Snapshot(now, weekday, minute); return reply;
}
std::vector<std::string> Workspace::ActiveApplications(int64_t now, int weekday, int minute) const {
    std::set<std::string> paths;
    if (document_.at("enabled").get<bool>()) for (const auto& g : document_.at("groups")) {
        if (!g.at("enabled").get<bool>() || PauseOpen(document_, g.at("id").get<std::string>(), now) || !Scheduled(g, weekday, minute)) continue;
        for (const auto& path : g.at("applications")) paths.insert(Fold(path.get<std::string>()));
    }
    return {paths.begin(), paths.end()};
}
Json Workspace::Snapshot(int64_t now, int weekday, int minute) const {
    Json groups = Json::array();
    for (auto g : document_.at("groups")) {
        const auto id = g.at("id").get<std::string>();
        const auto until = PauseUntil(document_, id), opensAt = PauseOpensAt(document_, id);
        const bool open = PauseOpen(document_, id, now), pending = PauseLive(document_, id, now) && !open;
        const bool active = document_.at("enabled").get<bool>() && g.at("enabled").get<bool>(), scheduled = Scheduled(g, weekday, minute);
        g["temporaryPolicy"]["waitMinutes"] = WaitMinutes(g.at("temporaryPolicy"));
        g["temporaryPolicy"]["durations"] = Durations(document_, g, now);
        g["unlock"] = UnlockState(document_, g, now);
        // A pending grant never changes status: blocking continues through the wait.
        g["status"] = !active ? "disabled" : open ? "suspended" : scheduled ? "blocking" : "allowed";
        g["detail"] = !active ? "Application blocking disabled" : open ? "Temporarily suspended" : scheduled
            ? (pending ? "Blocking until scheduled temporary access opens" : std::string("Scheduled to block application networking")) : "Outside this group's blocking windows";
        if (open) g["suspendedUntil"] = ISOTime(until);
        if (pending) {
            g["accessOpensAt"] = ISOTime(opensAt);
            // "waiting" is a blocking state, so it is reported only while a block is in force (as on Apple).
            if (active && scheduled) g["now"] = {{"state", "waiting"}, {"changesAt", ISOTime(opensAt)},
                {"headline", "Access opens in " + DurationText(opensAt - now) + " \xC2\xB7 blocking until then"}};
        }
        g["canEdit"] = Unlocked(g, now);
        // The one-hour passage; longer durations need twice it (the UI multiplies).
        g["temporaryPassageWords"] = PassageWords(g, now);
        groups.push_back(std::move(g));
    }
    return {{"schema", 1}, {"platform", "windows"}, {"revision", std::to_string(document_.at("revision").get<uint64_t>())},
        {"capabilities", {"editGroups", "temporaryAccess", "pickApplications", "enforcementControl"}},
        {"enforcementEnabled", document_.at("enabled")},
        {"enforcement", {{"state", "unknown"}, {"title", "Waiting for filter acknowledgement"}, {"detail", "Application-network enforcement only. Website filtering and all-device sync are not available on Windows yet."}}},
        {"sync", {{"state", "unavailable"}, {"detail", "Stored securely on this Windows device. All-device lockdowns and retreats are unavailable until sync is connected."}}},
        {"groups", groups}, {"retreats", Json::array()}, {"bypasses", document_.at("history")}, {"lockdown", nullptr}};
}
}
