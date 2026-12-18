#include "Workspace.h"
#include "Policy.h"
#include <algorithm>
#include <array>
#include <bitset>
#include <cctype>
#include <cmath>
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
    // Absent in saved data means hall passes may pause this group.
    Require(!g.contains("hallPassAllowed") || g.at("hallPassAllowed").is_boolean(), "Invalid hall pass setting.");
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
    if (g.contains("hallPassAllowed")) result["hallPassAllowed"] = Scalar(g.at("hallPassAllowed"));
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
// Hall passes: a set number per rolling week on this device, each pausing chosen groups here only,
// with no passage and no wait, for at most eight hours. Stored only in this device's document:
// `hallPassesPerWeek` (absent: 2), `hallPassesPerWeekPending` ({value, effectiveAt}), `hallPassUses`
// (unix seconds of each use) and `hallPassActive` ({groupIDs, startedAt, endsAt, reason}).
constexpr int kHallPassDurations[]{30, 60, 120, 240, 480};
constexpr int kHallPassMaximumMinutes = 480;
constexpr int kHallPassDefaultPerWeek = 2;
constexpr int kHallPassMinimumReason = 20;
constexpr int kHallPassMaximumReason = 1000;
// A use counts for exactly 7 days; a raise of the per-week setting waits the same.
constexpr int64_t kHallPassWindow = 7 * 86400;
// A loosening of each delayed setting waits its own time: hall passes per week the full 7 days, the peek
// settings (length, time between, bonus cost duration) 4 days. A change already waiting keeps its recorded date.
constexpr int64_t kHallPassRaiseDelay = kHallPassWindow;
constexpr int64_t kPeekLooseningDelay = 4 * 86400;
constexpr size_t kHallPassUsesLimit = 64;
constexpr size_t kHallPassGroupsLimit = 256;
// Most groups one batch temporary-access request, or one add to a running access, may name.
constexpr size_t kBatchGroupsLimit = 16;
void ValidateHallPassState(const Json& doc) {
    Require(!doc.contains("hallPassesPerWeek") || Integer(doc.at("hallPassesPerWeek"), 0, 7), "Invalid saved hall pass setting.");
    if (doc.contains("hallPassesPerWeekPending")) {
        const auto& pending = doc.at("hallPassesPerWeekPending");
        Require(pending.is_object() && pending.contains("value") && Integer(pending.at("value"), 0, 7)
            && pending.contains("effectiveAt") && pending.at("effectiveAt").is_number_integer(), "Invalid saved hall pass setting.");
    }
    if (doc.contains("hallPassUses")) {
        const auto& uses = doc.at("hallPassUses");
        Require(uses.is_array() && uses.size() <= kHallPassUsesLimit, "Invalid saved hall passes.");
        for (const auto& used : uses) Require(used.is_number_integer(), "Invalid saved hall passes.");
    }
    if (doc.contains("hallPassActive")) {
        const auto& active = doc.at("hallPassActive");
        Require(active.is_object() && active.contains("groupIDs") && active.at("groupIDs").is_array() && !active.at("groupIDs").empty()
            && active.at("groupIDs").size() <= kHallPassGroupsLimit && active.contains("startedAt") && active.at("startedAt").is_number_integer()
            && active.contains("endsAt") && active.at("endsAt").is_number_integer() && active.contains("reason") && active.at("reason").is_string(), "Invalid saved hall pass.");
        for (const auto& id : active.at("groupIDs")) Require(id.is_string(), "Invalid saved hall pass.");
    }
}
// The per-week setting in force at `now`: a raise applies once its 7 days have passed.
int HallPassesPerWeek(const Json& doc, int64_t now) {
    if (doc.contains("hallPassesPerWeekPending")) {
        const auto& pending = doc.at("hallPassesPerWeekPending");
        if (now >= pending.at("effectiveAt").get<int64_t>()) return pending.at("value").get<int>();
    }
    return doc.contains("hallPassesPerWeek") ? doc.at("hallPassesPerWeek").get<int>() : kHallPassDefaultPerWeek;
}
// This device's uses still counting at `now` (each counts while now < usedAt + 7 days), oldest first.
std::vector<int64_t> HallPassUses(const Json& doc, int64_t now) {
    std::vector<int64_t> uses;
    if (doc.contains("hallPassUses")) for (const auto& used : doc.at("hallPassUses")) {
        const auto at = used.get<int64_t>();
        if (now < at + kHallPassWindow) uses.push_back(at);
    }
    std::sort(uses.begin(), uses.end());
    return uses;
}
// When the next used pass comes back: the use whose lapse first leaves fewer than perWeek counting.
int64_t HallPassNextBack(const std::vector<int64_t>& uses, int perWeek) {
    const size_t k = uses.size() > static_cast<size_t>(perWeek) ? uses.size() - static_cast<size_t>(perWeek) : 0;
    return uses.at(k) + kHallPassWindow;
}
// A pass never lasts more than eight hours after it started, whatever its stored end says.
int64_t HallPassStoredEnd(const Json& active) {
    const int64_t started = active.at("startedAt").get<int64_t>();
    return std::min(active.at("endsAt").get<int64_t>(), started + static_cast<int64_t>(kHallPassMaximumMinutes) * 60);
}
// The running pass's end, or 0 when no pass is running at `now`.
int64_t HallPassEnd(const Json& doc, int64_t now) {
    if (!doc.contains("hallPassActive")) return 0;
    const auto& active = doc.at("hallPassActive");
    const int64_t end = HallPassStoredEnd(active);
    return active.at("startedAt").get<int64_t>() <= now && now < end ? end : 0;
}
Json Eligibility(const char* reason) {
    Json result = Json::object(); result["ok"] = reason == nullptr;
    if (reason != nullptr) result["reason"] = reason;
    return result;
}
// Whether a hall pass may pause this group, and if not why. Windows has no lockdowns or Retreats
// (the snapshot reports none); if they arrive, "Held by a lockdown." and "Held by a Retreat."
// belong here after "off", and then also keep the group blocking through a running pass.
Json HallPassEligible(const Json& group) {
    if (!group.at("enabled").get<bool>()) return Eligibility("This group is off.");
    if (!group.value("hallPassAllowed", true)) return Eligibility("Hall passes are turned off for this group.");
    return Eligibility(nullptr);
}
// A running pass stops this group blocking only while the group is still eligible: turning the
// group's setting off (always allowed, being stricter) brings blocking back at once.
bool HallPassCovers(const Json& doc, const Json& group, int64_t now) {
    if (HallPassEnd(doc, now) == 0 || !HallPassEligible(group).at("ok").get<bool>()) return false;
    for (const auto& id : doc.at("hallPassActive").at("groupIDs")) if (id == group.at("id")) return true;
    return false;
}
// Why no pass can be used now, in the host's words; empty when one can.
std::string HallPassUnavailable(const Json& doc, int64_t now) {
    const int perWeek = HallPassesPerWeek(doc, now);
    if (perWeek == 0) return "Hall passes are set to 0 per week.";
    if (HallPassEnd(doc, now) != 0) return "A hall pass is running. End it to use another.";
    const auto uses = HallPassUses(doc, now);
    if (static_cast<int>(uses.size()) >= perWeek) return "No hall passes left. The next one comes back " + ISOTime(HallPassNextBack(uses, perWeek)) + ".";
    return {};
}
// Tidied before every commit: a raise now in force applies, lapsed uses and an ended pass are dropped.
void NormalizeHallPass(Json& doc, int64_t now) {
    if (doc.contains("hallPassesPerWeekPending") && now >= doc.at("hallPassesPerWeekPending").at("effectiveAt").get<int64_t>()) {
        const int value = doc.at("hallPassesPerWeekPending").at("value").get<int>();
        doc["hallPassesPerWeek"] = value; doc.erase("hallPassesPerWeekPending");
    }
    if (doc.contains("hallPassUses")) {
        Json kept = Json::array();
        for (const auto at : HallPassUses(doc, now)) kept.push_back(at);
        while (kept.size() > kHallPassUsesLimit) kept.erase(kept.begin());
        doc["hallPassUses"] = kept;
    }
    if (doc.contains("hallPassActive") && now >= HallPassStoredEnd(doc.at("hallPassActive"))) doc.erase("hallPassActive");
}
// The explanation, trimmed as JavaScript's trim() does and counted in Unicode code points, not bytes.
std::string HallPassReason(const Json& value) {
    const auto text = Text(value, 16384);
    std::wstring_convert<std::codecvt_utf8_utf16<char16_t>, char16_t> codec;
    std::u16string units;
    try { units = codec.from_bytes(text); } catch (const std::range_error&) { throw std::runtime_error("The explanation is not valid text."); }
    const auto space = [](char16_t c) {
        return c == 0x09 || c == 0x0A || c == 0x0B || c == 0x0C || c == 0x0D || c == 0x20 || c == 0xA0 || c == 0x1680
            || (c >= 0x2000 && c <= 0x200A) || c == 0x2028 || c == 0x2029 || c == 0x202F || c == 0x205F || c == 0x3000 || c == 0xFEFF;
    };
    size_t begin = 0, end = units.size();
    while (begin < end && space(units[begin])) ++begin;
    while (end > begin && space(units[end - 1])) --end;
    const std::u16string trimmed = units.substr(begin, end - begin);
    // A surrogate pair is one code point: count every unit except the trailing (low) surrogate.
    const auto count = std::count_if(trimmed.begin(), trimmed.end(), [](char16_t c) { return c < 0xDC00 || c > 0xDFFF; });
    Require(count >= kHallPassMinimumReason, "Explain what you are doing and why in at least 20 characters.");
    Require(count <= kHallPassMaximumReason, "Keep the explanation to 1000 characters or fewer.");
    try { return codec.to_bytes(trimmed); } catch (const std::range_error&) { throw std::runtime_error("The explanation is not valid text."); }
}
Json HallPassSnapshot(const Json& doc, int64_t now) {
    const int perWeek = HallPassesPerWeek(doc, now);
    const auto uses = HallPassUses(doc, now);
    const int left = std::max(0, perWeek - static_cast<int>(uses.size()));
    Json durations = Json::array();
    for (const int minutes : kHallPassDurations) durations.push_back(minutes);
    Json result = Json::object();
    result["perWeek"] = perWeek; result["left"] = left; result["durations"] = durations; result["minimumReason"] = kHallPassMinimumReason;
    if (perWeek > 0 && left < perWeek) result["nextBackAt"] = ISOTime(HallPassNextBack(uses, perWeek));
    if (doc.contains("hallPassesPerWeekPending")) {
        const auto& pending = doc.at("hallPassesPerWeekPending");
        const int64_t effectiveAt = pending.at("effectiveAt").get<int64_t>();
        if (now < effectiveAt) result["pendingPerWeek"] = {{"value", pending.at("value")}, {"effectiveAt", ISOTime(effectiveAt)}};
    }
    const auto unavailable = HallPassUnavailable(doc, now);
    if (!unavailable.empty()) result["unavailableReason"] = unavailable;
    const int64_t end = HallPassEnd(doc, now);
    if (end != 0) {
        const auto& active = doc.at("hallPassActive");
        result["active"] = {{"groupIDs", active.at("groupIDs")}, {"startedAt", ISOTime(active.at("startedAt").get<int64_t>())},
            {"endsAt", ISOTime(end)}, {"reason", active.at("reason")}};
    }
    return result;
}
// Peeks: each blocking group has its own short pause on this device only, at most once per interval
// for that group. Stored only in this device's document: `peekMinutes` (absent: 8), `peekIntervalHours`
// (absent: 8), `peekPending` ({minutes, intervalHours, effectiveAt}), `peekUses` ({groupID: unix seconds
// of that group's last peek start}) and `peekActives` ([{groupID, startedAt, endsAt, minutes}], one
// group each). Saved data from before per-group peeks may hold `peekLastStartedAt` (unix seconds),
// still read as a start that counts against every group's peek until 24 hours have passed, and
// `peekActive` ({groupIDs, startedAt, endsAt, minutes?}), turned into one entry per group on load.
// Bonus peeks: once a group's regular peek is used, a bonus peek of the effective length L may be taken
// on it; it does not touch `peekUses` but records a cost of ceil(L/5) minutes in `peekPenalties`
// ([{id, startedAt, minutes, expiresAt}]) that shortens every peek until it expires,
// `peekBonusPenaltyDays` (absent: 4, 1-14) days after it was taken. Apple devices share these costs
// through iCloud; Windows has no iCloud, so here they are device-local. `peekPending` may also hold
// `bonusPenaltyDays`. A running bonus peek is a `peekActives` entry with `"bonus": true`.
constexpr int kPeekDefaultMinutes = 8;
constexpr int kPeekDefaultIntervalHours = 8;
constexpr int kPeekMaximumMinutes = 30;
constexpr int kPeekMaximumIntervalHours = 24;
constexpr int64_t kPeekLongestInterval = static_cast<int64_t>(kPeekMaximumIntervalHours) * 3600;
// At most one use and one running peek per group, and at most 256 groups.
constexpr size_t kPeekRecordsLimit = 256;
constexpr int kPeekDefaultBonusPenaltyDays = 4;
constexpr int kPeekMaximumBonusPenaltyDays = 14;
// Costs are bounded by count too; far fewer can be unexpired at once, as each shortens the next.
constexpr size_t kPeekPenaltiesLimit = 256;
// A saved cost's start may lie at most this far ahead of the host's clock.
constexpr int64_t kPeekPenaltyClockSkew = 300;
// A one-off amnesty for the owner's own testing (build 127, moved in builds 128 and 129; the last
// move covers peeks the Mac filter never received, so they were counted but never opened): peek uses (`peekUses`,
// `peekLastStartedAt`) and bonus peek costs (`peekPenalties`) that started before this fixed
// instant, 2026-12-16T13:54:06Z, never count and are dropped on load. Not a reset path: the
// cutoff is a fixed past instant, so reinstalling, downgrading or moving the clock cannot repeat
// it. Running peeks (`peekActives`) and everything else are untouched. Apple: `peekAmnestyCutoff`.
constexpr int64_t kPeekAmnestyCutoff = 1797429246;
// A one-off correction (build 128): a time between peeks over 8 hours saved before it becomes 8 hours
// at once, not after 4 days (the owner set 23 by accident, before stricter settings asked first).
// `peekIntervalCorrected` in the document marks it done, and every document saved from then on
// carries it (build 127 keeps fields it does not know), so a longer interval chosen later stays and
// no clock, downgrade or reinstall brings the correction back. Apple: `PeekIntervalCorrection`.
constexpr int kPeekCorrectedIntervalHours = 8;
int64_t Saturated(const Json& value);
struct PeekSettings { int minutes; int intervalHours; int bonusPenaltyDays; };
// Peek downtime: hours of the local week in which no regular peek can start on any group (one already
// running runs to its end). A bonus peek still can, even where the regular peek is unused, at its usual
// cost, after a typed 20-word passage. Stored only in this device's document (Windows does not sync it):
// `peekDowntime` ([{days, start, end}], absent: none): `days` are the days a window starts on (1-7,
// Sunday = 1, distinct), `start`/`end` minutes after local midnight (0-1439); an end at or before the
// start crosses midnight, equal means 24 hours; at most 16 windows. `peekPending` may hold `downtime`.
// What a change adds to the covered minutes of the week applies at once; what it removes waits 4 days
// with the other peek settings. `peekZoneOffsets` ([{offset, seenAt}]) is described at PeekDowntimeReadings.
constexpr int kWeekMinutes = 7 * 1440;
constexpr size_t kPeekDowntimeWindowsLimit = 16;
constexpr int kPeekDowntimePassageWords = 20;
constexpr int64_t kPeekZoneRetention = 4 * 86400;
constexpr int64_t kPeekZoneRefresh = 3600;
constexpr size_t kPeekZoneLimit = 8;
using WeekCoverage = std::bitset<kWeekMinutes>;
// A window from a command: anything malformed is refused. Rebuilt field by field.
Json CleanDowntime(const Json& value) {
    Require(value.is_array() && value.size() <= kPeekDowntimeWindowsLimit, "Choose at most 16 peek downtime windows.");
    Json result = Json::array();
    for (const auto& window : value) {
        Require(window.is_object() && window.contains("days") && window.at("days").is_array() && !window.at("days").empty() && window.at("days").size() <= 7
            && window.contains("start") && Integer(window.at("start"), 0, 1439) && window.contains("end") && Integer(window.at("end"), 0, 1439),
            "Each peek downtime window needs its days, a start and an end.");
        std::set<int> days;
        for (const auto& day : window.at("days")) Require(Integer(day, 1, 7) && days.insert(day.get<int>()).second, "Each peek downtime window needs distinct days.");
        result.push_back({{"days", days}, {"start", window.at("start").get<int>()}, {"end", window.at("end").get<int>()}});
    }
    return result;
}
// Saved windows that do not read cleanly are never dropped, since dropping would open regular peeks:
// each damaged part is read the stricter way (unreadable days: every day; unreadable times: 24 hours;
// not a list, or more than 16: the whole week).
Json RepairDowntime(const Json& value) {
    const Json everyDay{1, 2, 3, 4, 5, 6, 7};
    const Json wholeWeek = Json::array({{{"days", everyDay}, {"start", 0}, {"end", 0}}});
    if (!value.is_array() || value.size() > kPeekDowntimeWindowsLimit) return wholeWeek;
    Json result = Json::array();
    for (const auto& window : value) {
        if (!window.is_object()) { result.push_back(wholeWeek[0]); continue; }
        std::set<int> days;
        if (window.contains("days") && window.at("days").is_array()) for (const auto& day : window.at("days")) if (Integer(day, 1, 7)) days.insert(day.get<int>());
        const bool times = window.contains("start") && window.at("start").is_number_integer() && window.contains("end") && window.at("end").is_number_integer();
        const int start = times ? static_cast<int>(std::clamp<int64_t>(Saturated(window.at("start")), 0, 1439)) : 0;
        const int end = times ? static_cast<int>(std::clamp<int64_t>(Saturated(window.at("end")), 0, 1439)) : 0;
        result.push_back({{"days", days.empty() ? everyDay : Json(days)}, {"start", start}, {"end", end}});
    }
    return result;
}
// The minutes of the local week (Sunday 00:00 = 0) the windows cover.
WeekCoverage DowntimeCoverage(const Json& windows) {
    WeekCoverage covered;
    for (const auto& window : windows) {
        const int start = window.at("start").get<int>(), end = window.at("end").get<int>();
        const int length = end > start ? end - start : end + 1440 - start;
        for (const auto& day : window.at("days")) {
            const int first = (day.get<int>() - 1) * 1440 + start;
            for (int i = 0; i < length; ++i) covered.set(static_cast<size_t>((first + i) % kWeekMinutes));
        }
    }
    return covered;
}
bool CoversAll(const WeekCoverage& larger, const WeekCoverage& smaller) { return (smaller & ~larger).none(); }
// Windows that cover exactly `covered`: one per run within a day, days with the same run merged.
Json WindowsFromCoverage(const WeekCoverage& covered) {
    std::vector<std::pair<std::pair<int, int>, std::set<int>>> runs;
    for (int day = 0; day < 7; ++day) for (int m = 0; m < 1440;) {
        if (!covered[static_cast<size_t>(day * 1440 + m)]) { ++m; continue; }
        int end = m; while (end < 1440 && covered[static_cast<size_t>(day * 1440 + end)]) ++end;
        const std::pair<int, int> key{m, end % 1440};
        auto found = std::find_if(runs.begin(), runs.end(), [&](const auto& run) { return run.first == key; });
        if (found == runs.end()) runs.push_back({key, {day + 1}}); else found->second.insert(day + 1);
        m = end;
    }
    Json result = Json::array();
    for (const auto& run : runs) result.push_back({{"days", run.second}, {"start", run.first.first}, {"end", run.first.second}});
    return result;
}
// Forward declarations: both are defined with the other peek readers below.
Json PeekDowntime(const Json& doc, int64_t now);
int64_t PeekDowntimeUntil(const Json& doc, int64_t now, int weekday, int minute);
bool PeekGroupID(const Json& value) { return value.is_string() && !value.get<std::string>().empty() && value.get<std::string>().size() <= 80; }
void ValidatePeekState(const Json& doc) {
    Require(!doc.contains("peekMinutes") || Integer(doc.at("peekMinutes"), 1, kPeekMaximumMinutes), "Invalid saved peek setting.");
    Require(!doc.contains("peekIntervalHours") || Integer(doc.at("peekIntervalHours"), 1, kPeekMaximumIntervalHours), "Invalid saved peek setting.");
    Require(!doc.contains("peekIntervalCorrected") || doc.at("peekIntervalCorrected").is_boolean(), "Invalid saved peek setting.");
    if (doc.contains("peekPending")) {
        const auto& pending = doc.at("peekPending");
        Require(pending.is_object() && pending.contains("minutes") && Integer(pending.at("minutes"), 1, kPeekMaximumMinutes)
            && pending.contains("intervalHours") && Integer(pending.at("intervalHours"), 1, kPeekMaximumIntervalHours)
            && pending.contains("effectiveAt") && pending.at("effectiveAt").is_number_integer()
            && (!pending.contains("bonusPenaltyDays") || Integer(pending.at("bonusPenaltyDays"), 1, kPeekMaximumBonusPenaltyDays)), "Invalid saved peek setting.");
    }
    Require(!doc.contains("peekBonusPenaltyDays") || Integer(doc.at("peekBonusPenaltyDays"), 1, kPeekMaximumBonusPenaltyDays), "Invalid saved peek setting.");
    // Bonus peek costs: the shape must be right; out-of-range numbers are clamped where they are read
    // (PeekPenalties), never refused or dropped, so editing one can never loosen peeks.
    if (doc.contains("peekPenalties")) {
        const auto& penalties = doc.at("peekPenalties");
        Require(penalties.is_array() && penalties.size() <= kPeekPenaltiesLimit, "Invalid saved bonus peek cost.");
        for (const auto& penalty : penalties)
            Require(penalty.is_object() && penalty.contains("id") && PeekGroupID(penalty.at("id"))
                && penalty.contains("startedAt") && penalty.at("startedAt").is_number_integer()
                && penalty.contains("minutes") && penalty.at("minutes").is_number_integer()
                && penalty.contains("expiresAt") && penalty.at("expiresAt").is_number_integer(), "Invalid saved bonus peek cost.");
    }
    if (doc.contains("peekUses")) {
        const auto& uses = doc.at("peekUses");
        Require(uses.is_object() && uses.size() <= kPeekRecordsLimit, "Invalid saved peek.");
        for (auto it = uses.begin(); it != uses.end(); ++it)
            Require(PeekGroupID(Json(it.key())) && it.value().is_number_integer(), "Invalid saved peek.");
    }
    if (doc.contains("peekActives")) {
        const auto& actives = doc.at("peekActives");
        Require(actives.is_array() && actives.size() <= kPeekRecordsLimit, "Invalid saved peek.");
        std::set<std::string> seen;
        for (const auto& active : actives) {
            Require(active.is_object() && active.contains("groupID") && PeekGroupID(active.at("groupID"))
                && seen.insert(active.at("groupID").get<std::string>()).second
                && active.contains("startedAt") && active.at("startedAt").is_number_integer()
                && active.contains("endsAt") && active.at("endsAt").is_number_integer()
                && (!active.contains("minutes") || Integer(active.at("minutes"), 1, kPeekMaximumMinutes))
                && (!active.contains("bonus") || active.at("bonus").is_boolean()), "Invalid saved peek.");
        }
    }
    // Legacy, from before per-group peeks.
    Require(!doc.contains("peekLastStartedAt") || doc.at("peekLastStartedAt").is_number_integer(), "Invalid saved peek.");
    if (doc.contains("peekActive")) {
        const auto& active = doc.at("peekActive");
        Require(active.is_object() && active.contains("groupIDs") && active.at("groupIDs").is_array() && !active.at("groupIDs").empty()
            && active.at("groupIDs").size() <= kHallPassGroupsLimit && active.contains("startedAt") && active.at("startedAt").is_number_integer()
            && active.contains("endsAt") && active.at("endsAt").is_number_integer()
            && (!active.contains("minutes") || Integer(active.at("minutes"), 1, kPeekMaximumMinutes)), "Invalid saved peek.");
        for (const auto& id : active.at("groupIDs")) Require(id.is_string(), "Invalid saved peek.");
    }
}
// Turns a legacy shared `peekActive` into one running peek per group it named, each group's peek
// counted as used at its start. The upgrade never gives a peek back: `peekLastStartedAt` stays and
// still counts against every group until it ages out.
void MigratePeek(Json& doc) {
    if (!doc.contains("peekActive")) return;
    const Json legacy = doc.at("peekActive");
    doc.erase("peekActive");
    const int64_t startedAt = legacy.at("startedAt").get<int64_t>();
    if (!doc.contains("peekActives")) doc["peekActives"] = Json::array();
    if (!doc.contains("peekUses")) doc["peekUses"] = Json::object();
    for (const auto& id : legacy.at("groupIDs")) {
        if (!PeekGroupID(id)) continue; // Cannot name a group, so it never paused one.
        const auto groupID = id.get<std::string>();
        auto& uses = doc["peekUses"];
        if (!uses.contains(groupID) || uses.at(groupID).get<int64_t>() < startedAt) uses[groupID] = startedAt;
        bool present = false;
        for (const auto& active : doc.at("peekActives")) present = present || active.at("groupID") == groupID;
        if (present) continue;
        Json active{{"groupID", groupID}, {"startedAt", legacy.at("startedAt")}, {"endsAt", legacy.at("endsAt")}};
        if (legacy.contains("minutes")) active["minutes"] = legacy.at("minutes");
        doc["peekActives"].push_back(std::move(active));
    }
    if (doc.at("peekActives").empty()) doc.erase("peekActives");
    if (doc.at("peekUses").empty()) doc.erase("peekUses");
}
// The one-off correction described at kPeekCorrectedIntervalHours. Expects a validated document. Peek
// length and bonus cost days stay; a waiting change keeps its date, or goes when nothing is left of it.
void CorrectPeekInterval(Json& doc) {
    if (doc.value("peekIntervalCorrected", false)) return;
    doc["peekIntervalCorrected"] = true;
    const auto correct = [](Json& holder, const char* key) {
        if (holder.contains(key) && holder.at(key).get<int>() > kPeekCorrectedIntervalHours) holder[key] = kPeekCorrectedIntervalHours;
    };
    correct(doc, "peekIntervalHours");
    if (!doc.contains("peekPending")) return;
    auto& pending = doc["peekPending"];
    correct(pending, "intervalHours");
    const int days = doc.value("peekBonusPenaltyDays", kPeekDefaultBonusPenaltyDays);
    if (pending.at("minutes").get<int>() == doc.value("peekMinutes", kPeekDefaultMinutes)
        && pending.at("intervalHours").get<int>() == doc.value("peekIntervalHours", kPeekDefaultIntervalHours)
        && pending.value("bonusPenaltyDays", days) == days
        && (!pending.contains("downtime") || pending.at("downtime") == doc.value("peekDowntime", Json::array()))) doc.erase("peekPending");
}
// The length and interval in force at `now`: a loosening applies whole once its 4 days have passed.
PeekSettings PeekInForce(const Json& doc, int64_t now) {
    const int days = doc.contains("peekBonusPenaltyDays") ? doc.at("peekBonusPenaltyDays").get<int>() : kPeekDefaultBonusPenaltyDays;
    if (doc.contains("peekPending")) {
        const auto& pending = doc.at("peekPending");
        if (now >= pending.at("effectiveAt").get<int64_t>())
            return {pending.at("minutes").get<int>(), pending.at("intervalHours").get<int>(), pending.value("bonusPenaltyDays", days)};
    }
    return {doc.contains("peekMinutes") ? doc.at("peekMinutes").get<int>() : kPeekDefaultMinutes,
        doc.contains("peekIntervalHours") ? doc.at("peekIntervalHours").get<int>() : kPeekDefaultIntervalHours, days};
}
// The downtime windows in force at `now`: a waiting change applies whole once its 4 days have passed.
Json PeekDowntime(const Json& doc, int64_t now) {
    if (doc.contains("peekPending")) {
        const auto& pending = doc.at("peekPending");
        if (now >= pending.at("effectiveAt").get<int64_t>() && pending.contains("downtime")) return pending.at("downtime");
    }
    return doc.value("peekDowntime", Json::array());
}
// Whether any downtime is in force or waiting, so the zone record below is kept only when it matters.
bool PeekDowntimeConfigured(const Json& doc) {
    return !doc.value("peekDowntime", Json::array()).empty()
        || (doc.contains("peekPending") && !doc.at("peekPending").value("downtime", Json::array()).empty());
}
int UtcMinuteOfWeek(int64_t now) {
    const int64_t minutes = now >= 0 ? now / 60 : -((-now + 59) / 60);
    // 1970-01-01 was a Thursday: minute 4 * 1440 of a week that starts on Sunday.
    return static_cast<int>((((minutes + 4 * 1440) % kWeekMinutes) + kWeekMinutes) % kWeekMinutes);
}
// The local UTC offset the host's (weekday, minute) implies, to the nearest 15 minutes, in (-3.5, 3.5] days.
int LocalOffsetMinutes(int64_t now, int weekday, int minute) {
    int difference = (((weekday - 1) * 1440 + minute - UtcMinuteOfWeek(now)) % kWeekMinutes + kWeekMinutes) % kWeekMinutes;
    if (difference > kWeekMinutes / 2) difference -= kWeekMinutes;
    return static_cast<int>(std::lround(difference / 15.0)) * 15;
}
// Every reading of "what minute of the local week is it" that downtime is judged by. Changing the PC's
// clock or time zone must not open regular peeks, so the host's local time is not the only reading:
// each UTC offset the service has seen (`peekZoneOffsets`, derived from the time it is handed) keeps
// counting for 4 days after it was last seen, and downtime is in force if ANY reading falls inside a
// window (the stricter reading). After real travel that means the old zone's hours also count for 4
// days, the same wait as loosening the setting itself. A record dated ahead of `now` (the clock was
// moved back) still counts. At most 8 offsets are kept, the least recently seen dropped first.
std::vector<int> PeekDowntimeReadings(const Json& doc, int64_t now, int weekday, int minute) {
    std::vector<int> readings{(((weekday - 1) * 1440 + minute) % kWeekMinutes + kWeekMinutes) % kWeekMinutes};
    if (doc.contains("peekZoneOffsets")) for (const auto& zone : doc.at("peekZoneOffsets")) {
        if (now - kPeekZoneRetention - kPeekZoneRefresh >= zone.at("seenAt").get<int64_t>()) continue;
        readings.push_back(((UtcMinuteOfWeek(now) + zone.at("offset").get<int>()) % kWeekMinutes + kWeekMinutes) % kWeekMinutes);
    }
    return readings;
}
// While downtime is in force: when it ends (the end of the covered run, followed through every
// reading; a week from now when it never ends). 0 when it is not in force.
int64_t PeekDowntimeUntil(const Json& doc, int64_t now, int weekday, int minute) {
    const Json windows = PeekDowntime(doc, now);
    if (windows.empty()) return 0;
    const auto covered = DowntimeCoverage(windows);
    if (covered.none()) return 0;
    const auto readings = PeekDowntimeReadings(doc, now, weekday, minute);
    int total = 0;
    for (int pass = 0; pass < 32 && total < kWeekMinutes; ++pass) {
        int longest = 0;
        for (const int reading : readings) {
            int run = 0;
            while (run < kWeekMinutes && covered[static_cast<size_t>((reading + total + run) % kWeekMinutes)]) ++run;
            longest = std::max(longest, run);
        }
        if (longest == 0) break;
        total = std::min(kWeekMinutes, total + longest);
    }
    return total == 0 ? 0 : now - (((now % 60) + 60) % 60) + static_cast<int64_t>(total) * 60;
}
std::string PeekDowntimeReason(int64_t until) { return "Peek downtime until " + ISOTime(until) + "."; }
// A saved integer, with a value past int64 read as the largest int64 rather than wrapping.
int64_t Saturated(const Json& value) {
    if (value.is_number_unsigned() && value.get<uint64_t>() > static_cast<uint64_t>(INT64_MAX)) return INT64_MAX;
    return value.get<int64_t>();
}
struct PeekPenalty { std::string id; int64_t startedAt; int minutes; int64_t expiresAt; };
// The bonus peek costs still counting at `now`, soonest expiry first, each clamped so a hand-edited
// record can never loosen peeks: 1-30 minutes, a start at most 5 minutes ahead, at most 14 days long.
std::vector<PeekPenalty> PeekPenalties(const Json& doc, int64_t now) {
    std::vector<PeekPenalty> result;
    if (doc.contains("peekPenalties")) for (const auto& penalty : doc.at("peekPenalties")) {
        if (Saturated(penalty.at("startedAt")) < kPeekAmnestyCutoff) continue; // The one-off amnesty.
        const int64_t startedAt = std::min(Saturated(penalty.at("startedAt")), now + kPeekPenaltyClockSkew);
        const int64_t minutes = std::clamp<int64_t>(Saturated(penalty.at("minutes")), 1, kPeekMaximumMinutes);
        const int64_t expiresAt = std::min(Saturated(penalty.at("expiresAt")), startedAt + static_cast<int64_t>(kPeekMaximumBonusPenaltyDays) * 86400);
        if (now < expiresAt) result.push_back({penalty.at("id").get<std::string>(), startedAt, static_cast<int>(minutes), expiresAt});
    }
    std::stable_sort(result.begin(), result.end(), [](const auto& a, const auto& b) { return a.expiresAt < b.expiresAt; });
    return result;
}
// The length a regular or bonus peek has now: the length in force less every unexpired cost, at least 1.
int PeekEffectiveMinutes(const Json& doc, int64_t now) {
    int64_t remaining = PeekInForce(doc, now).minutes;
    for (const auto& penalty : PeekPenalties(doc, now)) remaining -= penalty.minutes;
    return static_cast<int>(std::max<int64_t>(1, remaining));
}
int PeekBonusCost(int minutes) { return (minutes + 4) / 5; }
// A peek never lasts more than its length when it started, and never more than 30 minutes.
int64_t PeekStoredEnd(const Json& active) {
    const int64_t started = active.at("startedAt").get<int64_t>();
    const int minutes = active.contains("minutes") ? std::min(kPeekMaximumMinutes, active.at("minutes").get<int>()) : kPeekMaximumMinutes;
    return std::min(active.at("endsAt").get<int64_t>(), started + static_cast<int64_t>(minutes) * 60);
}
bool PeekRunning(const Json& active, int64_t now) { return active.at("startedAt").get<int64_t>() <= now && now < PeekStoredEnd(active); }
// The end of the peek running on this group, or 0 when none is running at `now`.
int64_t PeekEnd(const Json& doc, const std::string& id, int64_t now) {
    if (!doc.contains("peekActives")) return 0;
    for (const auto& active : doc.at("peekActives"))
        if (active.at("groupID") == id && PeekRunning(active, now)) return PeekStoredEnd(active);
    return 0;
}
// Whether the peek running on this group at `now` is a bonus peek.
bool PeekBonusRunning(const Json& doc, const std::string& id, int64_t now) {
    if (!doc.contains("peekActives")) return false;
    for (const auto& active : doc.at("peekActives"))
        if (active.at("groupID") == id && PeekRunning(active, now)) return active.value("bonus", false);
    return false;
}
// As with hall passes, a running peek stops a group blocking only while the group stays eligible.
bool PeekCovers(const Json& doc, const Json& group, int64_t now) {
    return HallPassEligible(group).at("ok").get<bool>() && PeekEnd(doc, group.at("id").get<std::string>(), now) != 0;
}
// When this group's own peek is next available (the interval in force now after its last start, or
// after a legacy device-wide start), or 0 when it is available now.
int64_t PeekAvailableAt(const Json& doc, const std::string& id, int64_t now) {
    const int64_t interval = static_cast<int64_t>(PeekInForce(doc, now).intervalHours) * 3600;
    int64_t at = 0;
    const auto count = [&](const Json& started) {
        if (started.get<int64_t>() < kPeekAmnestyCutoff) return; // The one-off amnesty.
        const int64_t next = started.get<int64_t>() + interval; if (now < next) at = std::max(at, next);
    };
    if (doc.contains("peekLastStartedAt")) count(doc.at("peekLastStartedAt"));
    if (doc.contains("peekUses") && doc.at("peekUses").contains(id)) count(doc.at("peekUses").at(id));
    return at;
}
// Whether a peek may pause this group now: hall-pass eligible, not already in the hall pass, blocking
// right now, and this group's own peek not running or (unless `interval` is false) used within the interval.
Json PeekEligible(const Json& doc, const Json& group, int64_t now, int weekday, int minute, bool interval = true) {
    auto result = HallPassEligible(group);
    if (!result.at("ok").get<bool>()) return result;
    if (HallPassCovers(doc, group, now)) return Eligibility("Already paused by the hall pass.");
    const auto id = group.at("id").get<std::string>();
    if (!doc.at("enabled").get<bool>() || PauseOpen(doc, id, now) || !Workspace::Scheduled(group, weekday, minute)) return Eligibility("Not blocking right now.");
    if (const int64_t end = PeekEnd(doc, id, now); end != 0) {
        const auto reason = "A peek is running until " + ISOTime(end) + ".";
        return Eligibility(reason.c_str());
    }
    // Downtime refuses every regular peek, whatever its own interval says. Bonus peeks pass `interval` false.
    if (const int64_t downtime = interval ? PeekDowntimeUntil(doc, now, weekday, minute) : 0; downtime != 0) {
        const auto reason = PeekDowntimeReason(downtime);
        return Eligibility(reason.c_str());
    }
    if (const int64_t availableAt = PeekAvailableAt(doc, id, now); interval && availableAt != 0) {
        const auto reason = "Next peek at " + ISOTime(availableAt) + ".";
        return Eligibility(reason.c_str());
    }
    return result;
}
// Whether a bonus peek may pause this group now: every regular-peek condition except the interval, the
// regular peek itself used, a length left after its cost, and room to record the cost. Always carries
// `minutes` (the effective length L) and `cost` (ceil(L/5)).
Json BonusPeekEligible(const Json& doc, const Json& group, int64_t now, int weekday, int minute) {
    auto result = PeekEligible(doc, group, now, weekday, minute, false);
    // During downtime a bonus peek is offered even where the regular peek is unused, behind a passage.
    const bool downtime = PeekDowntimeUntil(doc, now, weekday, minute) != 0;
    if (result.at("ok").get<bool>()) {
        if (!downtime && PeekAvailableAt(doc, group.at("id").get<std::string>(), now) == 0) result = Eligibility("Your regular peek is available.");
        else if (PeekEffectiveMinutes(doc, now) - PeekBonusCost(PeekEffectiveMinutes(doc, now)) < 1) result = Eligibility("Peeks are already at 1 minute.");
        else if (doc.contains("peekPenalties") && doc.at("peekPenalties").size() >= kPeekPenaltiesLimit) result = Eligibility("Too many bonus peek costs are recorded.");
    }
    const int minutes = PeekEffectiveMinutes(doc, now);
    result["minutes"] = minutes; result["cost"] = PeekBonusCost(minutes);
    if (downtime) result["passageWords"] = kPeekDowntimePassageWords;
    return result;
}
// Why no group can be peeked on this device at all, in the host's words; empty otherwise.
std::string PeekUnavailable(const Json& doc) {
    if (!doc.at("enabled").get<bool>()) return "Blocking is off on this device.";
    return {};
}
// Tidied before every commit: a loosening now in force applies, a legacy shared peek becomes per-group,
// ended peeks are dropped, and uses older than the longest interval (24 hours) are dropped.
void NormalizePeek(Json& doc, int64_t now) {
    if (doc.contains("peekPending") && now >= doc.at("peekPending").at("effectiveAt").get<int64_t>()) {
        const int minutes = doc.at("peekPending").at("minutes").get<int>(), hours = doc.at("peekPending").at("intervalHours").get<int>();
        doc["peekMinutes"] = minutes; doc["peekIntervalHours"] = hours;
        if (doc.at("peekPending").contains("bonusPenaltyDays")) doc["peekBonusPenaltyDays"] = doc.at("peekPending").at("bonusPenaltyDays");
        if (doc.at("peekPending").contains("downtime")) doc["peekDowntime"] = doc.at("peekPending").at("downtime");
        doc.erase("peekPending");
    }
    if (doc.contains("peekDowntime") && doc.at("peekDowntime").empty()) doc.erase("peekDowntime");
    if (doc.contains("peekZoneOffsets")) {
        Json kept = Json::array();
        if (PeekDowntimeConfigured(doc)) for (const auto& zone : doc.at("peekZoneOffsets"))
            if (now - kPeekZoneRetention - kPeekZoneRefresh < zone.at("seenAt").get<int64_t>()) kept.push_back(zone);
        if (kept.empty()) doc.erase("peekZoneOffsets"); else doc["peekZoneOffsets"] = std::move(kept);
    }
    MigratePeek(doc);
    // Costs are saved as clamped (so a start far ahead is fixed once, not re-clamped forever) and
    // dropped only once expired.
    if (doc.contains("peekPenalties")) {
        Json kept = Json::array();
        for (const auto& penalty : PeekPenalties(doc, now))
            kept.push_back({{"id", penalty.id}, {"startedAt", penalty.startedAt}, {"minutes", penalty.minutes}, {"expiresAt", penalty.expiresAt}});
        if (kept.empty()) doc.erase("peekPenalties"); else doc["peekPenalties"] = std::move(kept);
    }
    if (doc.contains("peekLastStartedAt") && (now >= doc.at("peekLastStartedAt").get<int64_t>() + kPeekLongestInterval
        || doc.at("peekLastStartedAt").get<int64_t>() < kPeekAmnestyCutoff)) doc.erase("peekLastStartedAt");
    if (doc.contains("peekUses")) {
        Json kept = Json::object();
        for (auto it = doc.at("peekUses").begin(); it != doc.at("peekUses").end(); ++it)
            if (now < it.value().get<int64_t>() + kPeekLongestInterval && it.value().get<int64_t>() >= kPeekAmnestyCutoff) kept[it.key()] = it.value();
        // Only past the limit (groups deleted and others added within a day) are uses of deleted groups dropped.
        if (kept.size() > kPeekRecordsLimit) {
            std::set<std::string> ids;
            for (const auto& group : doc.at("groups")) ids.insert(group.at("id").get<std::string>());
            Json existing = Json::object();
            for (auto it = kept.begin(); it != kept.end(); ++it) if (ids.contains(it.key())) existing[it.key()] = it.value();
            kept = std::move(existing);
        }
        if (kept.empty()) doc.erase("peekUses"); else doc["peekUses"] = std::move(kept);
    }
    if (doc.contains("peekActives")) {
        Json kept = Json::array();
        for (const auto& active : doc.at("peekActives")) if (now < PeekStoredEnd(active)) kept.push_back(active);
        if (kept.empty()) doc.erase("peekActives"); else doc["peekActives"] = std::move(kept);
    }
}
std::string PeekDescription(int minutes, int hours) {
    return Minutes(minutes) + " every " + std::to_string(hours) + (hours == 1 ? " hour" : " hours");
}
std::string PeekDescription(const PeekSettings& settings) {
    return PeekDescription(settings.minutes, settings.intervalHours) + ", a bonus peek's cost lasting " + std::to_string(settings.bonusPenaltyDays)
        + (settings.bonusPenaltyDays == 1 ? " day" : " days");
}
Json PeekSnapshot(const Json& doc, int64_t now, int weekday, int minute) {
    const auto settings = PeekInForce(doc, now);
    Json result = Json::object();
    result["minutes"] = settings.minutes; result["intervalHours"] = settings.intervalHours;
    result["effectiveMinutes"] = PeekEffectiveMinutes(doc, now); result["bonusPenaltyDays"] = settings.bonusPenaltyDays;
    Json penalties = Json::array();
    for (const auto& penalty : PeekPenalties(doc, now)) penalties.push_back({{"minutes", penalty.minutes}, {"expiresAt", ISOTime(penalty.expiresAt)}});
    if (!penalties.empty()) result["penalties"] = std::move(penalties);
    // How many groups can be peeked now, and when the next hall-pass-eligible group's own peek comes back.
    int availableCount = 0; int64_t nextAvailableAt = 0;
    Json activePeeks = Json::array();
    for (const auto& group : doc.at("groups")) {
        const auto id = group.at("id").get<std::string>();
        if (PeekEligible(doc, group, now, weekday, minute).at("ok").get<bool>()) ++availableCount;
        if (HallPassEligible(group).at("ok").get<bool>()) {
            const int64_t availableAt = PeekAvailableAt(doc, id, now);
            if (availableAt != 0 && (nextAvailableAt == 0 || availableAt < nextAvailableAt)) nextAvailableAt = availableAt;
        }
    }
    result["availableCount"] = availableCount;
    if (nextAvailableAt != 0) result["nextAvailableAt"] = ISOTime(nextAvailableAt);
    const auto unavailable = PeekUnavailable(doc);
    if (!unavailable.empty()) result["unavailableReason"] = unavailable;
    if (doc.contains("peekPending")) {
        const auto& pending = doc.at("peekPending");
        const int64_t effectiveAt = pending.at("effectiveAt").get<int64_t>();
        // Each waiting part is reported only when it differs from what is in force.
        if (now < effectiveAt && (pending.at("minutes") != settings.minutes || pending.at("intervalHours") != settings.intervalHours))
            result["pending"] = {{"minutes", pending.at("minutes")}, {"intervalHours", pending.at("intervalHours")}, {"effectiveAt", ISOTime(effectiveAt)}};
        if (now < effectiveAt && pending.value("bonusPenaltyDays", settings.bonusPenaltyDays) != settings.bonusPenaltyDays)
            result["pendingBonusPenaltyDays"] = {{"value", pending.at("bonusPenaltyDays")}, {"effectiveAt", ISOTime(effectiveAt)}};
    }
    const Json downtime = PeekDowntime(doc, now);
    result["downtime"] = downtime;
    if (doc.contains("peekPending") && doc.at("peekPending").contains("downtime")) {
        const auto& pending = doc.at("peekPending");
        const int64_t effectiveAt = pending.at("effectiveAt").get<int64_t>();
        // Reported only while it would uncover something that is covered now.
        if (now < effectiveAt && !CoversAll(DowntimeCoverage(pending.at("downtime")), DowntimeCoverage(downtime)))
            result["pendingDowntime"] = {{"windows", pending.at("downtime")}, {"effectiveAt", ISOTime(effectiveAt)}};
    }
    if (const int64_t until = PeekDowntimeUntil(doc, now, weekday, minute); until != 0) result["inDowntimeUntil"] = ISOTime(until);
    // Every peek running now on a group that still exists, each with its own end.
    if (doc.contains("peekActives")) for (const auto& active : doc.at("peekActives")) {
        if (!PeekRunning(active, now)) continue;
        bool exists = false;
        for (const auto& group : doc.at("groups")) exists = exists || group.at("id") == active.at("groupID");
        if (!exists) continue;
        Json entry{{"groupID", active.at("groupID")}, {"startedAt", ISOTime(active.at("startedAt").get<int64_t>())}, {"endsAt", ISOTime(PeekStoredEnd(active))}};
        if (active.value("bonus", false)) entry["bonus"] = true;
        activePeeks.push_back(std::move(entry));
    }
    if (!activePeeks.empty()) result["activePeeks"] = std::move(activePeeks);
    return result;
}
// Starts the bonus peek `eligible` (an ok BonusPeekEligible) describes, in `next`, with its cost and its
// bypass entry. Returns the end and the cost's expiry.
std::pair<int64_t, int64_t> StartBonusPeek(Json& next, const Json& doc, const Json& group, const Json& eligible, int64_t now) {
    const auto groupID = group.at("id").get<std::string>();
    const int minutes = eligible.at("minutes").get<int>(), cost = eligible.at("cost").get<int>();
    const int64_t endsAt = now + static_cast<int64_t>(minutes) * 60;
    const int64_t expiresAt = now + static_cast<int64_t>(PeekInForce(doc, now).bonusPenaltyDays) * 86400;
    if (!next.contains("peekActives")) next["peekActives"] = Json::array();
    next["peekActives"].push_back({{"groupID", groupID}, {"startedAt", now}, {"endsAt", endsAt}, {"minutes", minutes}, {"bonus", true}});
    if (!next.contains("peekPenalties")) next["peekPenalties"] = Json::array();
    next["peekPenalties"].push_back({{"id", NewIdentifier()}, {"startedAt", now}, {"minutes", cost}, {"expiresAt", expiresAt}});
    next["history"].push_back({{"id", NewIdentifier()}, {"groupID", groupID}, {"groupName", group.at("name")},
        {"startedAt", ISOTime(now)}, {"endsAt", ISOTime(endsAt)}, {"reason", "bonusPeek"}, {"bonusCostMinutes", cost}});
    return {endsAt, expiresAt};
}
// One grant's entry in a group's backoff history, exactly as every temporary-access grant records it.
void RecordBackoff(Json& next, const Json& group, int64_t now) {
    const auto& reset = group.at("temporaryPolicy").at("resetDays");
    if (reset.is_null()) return;
    const auto groupID = group.at("id").get<std::string>();
    auto history = next["backoff"].value(groupID, Json{{"started", now}, {"grants", 0}});
    if (now >= history.at("started").get<int64_t>() + reset.get<int64_t>() * 86400) history = {{"started", now}, {"grants", 0}};
    history["grants"] = std::min(38400, history.at("grants").get<int>() + 1); next["backoff"][groupID] = history;
}
// Batch temporary access. `batches` ({anchorGroupID: {words, wait, policy, added: [{id, until}]}}) is
// device-local: an anchor is a group whose temporary-access challenge was performed here, with the
// passage words and wait that group itself needed then, a copy of its policy (a later change to it ends
// adding), and the groups added to its access since with the end each was given. Added groups never
// get a record, so nothing can be added against them (no chaining).
bool BatchRecordValid(const Json& record) {
    if (!record.is_object() || !record.contains("words") || !Integer(record.at("words"), 1, kMaximumPassageWords)
        || !record.contains("wait") || !Integer(record.at("wait"), 0, 1440) || !record.contains("policy") || !record.at("policy").is_object()
        || !record.contains("added") || !record.at("added").is_array() || record.at("added").size() > 256) return false;
    for (const auto& added : record.at("added"))
        if (!added.is_object() || !added.contains("id") || !PeekGroupID(added.at("id")) || !added.contains("until") || !added.at("until").is_number_integer()) return false;
    return true;
}
// Whether `added` (an entry of a record's list) still has the pause it was given.
bool AddedLive(const Json& doc, const Json& added, int64_t now) {
    const auto id = added.at("id").get<std::string>();
    return PauseLive(doc, id, now) && PauseUntil(doc, id) == added.at("until").get<int64_t>();
}
// Ends an anchor's batch in `next`: every added group that still has the pause it was given is closed
// with it, and the record goes. Also takes `id` out of any other anchor's added list.
bool EndBatch(Json& next, const std::string& id, int64_t now) {
    if (!next.contains("batches")) return false;
    bool ended = false;
    if (next.at("batches").contains(id)) {
        for (const auto& added : next.at("batches").at(id).at("added"))
            if (AddedLive(next, added, now)) { next["pauses"].erase(added.at("id").get<std::string>()); ended = true; }
        next["batches"].erase(id);
    }
    for (auto& record : next["batches"]) {
        Json kept = Json::array();
        for (const auto& added : record.at("added")) if (added.at("id") != id) kept.push_back(added);
        record["added"] = std::move(kept);
    }
    return ended;
}
// Tidied before every commit: a record goes with its anchor's pause or group, an added entry with its pause.
void NormalizeBatches(Json& doc, int64_t now) {
    if (!doc.contains("batches")) return;
    std::set<std::string> ids;
    for (const auto& group : doc.at("groups")) ids.insert(group.at("id").get<std::string>());
    Json kept = Json::object();
    for (auto it = doc.at("batches").begin(); it != doc.at("batches").end(); ++it) {
        if (!ids.contains(it.key()) || !PauseLive(doc, it.key(), now)) continue;
        Json record = it.value(), added = Json::array();
        for (const auto& entry : record.at("added")) if (ids.contains(entry.at("id").get<std::string>()) && AddedLive(doc, entry, now)) added.push_back(entry);
        record["added"] = std::move(added); kept[it.key()] = std::move(record);
    }
    if (kept.empty()) doc.erase("batches"); else doc["batches"] = std::move(kept);
}
std::string JoinedNames(const std::vector<std::string>& names) {
    std::string result;
    for (size_t i = 0; i < names.size(); ++i) result += (i == 0 ? "" : i + 1 == names.size() ? " and " : ", ") + names[i];
    return result;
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
    ValidateHallPassState(document_);
    // Damaged downtime is read the stricter way, never refused or dropped (see RepairDowntime). A waiting
    // change that does not read cleanly asks for nothing new: it keeps the windows in force.
    if (document_.contains("peekDowntime")) document_["peekDowntime"] = RepairDowntime(document_.at("peekDowntime"));
    if (document_.contains("peekPending") && document_.at("peekPending").is_object() && document_.at("peekPending").contains("downtime")) {
        try { document_["peekPending"]["downtime"] = CleanDowntime(document_.at("peekPending").at("downtime")); }
        catch (const std::exception&) { document_["peekPending"]["downtime"] = document_.value("peekDowntime", Json::array()); }
    }
    if (document_.contains("peekZoneOffsets")) {
        Json kept = Json::array();
        if (document_.at("peekZoneOffsets").is_array()) for (const auto& zone : document_.at("peekZoneOffsets"))
            if (kept.size() < kPeekZoneLimit && zone.is_object() && zone.contains("offset") && Integer(zone.at("offset"), -kWeekMinutes, kWeekMinutes)
                && zone.contains("seenAt") && zone.at("seenAt").is_number_integer())
                kept.push_back({{"offset", zone.at("offset").get<int>()}, {"seenAt", Saturated(zone.at("seenAt"))}});
        document_["peekZoneOffsets"] = std::move(kept);
    }
    // A batch record that does not read cleanly is dropped: without it nothing can be added to an access.
    if (document_.contains("batches")) {
        Json kept = Json::object();
        if (document_.at("batches").is_object()) for (auto it = document_.at("batches").begin(); it != document_.at("batches").end(); ++it)
            if (BatchRecordValid(it.value())) kept[it.key()] = it.value();
        document_["batches"] = std::move(kept);
    }
    ValidatePeekState(document_);
    // A legacy shared peek becomes one running peek per group; saved at the next commit.
    MigratePeek(document_);
    CorrectPeekInterval(document_); // Likewise saved at the next commit; until then each load repeats it.
    ValidatePeekState(document_);
}
void Workspace::Commit(Json next, int64_t now) {
    NormalizeHallPass(next, now); NormalizePeek(next, now); NormalizeBatches(next, now);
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
    // Letting hall passes pause the group again loosens it (absent means on); turning them off is stricter.
    if (next.value("hallPassAllowed", true) && !old.value("hallPassAllowed", true)) return false;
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
// Records the UTC offset the host's local time implies (see PeekDowntimeReadings), only while some
// downtime is configured. Saved without a new revision: it changes no setting, so open dialogs and
// passages stay valid. Refreshed at most hourly.
void Workspace::ObserveZone(int64_t now, int weekday, int minute) {
    if (weekday < 1 || weekday > 7 || minute < 0 || minute > 1439 || !PeekDowntimeConfigured(document_)) return;
    const int offset = LocalOffsetMinutes(now, weekday, minute);
    Json zones = document_.value("peekZoneOffsets", Json::array());
    bool found = false;
    for (auto& zone : zones) if (zone.at("offset") == offset) {
        found = true;
        if (now - zone.at("seenAt").get<int64_t>() < kPeekZoneRefresh) return; // Fresh enough, or dated ahead: keep it.
        zone["seenAt"] = now;
    }
    if (!found) zones.push_back({{"offset", offset}, {"seenAt", now}});
    while (zones.size() > kPeekZoneLimit) {
        size_t oldest = 0;
        for (size_t i = 1; i < zones.size(); ++i) if (zones[i].at("seenAt").get<int64_t>() < zones[oldest].at("seenAt").get<int64_t>()) oldest = i;
        zones.erase(zones.begin() + static_cast<Json::difference_type>(oldest));
    }
    auto next = document_; next["peekZoneOffsets"] = std::move(zones);
    try { save_(next); } catch (const std::exception&) {} // Kept in memory either way; the next commit saves it.
    document_ = std::move(next);
}
// The anchor's record while its access is open (not merely pending) and the record still describes it.
const Json* Workspace::OpenAnchor(const std::string& anchorID, int64_t now) const {
    if (!document_.contains("batches") || !document_.at("batches").contains(anchorID) || !PauseOpen(document_, anchorID, now)) return nullptr;
    const auto& record = document_.at("batches").at(anchorID);
    for (const auto& group : document_.at("groups"))
        if (group.at("id") == anchorID) return group.at("temporaryPolicy") == record.at("policy") ? &record : nullptr;
    return nullptr;
}
// Whether `group` can join the open anchor's access with no new challenge. It must be STRICTLY weaker
// than the anchor: the passage it would need now for the time that is left no longer than the one the
// anchor itself needed, its wait no longer than the anchor's own, and at least one of the two less.
// It ends with the anchor, or sooner where its own session maximum leaves less. Nothing a request of
// its own would be refused for is allowed here: temporary access off, or access already open or scheduled.
Workspace::AddOffer Workspace::Addable(const std::string& anchorID, const Json& group, int64_t now) const {
    AddOffer offer;
    const Json* record = OpenAnchor(anchorID, now);
    if (record == nullptr) { offer.reason = "That temporary access is no longer open."; return offer; }
    const auto id = group.at("id").get<std::string>(); const auto& policy = group.at("temporaryPolicy");
    const std::string anchorName = Group(anchorID).at("name").get<std::string>();
    const int64_t anchorUntil = PauseUntil(document_, anchorID);
    const int remaining = static_cast<int>(std::min<int64_t>(480, (anchorUntil - now + 59) / 60));
    const int charged = std::max(1, std::min(remaining, policy.at("maximumMinutes").get<int>()));
    offer.until = std::min(anchorUntil, now + static_cast<int64_t>(charged) * 60); offer.minutes = charged;
    const int words = PassageWords(group, now, remaining), wait = WaitMinutes(policy);
    const int anchorWords = record->at("words").get<int>(), anchorWait = record->at("wait").get<int>();
    if (id == anchorID) offer.reason = "This is the group the access was opened with.";
    else if (PauseOpen(document_, id, now)) offer.reason = "Already open.";
    else if (PauseLive(document_, id, now)) offer.reason = "Access is already scheduled.";
    else if (!policy.at("allowed").get<bool>()) offer.reason = "Temporary access is off for this group.";
    else if (words > anchorWords) offer.reason = "Needs a " + std::to_string(words) + "-word passage; " + anchorName + " took " + std::to_string(anchorWords) + ".";
    else if (wait > anchorWait) offer.reason = "Waits " + std::to_string(wait) + " min; " + anchorName + " waited " + std::to_string(anchorWait) + ".";
    else if (words == anchorWords && wait == anchorWait) offer.reason = "Same requirement as " + anchorName + ". Only weaker groups can be added.";
    else offer.ok = true;
    return offer;
}
Json Workspace::ApplyChallenge(const Json& command, int64_t now, int weekday, int minute) {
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
        const int minutes = action.at("minutes");
        // A batch names every group; one passage, as long as the longest any of them needs, opens them all
        // after the longest of their waits. Each group is still checked and recorded exactly as on its own,
        // and nothing is granted unless every group passes (an exception leaves `next` uncommitted).
        const bool batch = action.contains("groupIDs");
        const Json ids = batch ? action.at("groupIDs") : Json::array({action.at("groupID")});
        int wait = 0;
        for (const auto& item : ids) wait = std::max(wait, WaitMinutes(Group(item.get<std::string>()).at("temporaryPolicy")));
        std::string anchorID; int anchorWords = 0, anchorWait = 0;
        for (const auto& item : ids) {
            const auto groupID = item.get<std::string>(); const auto& group = Group(groupID);
            const std::string prefix = batch ? group.at("name").get<std::string>() + ": " : std::string();
            const auto ended = [&](bool condition, const char* text) { if (!condition) throw ChallengeEndedError(prefix + text); };
            ended(group.at("temporaryPolicy").at("allowed").get<bool>(), "Temporary access is no longer allowed.");
            // Accept passages that are at least as long as currently required (e.g. if a live pause expired while typing).
            const int words = PassageWords(group, now, minutes), ownWait = WaitMinutes(group.at("temporaryPolicy"));
            ended(challenge.at("words").get<int>() >= words, "Passage length changed. Request a new passage.");
            const auto existing = next["pauses"].value(groupID, Json::object()); const bool continuing = PauseLive(document_, groupID, now);
            // Time passes while typing: re-check that the wait would not leave a gap after the scheduled access.
            const int64_t previous = PauseUntil(document_, groupID), opening = now + static_cast<int64_t>(wait) * 60;
            if (continuing && opening > previous) throw ChallengeEndedError(prefix + AlreadyScheduled(previous, now));
            const int total = (continuing ? existing.at("total").get<int>() : 0) + minutes;
            ended(total <= group.at("temporaryPolicy").at("maximumMinutes").get<int>(), "This allowance session would exceed its saved maximum.");
            // Stacking never opens earlier: a live pause keeps its opensAt and only extends its end.
            const int64_t opensAt = continuing ? PauseOpensAt(document_, groupID) : opening;
            const int64_t until = (continuing ? previous : opening) + static_cast<int64_t>(minutes) * 60;
            // An access that began as an add-on stays marked however it is extended: it never becomes an anchor.
            const bool addOn = continuing && existing.contains("added");
            next["pauses"][groupID] = {{"opensAt", opensAt}, {"until", until}, {"total", total}, {"grants", continuing ? existing.at("grants").get<int>() + 1 : 1}};
            if (addOn) next["pauses"][groupID]["added"] = true;
            RecordBackoff(next, group, now);
            next["history"].push_back({{"id", NewIdentifier()}, {"groupID", groupID}, {"groupName", group.at("name")},
                {"startedAt", ISOTime(std::max(now, opensAt))}, {"endsAt", ISOTime(until)}, {"reason", action.at("reason")}, {"reflection", action.at("reflection")}});
            // The anchor: the group that itself needed the most words (then the longest wait, then the first named).
            if (!addOn && (anchorID.empty() || words > anchorWords || (words == anchorWords && ownWait > anchorWait))) { anchorID = groupID; anchorWords = words; anchorWait = ownWait; }
            // A group that starts a new access here is no longer whatever it was before: not an anchor, not added.
            if (!continuing) EndBatch(next, groupID, now);
        }
        // What can later be added is judged against what the anchor group ITSELF needed, never the
        // batch's combined maximum, and never more than an earlier challenge in the same access proved.
        if (!anchorID.empty()) {
            Json record{{"words", anchorWords}, {"wait", anchorWait}, {"policy", Group(anchorID).at("temporaryPolicy")}, {"added", Json::array()}};
            if (next.contains("batches") && next.at("batches").contains(anchorID)) {
                const auto& old = next.at("batches").at(anchorID);
                record["words"] = std::min(anchorWords, old.at("words").get<int>()); record["wait"] = std::min(anchorWait, old.at("wait").get<int>());
                record["added"] = old.at("added");
            }
            next["batches"][anchorID] = std::move(record);
        }
        const std::string scope = batch ? " for " + std::to_string(ids.size()) + " groups" : std::string();
        message = wait > 0 ? "Temporary access opens in " + Minutes(wait) + " and lasts " + Minutes(minutes) + scope + "."
            : "Temporary access granted for " + Minutes(minutes) + scope + ".";
    } else if (type == "useBonusPeek") {
        // The downtime passage was typed: everything is checked again now, and only then does the bonus
        // peek start and its cost count.
        const auto& group = Group(action.at("groupID").get<std::string>());
        const auto unavailable = PeekUnavailable(document_);
        if (!unavailable.empty()) throw ChallengeEndedError(unavailable);
        const Json eligible = BonusPeekEligible(document_, group, now, weekday, minute);
        if (!eligible.at("ok").get<bool>()) throw ChallengeEndedError(group.at("name").get<std::string>() + ": " + eligible.at("reason").get<std::string>());
        const auto [endsAt, expiresAt] = StartBonusPeek(next, document_, group, eligible, now);
        message = "Bonus peek: " + group.at("name").get<std::string>() + " open on this device until " + ISOTime(endsAt) + ". These "
            + Minutes(eligible.at("cost").get<int>()) + " come back at " + ISOTime(expiresAt) + ".";
    } else throw std::runtime_error("Unknown passage action.");
    Commit(std::move(next), now); return {{"message", message}};
}
Json Workspace::Handle(const Json& command, int64_t now, int weekday, int minute) {
    const auto type = Text(command.at("type"));
    ObserveZone(now, weekday, minute);
    if (type == "snapshot") return {{"snapshot", Snapshot(now, weekday, minute)}};
    Json reply;
    if (type == "submitChallenge") reply = ApplyChallenge(command, now, weekday, minute);
    else {
        Require(command.at("revision") == std::to_string(document_.at("revision").get<uint64_t>()), "Settings changed. Close this dialog and refresh before saving.");
        // The groups a hall pass names: a non-empty list of distinct existing groups, each eligible now.
        const auto chosenGroups = [this](const Json& requested, const auto& eligibility) {
            Require(requested.is_array() && !requested.empty() && requested.size() <= kHallPassGroupsLimit, "Choose at least one blocking group.");
            Json ids = Json::array(); std::set<std::string> seen;
            for (const auto& item : requested) {
                const auto groupID = Text(item, 80);
                Require(seen.insert(groupID).second, "Each blocking group can be chosen once.");
                const auto& group = Group(groupID); const Json eligible = eligibility(group);
                if (!eligible.at("ok").get<bool>()) throw std::runtime_error(group.at("name").get<std::string>() + ": " + eligible.at("reason").get<std::string>());
                ids.push_back(groupID);
            }
            return ids;
        };
        if (type == "saveGroup") {
            auto group = CleanGroup(command.at("group")); ValidateGroup(group);
            auto next = document_; bool replaced = false;
            for (auto& old : next["groups"]) if (old.at("id") == group.at("id")) {
                Require(Unlocked(old, now) || SameOrStricter(old, group), "Unlock this group before weakening its restrictions.");
                old = group; replaced = true; break;
            }
            if (!replaced) { Require(next["groups"].size() < 256, "Maximum 256 groups."); next["groups"].push_back(group); }
            Commit(std::move(next), now); reply["message"] = "Blocking group saved by the service.";
        } else if (type == "deleteGroup") {
            const auto id = Text(command.at("groupID")); const auto& group = Group(id);
            Require(Unlocked(group, now), "Unlock this group before deleting it.");
            auto next = document_;
            auto& groups = next["groups"]; groups.erase(std::remove_if(groups.begin(), groups.end(), [&](const auto& g){ return g.at("id") == id; }), groups.end());
            EndBatch(next, id, now);
            next["pauses"].erase(id); next["unlocks"].erase(id); Commit(std::move(next), now); reply["message"] = "Blocking group deleted.";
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
            auto next = document_; next["enabled"] = command.at("enabled"); Commit(std::move(next), now); reply["message"] = "Application enforcement setting saved. Check the filter status for acknowledgement.";
        } else if (type == "requestTemporaryAccess") {
            const auto primary = Group(Text(command.at("groupID"))).at("id").get<std::string>();
            // With `groupIDs`: every group to open with this one request, `groupID` included.
            const bool batch = command.contains("groupIDs");
            Json ids = Json::array({primary});
            if (batch) {
                const auto& requested = command.at("groupIDs");
                Require(requested.is_array() && requested.size() >= 2 && requested.size() <= kBatchGroupsLimit, "Choose 2 to 16 blocking groups to open together.");
                ids = Json::array(); std::set<std::string> seen;
                for (const auto& item : requested) {
                    const auto id = Group(Text(item, 80)).at("id").get<std::string>();
                    Require(seen.insert(id).second, "Each blocking group can be chosen once.");
                    ids.push_back(id);
                }
                Require(seen.contains(primary), "The groups to open must include the one this request is for.");
            }
            Require(command.at("minutes").is_number_integer(), "Choose an allowed duration.");
            const int minutes = command.at("minutes").get<int>();
            Require(std::find(std::begin(kDurations), std::end(kDurations), minutes) != std::end(kDurations), "Choose an allowed duration.");
            Require(command.at("reason") == "conscious" || command.at("reason") == "edulgence", "Choose the reason for this exception.");
            const auto reflectionText = Text(command.at("reflection"), 1120);
            std::istringstream reflection(reflectionText);
            std::string word; int count = 0; while (reflection >> word) ++count;
            Require(count >= 4, "Describe what this time is for in at least four words.");
            // The one challenge: the longest passage any group needs for these minutes now, and the longest wait.
            int words = 0, wait = 0; std::string wordsSetBy, waitSetBy; bool anyLive = false;
            for (const auto& item : ids) {
                const auto& group = Group(item.get<std::string>());
                const int own = WaitMinutes(group.at("temporaryPolicy"));
                if (own > wait) { wait = own; waitSetBy = item.get<std::string>(); }
            }
            for (const auto& item : ids) {
                const auto id = item.get<std::string>(); const auto& group = Group(id); const auto& policy = group.at("temporaryPolicy");
                // Each group passes exactly what its own request would have to, with the batch's wait.
                const std::string prefix = batch ? group.at("name").get<std::string>() + ": " : std::string();
                const auto require = [&](bool condition, const char* text) { if (!condition) throw std::runtime_error(prefix + text); };
                require(policy.at("allowed").get<bool>(), "This group's saved policy does not allow temporary access.");
                require(minutes <= policy.at("maximumMinutes").get<int>(), "Choose an allowed duration.");
                const int64_t scheduled = PauseUntil(document_, id), opening = now + static_cast<int64_t>(wait) * 60;
                const bool live = PauseLive(document_, id, now); anyLive = anyLive || live;
                const int used = live ? document_.at("pauses").at(id).value("total", 0) : 0;
                require(used + minutes <= policy.at("maximumMinutes").get<int>(), "This allowance session would exceed its saved maximum.");
                if (live && opening > scheduled) throw std::runtime_error(prefix + AlreadyScheduled(scheduled, now));
                if (const int own = PassageWords(group, now, minutes); own > words) { words = own; wordsSetBy = id; }
            }
            // Only validated fields are kept with the passage.
            Json action{{"type", "requestTemporaryAccess"}, {"groupID", primary}, {"minutes", minutes},
                {"reason", command.at("reason").get<std::string>()}, {"reflection", reflectionText}};
            std::string detail;
            if (!batch) {
                if (wait > 0) detail = anyLive ? "These " + Minutes(minutes) + " extend your scheduled temporary access."
                    : "Access opens " + Minutes(wait) + " after you finish the passage, then lasts " + Minutes(minutes) + ".";
                return Challenge(action, words, now, "Temporary access: " + Group(primary).at("name").get<std::string>(), detail);
            }
            action["groupIDs"] = ids;
            detail = "One " + std::to_string(words) + "-word passage opens " + std::to_string(ids.size()) + " groups for " + Minutes(minutes)
                + " (the passage is set by " + Group(wordsSetBy).at("name").get<std::string>() + ").";
            if (wait > 0) detail += " Access opens " + Minutes(wait) + " after you finish the passage (the wait is set by "
                + Group(waitSetBy).at("name").get<std::string>() + "); blocking continues until then.";
            auto issued = Challenge(action, words, now, "Temporary access: " + std::to_string(ids.size()) + " groups", detail);
            Json summary{{"groupIDs", ids}, {"minutes", minutes}, {"words", words}, {"waitMinutes", wait}, {"wordsSetBy", wordsSetBy}};
            if (wait > 0) summary["waitSetBy"] = waitSetBy;
            issued["challenge"]["batch"] = std::move(summary);
            return issued;
        } else if (type == "addToTemporaryAccess") {
            // No challenge: every group must be strictly weaker than the anchor whose challenge was performed
            // (Addable), and none outlasts it. Each uses its own budget and records its own backoff and history.
            const auto anchorID = Text(command.at("anchorGroupID"), 80); const auto anchorName = Group(anchorID).at("name").get<std::string>();
            Require(OpenAnchor(anchorID, now) != nullptr, "That temporary access is no longer open. Nothing was added.");
            const auto& requested = command.at("groupIDs");
            Require(requested.is_array() && !requested.empty() && requested.size() <= kBatchGroupsLimit, "Choose 1 to 16 blocking groups to add.");
            auto next = document_; std::set<std::string> seen; std::vector<std::string> names; int64_t latest = 0;
            for (const auto& item : requested) {
                const auto id = Text(item, 80); const auto& group = Group(id);
                Require(seen.insert(id).second, "Each blocking group can be chosen once.");
                const auto offer = Addable(anchorID, group, now);
                if (!offer.ok) throw std::runtime_error(group.at("name").get<std::string>() + ": " + offer.reason);
                next["pauses"][id] = {{"opensAt", now}, {"until", offer.until}, {"total", offer.minutes}, {"grants", 1}, {"added", true}};
                RecordBackoff(next, group, now);
                next["history"].push_back({{"id", NewIdentifier()}, {"groupID", id}, {"groupName", group.at("name")},
                    {"startedAt", ISOTime(now)}, {"endsAt", ISOTime(offer.until)}, {"reason", "unspecified"}});
                // An added group is never an anchor: anything left from an earlier access of its own goes.
                EndBatch(next, id, now);
                next["batches"][anchorID]["added"].push_back({{"id", id}, {"until", offer.until}});
                names.push_back(group.at("name").get<std::string>()); latest = std::max(latest, offer.until);
            }
            Commit(std::move(next), now);
            reply["message"] = "Added " + JoinedNames(names) + " to " + anchorName + "'s temporary access until " + ISOTime(latest) + ".";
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
            // Ending the access other groups were added to ends them too; they were never to outlast it.
            auto next = document_; const bool added = EndBatch(next, id, now); next["pauses"].erase(id); Commit(std::move(next), now);
            reply["message"] = pending ? "Scheduled temporary access cancelled. Blocking continues." : "Temporary access ended. The normal schedule applies again.";
            if (added) reply["message"] = reply.at("message").get<std::string>() + " The groups added to it ended too.";
        } else if (type == "useHallPass") {
            // No passage and no wait: the allowance, the groups' settings and the explanation are the whole check.
            const auto unavailable = HallPassUnavailable(document_, now);
            if (!unavailable.empty()) throw std::runtime_error(unavailable);
            const auto& minutesValue = command.at("minutes");
            Require(Integer(minutesValue, 1, kHallPassMaximumMinutes) && std::find(std::begin(kHallPassDurations), std::end(kHallPassDurations),
                minutesValue.get<int>()) != std::end(kHallPassDurations), "Choose 30 minutes, or 1, 2, 4 or 8 hours.");
            const int minutes = minutesValue.get<int>();
            const Json groupIDs = chosenGroups(command.at("groupIDs"), [](const Json& group) { return HallPassEligible(group); });
            const auto reason = HallPassReason(command.at("reason"));
            const int64_t endsAt = now + static_cast<int64_t>(minutes) * 60;
            auto next = document_;
            if (!next.contains("hallPassUses")) next["hallPassUses"] = Json::array();
            next["hallPassUses"].push_back(now);
            next["hallPassActive"] = {{"groupIDs", groupIDs}, {"startedAt", now}, {"endsAt", endsAt}, {"reason", reason}};
            // One bypass entry per group. The temporary-access budget, backoff and pauses are untouched.
            for (const auto& groupID : groupIDs) next["history"].push_back({{"id", NewIdentifier()}, {"groupID", groupID},
                {"groupName", Group(groupID.get<std::string>()).at("name")}, {"startedAt", ISOTime(now)}, {"endsAt", ISOTime(endsAt)},
                {"reason", "hallPass"}, {"explanation", reason}});
            Commit(std::move(next), now);
            reply["message"] = "Hall pass started on this device until " + ISOTime(endsAt) + ". Blocking resumes then.";
        } else if (type == "endHallPass") {
            const int64_t end = HallPassEnd(document_, now);
            if (end == 0) reply["message"] = "No hall pass is running.";
            else {
                // Ended early, not given back: the use stays counted. Its bypass entries now end here.
                const auto& active = document_.at("hallPassActive");
                const auto startedAt = ISOTime(active.at("startedAt").get<int64_t>()), endsAt = ISOTime(active.at("endsAt").get<int64_t>());
                auto next = document_;
                for (auto& entry : next["history"])
                    if (entry.at("reason") == "hallPass" && entry.at("startedAt") == startedAt && entry.at("endsAt") == endsAt) entry["endsAt"] = ISOTime(now);
                next.erase("hallPassActive");
                Commit(std::move(next), now);
                reply["message"] = "Hall pass ended. Blocking applies again; the pass is not given back.";
            }
        } else if (type == "setHallPassesPerWeek") {
            Require(Integer(command.at("value"), 0, 7), "Choose 0 to 7 hall passes per week.");
            const int value = command.at("value").get<int>(), current = HallPassesPerWeek(document_, now);
            auto next = document_; NormalizeHallPass(next, now);
            if (value <= current) {
                // Fewer passes is stricter, so it applies at once and replaces any raise still waiting.
                next["hallPassesPerWeek"] = value; next.erase("hallPassesPerWeekPending");
                Commit(std::move(next), now);
                reply["message"] = "Hall passes set to " + std::to_string(value) + " per week.";
            } else if (next.contains("hallPassesPerWeekPending") && next.at("hallPassesPerWeekPending").at("value") == value) {
                reply["message"] = "Hall passes already rise to " + std::to_string(value) + " per week at "
                    + ISOTime(next.at("hallPassesPerWeekPending").at("effectiveAt").get<int64_t>()) + ".";
            } else {
                // More passes loosens, so it waits 7 days; a newer raise replaces an older one and starts over.
                const int64_t effectiveAt = now + kHallPassRaiseDelay;
                next["hallPassesPerWeekPending"] = {{"value", value}, {"effectiveAt", effectiveAt}};
                Commit(std::move(next), now);
                reply["message"] = "Hall passes rise to " + std::to_string(value) + " per week at " + ISOTime(effectiveAt) + ". Until then "
                    + std::to_string(current) + " per week apply.";
            }
        } else if (type == "cancelHallPassChange") {
            const bool waiting = document_.contains("hallPassesPerWeekPending")
                && now < document_.at("hallPassesPerWeekPending").at("effectiveAt").get<int64_t>();
            if (!waiting) reply["message"] = "No hall pass change is waiting.";
            else {
                auto next = document_; next.erase("hallPassesPerWeekPending"); Commit(std::move(next), now);
                reply["message"] = "Hall pass change cancelled. " + std::to_string(HallPassesPerWeek(document_, now)) + " per week still apply.";
            }
        } else if (type == "usePeek") {
            // No passage, no explanation, no end-early and no extension: one short look at one group, from
            // that group's own allowance. `groupIDs` with exactly one group is accepted from older screens.
            const auto unavailable = PeekUnavailable(document_);
            if (!unavailable.empty()) throw std::runtime_error(unavailable);
            Json requested;
            if (command.contains("groupID")) requested = command.at("groupID");
            else {
                Require(command.contains("groupIDs") && command.at("groupIDs").is_array() && !command.at("groupIDs").empty(), "Choose a blocking group to peek at.");
                Require(command.at("groupIDs").size() == 1, "A peek covers one group. Peek at each group on its own.");
                requested = command.at("groupIDs")[0];
            }
            const auto groupID = Text(requested, 80);
            const auto& group = Group(groupID);
            const auto groupName = group.at("name").get<std::string>();
            const Json eligible = PeekEligible(document_, group, now, weekday, minute);
            if (!eligible.at("ok").get<bool>()) throw std::runtime_error(groupName + ": " + eligible.at("reason").get<std::string>());
            // As long as the effective length: the length in force less any unexpired bonus peek costs.
            const int minutes = std::min(kPeekMaximumMinutes, PeekEffectiveMinutes(document_, now));
            const int64_t endsAt = now + static_cast<int64_t>(minutes) * 60;
            auto next = document_;
            if (!next.contains("peekUses")) next["peekUses"] = Json::object();
            next["peekUses"][groupID] = now;
            if (!next.contains("peekActives")) next["peekActives"] = Json::array();
            next["peekActives"].push_back({{"groupID", groupID}, {"startedAt", now}, {"endsAt", endsAt}, {"minutes", minutes}});
            // One bypass entry. Other groups' peeks, hall passes, temporary-access pauses, budget and backoff are untouched.
            next["history"].push_back({{"id", NewIdentifier()}, {"groupID", groupID}, {"groupName", groupName},
                {"startedAt", ISOTime(now)}, {"endsAt", ISOTime(endsAt)}, {"reason", "peek"}});
            Commit(std::move(next), now);
            reply["message"] = "Peek: " + groupName + " open on this device until " + ISOTime(endsAt) + ".";
        } else if (type == "useBonusPeek") {
            // Once a group's regular peek is used: one more look at it, as long as a peek is now, paid for by
            // shortening every peek by ceil(L/5) minutes for the cost duration. The regular peek's timer is untouched.
            const auto unavailable = PeekUnavailable(document_);
            if (!unavailable.empty()) throw std::runtime_error(unavailable);
            Require(command.contains("groupID"), "Choose a blocking group to peek at.");
            const auto groupID = Text(command.at("groupID"), 80);
            const auto& group = Group(groupID);
            const auto groupName = group.at("name").get<std::string>();
            const Json eligible = BonusPeekEligible(document_, group, now, weekday, minute);
            if (!eligible.at("ok").get<bool>()) throw std::runtime_error(groupName + ": " + eligible.at("reason").get<std::string>());
            const int cost = eligible.at("cost").get<int>();
            // During downtime the passage comes first: nothing starts and no cost is taken until it is accepted.
            if (eligible.contains("passageWords")) {
                return Challenge({{"type", "useBonusPeek"}, {"groupID", groupID}}, eligible.at("passageWords").get<int>(), now, "Bonus peek: " + groupName,
                    "Peek downtime is on, so a bonus peek needs this passage first. It lasts " + Minutes(eligible.at("minutes").get<int>()) + " and costs "
                    + Minutes(cost) + " off every peek for " + std::to_string(PeekInForce(document_, now).bonusPenaltyDays) + " day(s).");
            }
            auto next = document_;
            const auto [endsAt, expiresAt] = StartBonusPeek(next, document_, group, eligible, now);
            Commit(std::move(next), now);
            reply["message"] = "Bonus peek: " + groupName + " open on this device until " + ISOTime(endsAt) + ". Peeks are "
                + Minutes(PeekEffectiveMinutes(document_, now)) + " now; these " + Minutes(cost) + " come back at " + ISOTime(expiresAt) + ".";
        } else if (type == "setPeekSettings") {
            Require(Integer(command.at("minutes"), 1, kPeekMaximumMinutes) && Integer(command.at("intervalHours"), 1, kPeekMaximumIntervalHours),
                "Choose a peek of 1 to 30 minutes, every 1 to 24 hours.");
            Require(!command.contains("bonusPenaltyDays") || Integer(command.at("bonusPenaltyDays"), 1, kPeekMaximumBonusPenaltyDays),
                "Choose a bonus peek cost lasting 1 to 14 days.");
            const int minutes = command.at("minutes").get<int>(), hours = command.at("intervalHours").get<int>();
            const auto current = PeekInForce(document_, now);
            const Json currentDowntime = PeekDowntime(document_, now);
            auto next = document_; NormalizePeek(next, now);
            // Absent: keep the downtime currently requested, the waiting one if any, else the one in force.
            const Json downtime = command.contains("downtime") ? CleanDowntime(command.at("downtime"))
                : next.contains("peekPending") ? next.at("peekPending").value("downtime", currentDowntime) : currentDowntime;
            // What the request adds to the covered week applies at once; what it would uncover waits with the
            // rest. Until then the windows in force cover both.
            const auto covered = DowntimeCoverage(currentDowntime), wanted = DowntimeCoverage(downtime);
            const bool downtimeTightens = CoversAll(wanted, covered);
            Json tightDowntime = downtimeTightens ? downtime : currentDowntime;
            if (!downtimeTightens && !CoversAll(covered, wanted)) {
                tightDowntime = currentDowntime; for (const auto& window : downtime) tightDowntime.push_back(window);
                if (tightDowntime.size() > kPeekDowntimeWindowsLimit) tightDowntime = WindowsFromCoverage(covered | wanted);
                Require(tightDowntime.size() <= kPeekDowntimeWindowsLimit,
                    "That change needs more than 16 windows while the removed hours wait. Change fewer windows at a time.");
            }
            if (tightDowntime.empty()) next.erase("peekDowntime"); else next["peekDowntime"] = tightDowntime;
            // Absent: keep the cost duration currently requested, the waiting one if any, else the one in force.
            const int days = command.contains("bonusPenaltyDays") ? command.at("bonusPenaltyDays").get<int>()
                : next.contains("peekPending") ? next.at("peekPending").value("bonusPenaltyDays", current.bonusPenaltyDays) : current.bonusPenaltyDays;
            // Tightening applies at once, each part on its own: a shorter peek, a longer interval, a longer-lasting cost.
            const PeekSettings tight{std::min(current.minutes, minutes), std::max(current.intervalHours, hours), std::max(current.bonusPenaltyDays, days)};
            next["peekMinutes"] = tight.minutes; next["peekIntervalHours"] = tight.intervalHours; next["peekBonusPenaltyDays"] = tight.bonusPenaltyDays;
            const PeekSettings requested{minutes, hours, days};
            const std::string downtimeText = downtime.empty() && currentDowntime.empty() ? std::string()
                : " Peek downtime: " + std::to_string(downtime.size()) + (downtime.size() == 1 ? " window." : " windows.");
            if (minutes <= current.minutes && hours >= current.intervalHours && days >= current.bonusPenaltyDays && downtimeTightens) {
                next.erase("peekPending");
                reply["message"] = "Peek set to " + PeekDescription(requested) + "." + downtimeText;
            } else if (next.contains("peekPending") && next.at("peekPending").at("minutes") == minutes && next.at("peekPending").at("intervalHours") == hours
                && next.at("peekPending").value("bonusPenaltyDays", current.bonusPenaltyDays) == days
                && next.at("peekPending").value("downtime", currentDowntime) == downtime) {
                reply["message"] = "This peek change already applies at " + ISOTime(next.at("peekPending").at("effectiveAt").get<int64_t>()) + ".";
            } else {
                // A longer or more frequent peek, or a shorter-lasting cost, loosens, so the whole request waits
                // 4 days; a newer one starts over. Costs already taken keep their recorded expiry.
                const int64_t effectiveAt = now + kPeekLooseningDelay;
                next["peekPending"] = {{"minutes", minutes}, {"intervalHours", hours}, {"bonusPenaltyDays", days}, {"downtime", downtime}, {"effectiveAt", effectiveAt}};
                reply["message"] = "Peeks of " + PeekDescription(requested) + " apply at " + ISOTime(effectiveAt) + ". Until then: "
                    + PeekDescription(tight) + "." + (downtimeTightens ? downtimeText : " The peek downtime hours being removed stay until then too.");
            }
            if (next != document_) Commit(std::move(next), now);
            ObserveZone(now, weekday, minute); // Downtime may be new with this command: the offset it was set under counts from now.
        } else if (type == "cancelPeekChange") {
            const bool waiting = document_.contains("peekPending") && now < document_.at("peekPending").at("effectiveAt").get<int64_t>();
            if (!waiting) reply["message"] = "No peek change is waiting.";
            else {
                auto next = document_; next.erase("peekPending"); Commit(std::move(next), now);
                reply["message"] = "Peek change cancelled. " + PeekDescription(PeekInForce(document_, now)) + " still apply.";
            }
        } else throw std::runtime_error("This Windows capability is not available. No change was made.");
    }
    reply["snapshot"] = Snapshot(now, weekday, minute); return reply;
}
std::vector<std::string> Workspace::ActiveApplications(int64_t now, int weekday, int minute) const {
    std::set<std::string> paths;
    if (document_.at("enabled").get<bool>()) for (const auto& g : document_.at("groups")) {
        if (!g.at("enabled").get<bool>() || PauseOpen(document_, g.at("id").get<std::string>(), now) || HallPassCovers(document_, g, now)
            || PeekCovers(document_, g, now) || !Scheduled(g, weekday, minute)) continue;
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
        // A hall pass on this device stops the group blocking until its end, reported like a pause.
        const bool hallPass = HallPassCovers(document_, g, now);
        const int64_t hallPassEnd = HallPassEnd(document_, now);
        g["hallPassAllowed"] = g.value("hallPassAllowed", true);
        g["hallPassEligible"] = HallPassEligible(g);
        // A peek on this device is reported the same way.
        const bool peek = PeekCovers(document_, g, now);
        const int64_t peekEnd = PeekEnd(document_, id, now), peekAvailableAt = PeekAvailableAt(document_, id, now);
        g["peekEligible"] = PeekEligible(document_, g, now, weekday, minute);
        g["bonusPeek"] = BonusPeekEligible(document_, g, now, weekday, minute);
        if (peekAvailableAt != 0) g["peekAvailableAt"] = ISOTime(peekAvailableAt);
        g["temporaryPolicy"]["waitMinutes"] = WaitMinutes(g.at("temporaryPolicy"));
        g["temporaryPolicy"]["durations"] = Durations(document_, g, now);
        g["unlock"] = UnlockState(document_, g, now);
        // A pending grant never changes status: blocking continues through the wait.
        g["status"] = !active ? "disabled" : open || hallPass || peek ? "suspended" : scheduled ? "blocking" : "allowed";
        g["detail"] = !active ? "Application blocking disabled" : hallPass ? "Paused by a hall pass on this device until " + ISOTime(hallPassEnd)
            : peek ? "Paused by a peek on this device until " + ISOTime(peekEnd) : open ? "Temporarily suspended" : scheduled
            ? (pending ? "Blocking until scheduled temporary access opens" : std::string("Scheduled to block application networking")) : "Outside this group's blocking windows";
        if (open) g["suspendedUntil"] = ISOTime(until);
        if (hallPass) {
            g["hallPassUntil"] = ISOTime(hallPassEnd);
            if (active) g["now"] = {{"state", "paused"}, {"changesAt", ISOTime(hallPassEnd)}, {"headline", "Hall pass until " + ISOTime(hallPassEnd)}};
        }
        if (peek) {
            g["peekUntil"] = ISOTime(peekEnd);
            const std::string kind = PeekBonusRunning(document_, id, now) ? "Bonus peek" : "Peek";
            if (active && !hallPass) g["now"] = {{"state", "paused"}, {"changesAt", ISOTime(peekEnd)}, {"headline", kind + " until " + ISOTime(peekEnd)}};
        }
        if (pending) {
            g["accessOpensAt"] = ISOTime(opensAt);
            // "waiting" is a blocking state, so it is reported only while a block is in force (as on Apple).
            if (active && scheduled && !hallPass && !peek) g["now"] = {{"state", "waiting"}, {"changesAt", ISOTime(opensAt)},
                {"headline", "Access opens in " + DurationText(opensAt - now) + " \xC2\xB7 blocking until then"}};
        }
        // While an anchor is open: whether this group can be added to its access. The first anchor that
        // would take it, else the one ending last (with its reason). Never for a group that is an open anchor itself.
        if (document_.contains("batches") && OpenAnchor(id, now) == nullptr) {
            std::optional<std::pair<std::string, AddOffer>> chosen;
            for (const auto& anchor : document_.at("groups")) {
                const auto anchorID = anchor.at("id").get<std::string>();
                if (OpenAnchor(anchorID, now) == nullptr) continue;
                const auto offer = Addable(anchorID, g, now);
                if (offer.ok) { chosen = {anchorID, offer}; break; }
                if (!chosen || PauseUntil(document_, anchorID) > PauseUntil(document_, chosen->first)) chosen = {anchorID, offer};
            }
            if (chosen) {
                Json addable{{"ok", chosen->second.ok}, {"anchorGroupID", chosen->first}, {"untilAt", ISOTime(chosen->second.until)}};
                if (!chosen->second.ok) addable["reason"] = chosen->second.reason;
                g["batchAddable"] = std::move(addable);
            }
        }
        g["canEdit"] = Unlocked(g, now);
        // The one-hour passage; longer durations need twice it (the UI multiplies).
        g["temporaryPassageWords"] = PassageWords(g, now);
        groups.push_back(std::move(g));
    }
    // The anchors open now, each with the groups added to it that still have the pause they were given.
    Json batches = Json::array();
    if (document_.contains("batches")) for (const auto& group : document_.at("groups")) {
        const auto id = group.at("id").get<std::string>(); const Json* record = OpenAnchor(id, now);
        if (record == nullptr) continue;
        Json added = Json::array();
        for (const auto& entry : record->at("added")) if (AddedLive(document_, entry, now)) added.push_back(entry.at("id"));
        batches.push_back({{"anchorGroupID", id}, {"untilAt", ISOTime(PauseUntil(document_, id))}, {"groupIDs", std::move(added)}});
    }
    Json result{{"schema", 1}, {"platform", "windows"}, {"revision", std::to_string(document_.at("revision").get<uint64_t>())},
        {"capabilities", {"editGroups", "temporaryAccess", "pickApplications", "enforcementControl", "hallPass", "peek", "bonusPeek", "peekDowntime", "batchAccess"}},
        {"enforcementEnabled", document_.at("enabled")},
        {"enforcement", {{"state", "unknown"}, {"title", "Waiting for filter acknowledgement"}, {"detail", "Application-network enforcement only. Website filtering and all-device sync are not available on Windows yet."}}},
        {"sync", {{"state", "unavailable"}, {"detail", "Stored securely on this Windows device. All-device lockdowns and retreats are unavailable until sync is connected."}}},
        {"groups", groups}, {"retreats", Json::array()}, {"bypasses", document_.at("history")}, {"lockdown", nullptr},
        {"hallPass", HallPassSnapshot(document_, now)}, {"peek", PeekSnapshot(document_, now, weekday, minute)}};
    if (!batches.empty()) result["accessBatches"] = std::move(batches);
    return result;
}
}
