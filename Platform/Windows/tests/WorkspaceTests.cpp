#include "Workspace.h"
#include <iostream>
#include <sstream>
#include <stdexcept>
#include <string>
using namespace holdfast;
int checks = 0;
void Check(bool value, const char* label) { ++checks; if (!value) throw std::runtime_error(label); }
template<class F> void Reject(F fn, const char* label) { bool rejected = false; try { fn(); } catch (...) { rejected = true; } Check(rejected, label); }
Json Group() {
    return {{"id", "test"}, {"name", "Test apps"}, {"enabled", true}, {"domains", Json::array()}, {"applications", {"C:\\Apps\\probe.exe"}},
        {"schedule", {{"mode", "block"}, {"slots", {{{"id", "window"}, {"weekdays", {1,2,3,4,5,6,7}}, {"startMinutes", 0}, {"endMinutes", 1440}}}}}},
        {"changePolicy", {{"kind", "passage"}, {"words", 20}, {"delayDays", 0}}},
        {"temporaryPolicy", {{"allowed", true}, {"words", 20}, {"maximumMinutes", 60}, {"resetDays", 2}}}};
}
Json WaitGroup(int wait) { auto g = Group(); g["temporaryPolicy"]["waitMinutes"] = wait; return g; }
Json Run(Workspace& w, Json command, int64_t now) {
    if (command.at("type") == "requestTemporaryAccess" && !command.contains("reflection")) command["reflection"] = "Read one intentional article";
    if (!command.contains("revision")) command["revision"] = std::to_string(w.document().at("revision").get<uint64_t>());
    return w.Handle(command, now, 2, 600);
}
Json Request(Workspace& w, int minutes, int64_t now) {
    return Run(w, {{"type", "requestTemporaryAccess"}, {"groupID", "test"}, {"minutes", minutes}, {"reason", "conscious"}}, now).at("challenge");
}
Json Submit(Workspace& w, const Json& challenge, int64_t now) {
    return Run(w, {{"type", "submitChallenge"}, {"challengeID", challenge.at("id")}, {"typed", challenge.at("passage")}}, now);
}
bool Blocked(const Workspace& w, int64_t now) { return w.ActiveApplications(now, 2, 600).size() == 1; }
Json Snap(const Workspace& w, int64_t now) { return w.Snapshot(now, 2, 600).at("groups")[0]; }
bool Mentions(const Json& text, const std::string& part) { return text.get<std::string>().find(part) != std::string::npos; }
template<class F> bool RejectsWith(F fn, const std::string& part) { try { fn(); } catch (const std::exception& e) { return std::string(e.what()).find(part) != std::string::npos; } return false; }
template<class F> bool RejectsChallengeEnded(F fn) { try { fn(); } catch (const ChallengeEndedError&) { return true; } catch (...) { return false; } return false; }
template<class F> bool RejectsRetryable(F fn) { try { fn(); } catch (const ChallengeEndedError&) { return false; } catch (const std::exception&) { return true; } return false; }
// One enforced group with the given wait; the saver keeps `disk` current.
struct Fixture {
    Json disk = Workspace::Empty();
    Workspace w{Workspace::Empty(), [this](const Json& value){ disk = value; }};
    Fixture(int wait, int64_t now) : Fixture(WaitGroup(wait), now) {}
    Fixture(const Json& group, int64_t now) { Run(w, {{"type", "saveGroup"}, {"group", group}}, now); Run(w, {{"type", "setEnforcement"}, {"enabled", true}}, now); }
    const Json& pause() const { return disk.at("pauses").at("test"); }
};
void WaitTests() {
    // Old saved data without waitMinutes still loads and means no wait; old pauses without opensAt are open.
    Json legacy = Workspace::Empty(); legacy["enabled"] = true; legacy["groups"].push_back(Group());
    legacy["pauses"]["test"] = {{"until", 5000}, {"total", 10}, {"grants", 1}};
    Workspace old(legacy, [](auto&){});
    Check(old.document().at("groups")[0].at("temporaryPolicy").at("waitMinutes") == 0, "missing waitMinutes decodes as zero");
    Check(Snap(old, 4000).at("temporaryPolicy").at("waitMinutes") == 0, "snapshot emits waitMinutes");
    Check(!Blocked(old, 4000) && Snap(old, 4000).contains("suspendedUntil") && !Snap(old, 4000).contains("accessOpensAt"), "pause without opensAt is open since grant");
    Check(Blocked(old, 5000), "legacy pause still ends");
    // Validation of waitMinutes.
    int64_t t = 2000000; Json sink; Workspace v(Workspace::Empty(), [&](const Json& value){ sink = value; });
    for (const Json& bad : {Json(-1), Json(1441), Json(1.5), Json("10")}) {
        auto g = Group(); g["id"] = "bad"; g["temporaryPolicy"]["waitMinutes"] = bad;
        Reject([&]{ Run(v, {{"type", "saveGroup"}, {"group", g}}, t); }, "invalid waitMinutes rejected");
    }
    Run(v, {{"type", "saveGroup"}, {"group", WaitGroup(0)}}, t);
    auto longest = WaitGroup(0); longest["id"] = "max"; longest["temporaryPolicy"]["waitMinutes"] = 1440;
    Run(v, {{"type", "saveGroup"}, {"group", longest}}, t);
    Check(sink.at("groups").size() == 2 && sink.at("groups")[1].at("temporaryPolicy").at("waitMinutes") == 1440, "waitMinutes 0 and 1440 accepted");
    Run(v, {{"type", "saveGroup"}, {"group", Group()}}, t);
    Check(sink.at("groups")[0].at("temporaryPolicy").at("waitMinutes") == 0, "saved group without waitMinutes stores zero");
    Run(v, {{"type", "saveGroup"}, {"group", WaitGroup(30)}}, t);
    Reject([&]{ Run(v, {{"type", "saveGroup"}, {"group", WaitGroup(10)}}, t); }, "lowering the wait needs unlock");
    // SameOrStricter.
    Check(!Workspace::SameOrStricter(WaitGroup(30), WaitGroup(10)), "shorter wait weakens");
    Check(!Workspace::SameOrStricter(WaitGroup(10), Group()), "dropping the wait weakens");
    Check(Workspace::SameOrStricter(WaitGroup(10), WaitGroup(30)) && Workspace::SameOrStricter(WaitGroup(10), WaitGroup(10))
        && Workspace::SameOrStricter(Group(), WaitGroup(10)), "longer or equal wait is stricter");
    // Grant timing: blocked through the wait, open from opensAt until until.
    for (int wait : {10, 30}) {
        Fixture f(wait, t);
        auto c = Request(f.w, 30, t);
        Check(Mentions(c.at("detail"), "Access opens " + std::to_string(wait) + " minutes after you finish the passage, then lasts 30 minutes."), "challenge states the wait");
        auto reply = Submit(f.w, c, t);
        const int64_t opens = t + wait * 60, until = opens + 1800;
        Check(reply.at("message").get<std::string>() == "Temporary access opens in " + std::to_string(wait) + " minutes and lasts 30 minutes.", "grant reply states wait and duration clearly");
        Check(f.pause().at("opensAt") == opens && f.pause().at("until") == until && f.pause().at("total") == 30, "pending pause recorded");
        Check(f.disk.at("history")[0].at("startedAt").get<std::string>() == ISOTime(opens) && f.disk.at("history")[0].at("endsAt").get<std::string>() == ISOTime(until), "history spans opensAt to until");
        auto g = Snap(f.w, t);
        Check(Blocked(f.w, t) && g.at("status") == "blocking", "still blocked right after the passage");
        Check(g.at("accessOpensAt").get<std::string>() == ISOTime(opens) && !g.contains("suspendedUntil"), "pending snapshot has accessOpensAt only");
        Check(g.at("now").at("state") == "waiting" && g.at("now").at("changesAt").get<std::string>() == ISOTime(opens) && Mentions(g.at("now").at("headline"), "Access opens in " + std::to_string(wait) + " minutes"), "pending snapshot is waiting");
        Check(Blocked(f.w, opens - 1) && !Snap(f.w, opens - 1).contains("suspendedUntil"), "blocked one second before opening");
        g = Snap(f.w, opens);
        Check(!Blocked(f.w, opens) && g.at("status") == "suspended" && g.at("suspendedUntil").get<std::string>() == ISOTime(until)
            && !g.contains("accessOpensAt") && !g.contains("now"), "open at opensAt");
        Check(Blocked(f.w, until) && !Snap(f.w, until).contains("suspendedUntil") && !Snap(f.w, until).contains("accessOpensAt"), "blocked again at until");
    }
    // Cancel while pending: no passage, blocking continues, counters kept.
    {
        Fixture f(10, t); Submit(f.w, Request(f.w, 10, t), t);
        auto reply = Run(f.w, {{"type", "cancelTemporaryAccess"}, {"groupID", "test"}}, t + 60);
        Check(!f.disk.at("pauses").contains("test") && !reply.at("snapshot").at("groups")[0].contains("accessOpensAt"), "cancel removes pending pause");
        Check(Blocked(f.w, t + 60) && Blocked(f.w, t + 600) && f.disk.at("backoff").at("test").at("grants") == 1, "cancelled pending grant never opens and is not refunded");
    }
    // Stacking: contiguous requests extend; a request that would leave a gap is refused.
    {
        Fixture f(10, t); Submit(f.w, Request(f.w, 10, t), t);                 // opens t+600, until t+1200
        auto c = Request(f.w, 10, t + 300);
        Check(Mentions(c.at("detail"), "extend your scheduled temporary access"), "stacking detail explains extension");
        Submit(f.w, c, t + 300);                                                 // new opening t+900 <= t+1200
        Check(f.pause().at("opensAt") == t + 600 && f.pause().at("until") == t + 1800 && f.pause().at("total") == 20 && f.pause().at("grants") == 2, "pending stack keeps opensAt and extends until");
        Check(Blocked(f.w, t + 599) && !Blocked(f.w, t + 600) && !Blocked(f.w, t + 1799) && Blocked(f.w, t + 1800), "stacked access is one contiguous window");
        Check(RejectsWith([&]{ Request(f.w, 10, t + 1500); }, "Access is already scheduled. Request more after it ends in 5 minutes."), "gap refused before issuing a passage");
        auto late = Request(f.w, 10, t + 1100);                                  // t+1700 <= t+1800 when requested
        Check(RejectsWith([&]{ Submit(f.w, late, t + 1300); }, "Access is already scheduled") && RejectsChallengeEnded([&]{ Submit(f.w, late, t + 1300); }), "gap re-checked when the passage is accepted");
        Check(f.pause().at("until") == t + 1800 && f.pause().at("grants") == 2, "refused stack leaves the pause unchanged");
    }
    // Wait 0 keeps today's behaviour.
    {
        Fixture f(0, t); auto c = Request(f.w, 10, t);
        Check(!Mentions(c.at("detail"), "Access opens"), "no wait wording without a wait");
        auto reply = Submit(f.w, c, t);
        Check(reply.at("message").get<std::string>() == "Temporary access granted for 10 minutes.", "zero wait reply states granted duration");
        Check(!Blocked(f.w, t) && Snap(f.w, t).at("suspendedUntil").get<std::string>() == ISOTime(t + 600) && !Snap(f.w, t).contains("accessOpensAt"), "zero wait opens immediately");
        Submit(f.w, Request(f.w, 10, t + 300), t + 300);
        Check(f.pause().at("opensAt") == t && f.pause().at("until") == t + 1200 && f.disk.at("history")[1].at("startedAt").get<std::string>() == ISOTime(t + 300), "zero wait stacks as before");
        Check(Blocked(f.w, t + 1200), "zero wait pause ends");
    }
}
std::string Deep(size_t depth) { return std::string(depth, '[') + std::string(depth, ']'); }
Json Parse(const std::string& text) { return ParseBounded(text.data(), text.data() + text.size()); }
int Words(const Json& challenge) {
    std::istringstream input(challenge.at("passage").get<std::string>()); std::string word; int count = 0;
    while (input >> word) ++count;
    return count;
}
void DepthTests() {
    // A deeply nested extra key is refused by the parser, before anything copies or dumps it.
    const auto save = "{\"version\":1,\"command\":{\"type\":\"saveGroup\",\"revision\":\"2\",\"group\":" + Group().dump() + ",\"extra\":" + Deep(200000) + "}}";
    Reject([&]{ Parse(save); }, "deeply nested saveGroup rejected");
    const auto access = "{\"version\":1,\"command\":{\"type\":\"requestTemporaryAccess\",\"groupID\":\"test\",\"minutes\":10,\"reason\":\"conscious\",\"reflection\":\"Read one intentional article\",\"extra\":" + Deep(200000) + "}}";
    Reject([&]{ Parse(access); }, "deeply nested requestTemporaryAccess rejected");
    Check(Parse(Deep(MaxJsonDepth + 1)).is_array(), "nesting at the limit accepted");
    Reject([&]{ Parse(Deep(MaxJsonDepth + 2)); }, "nesting past the limit rejected");
    Check(Parse(save.substr(0, save.find(",\"extra\"")) + "}}").at("command").at("type") == "saveGroup", "ordinary request parses");
    // Extra fields that do parse are never stored: groups and passages are rebuilt field by field.
    int64_t t = 3000000; Fixture f(0, t);
    auto g = WaitGroup(0); g["extra"] = Parse(Deep(8)); g["schedule"]["extra"] = 1; g["schedule"]["slots"][0]["extra"] = 1;
    g["changePolicy"]["extra"] = true; g["temporaryPolicy"]["extra"] = "x";
    Run(f.w, {{"type", "saveGroup"}, {"group", g}}, t);
    Check(f.disk.dump().find("extra") == std::string::npos && f.disk.at("groups").size() == 1, "extra group fields dropped");
    auto c = Run(f.w, {{"type", "requestTemporaryAccess"}, {"groupID", "test"}, {"minutes", 10}, {"reason", "conscious"}, {"extra", Parse(Deep(8))}}, t).at("challenge");
    Submit(f.w, c, t);
    Check(f.disk.dump().find("extra") == std::string::npos && f.disk.at("history").size() == 1, "extra request fields not kept with the passage");
    auto badSlot = Group(); badSlot["schedule"]["slots"][0]["weekdays"] = Json::array({Json::array({1})});
    Reject([&]{ Run(f.w, {{"type", "saveGroup"}, {"group", badSlot}}, t); }, "nested weekday rejected");
}
void HistoryTests() {
    // Old, large history is trimmed by size on the next commit, so saving never gets stuck at the file limit.
    Json doc = Workspace::Empty();
    for (int i = 0; i < 3000; ++i) doc["history"].push_back({{"id", std::to_string(i)}, {"groupID", "test"}, {"groupName", "Test apps"},
        {"startedAt", ISOTime(0)}, {"endsAt", ISOTime(60)}, {"reason", "conscious"}, {"reflection", std::string(1000, 'x')}});
    Json disk; Workspace w(doc, [&](const Json& value){ disk = value; });
    Run(w, {{"type", "saveGroup"}, {"group", Group()}}, 4000000);
    const auto& history = disk.at("history");
    Check(history.dump().size() <= 1024 * 1024 + 1 && history.size() > 500 && history.size() < 3000, "history trimmed by serialized size");
    Check(history.back().at("id") == "2999" && w.Snapshot(4000000, 2, 600).at("bypasses").size() == history.size(), "newest history kept and snapshot bounded");
}
void DisableTests() {
    // Global disable: at least 80 words, at least the strictest enabled group, and recorded in history.
    int64_t t = 7000000; Fixture f(0, t);
    Check(Words(Run(f.w, {{"type", "setEnforcement"}, {"enabled", false}}, t).at("challenge")) == 80, "disable needs at least 80 words");
    auto strict = WaitGroup(0); strict["changePolicy"]["words"] = 150;
    Run(f.w, {{"type", "saveGroup"}, {"group", strict}}, t);
    auto off = Group(); off["id"] = "off"; off["enabled"] = false; off["changePolicy"]["words"] = 300;
    Run(f.w, {{"type", "saveGroup"}, {"group", off}}, t);
    auto c = Run(f.w, {{"type", "setEnforcement"}, {"enabled", false}}, t).at("challenge");
    Check(Words(c) == 150, "disable uses the strictest enabled group's passage");
    Check(f.disk.at("enabled") == true && f.disk.at("history").empty(), "requesting the disable changes nothing");
    Submit(f.w, c, t);
    const auto& entry = f.disk.at("history")[0];
    Check(f.disk.at("enabled") == false && f.disk.at("history").size() == 1 && entry.at("reason") == "unspecified"
        && entry.at("startedAt").get<std::string>() == ISOTime(t) && entry.at("endsAt").get<std::string>() == ISOTime(t + 60), "disable recorded in bypass history");
}
void ContractTests() {
    // Snapshot durations: only what the host would grant now.
    int64_t t = 5000000;
    {
        Fixture f(0, t);
        Check(Snap(f.w, t).at("temporaryPolicy").at("durations") == Json::array({10, 30, 60}), "durations within the maximum");
        Submit(f.w, Request(f.w, 10, t), t);
        Check(Snap(f.w, t).at("temporaryPolicy").at("durations") == Json::array({10, 30}), "durations within the remaining session budget");
        Check(Snap(f.w, t + 600).at("temporaryPolicy").at("durations") == Json::array({10, 30, 60}), "full budget after the grant ends");
    }
    {
        Fixture f(30, t); Submit(f.w, Request(f.w, 10, t), t);                // opens t+1800, until t+2400
        Check(Snap(f.w, t).at("temporaryPolicy").at("durations") == Json::array({10, 30}), "stacking allowed while the wait fits");
        Check(Snap(f.w, t + 700).at("temporaryPolicy").at("durations").empty(), "no durations when the wait would leave a gap");
    }
    {
        Json sink; Workspace w(Workspace::Empty(), [&](const Json& value){ sink = value; });
        auto g = Group(); g["temporaryPolicy"]["allowed"] = false; g["temporaryPolicy"]["maximumMinutes"] = 20;
        Run(w, {{"type", "saveGroup"}, {"group", g}}, t);
        Check(Snap(w, t).at("temporaryPolicy").at("durations").empty(), "no durations when temporary access is not allowed");
        g["temporaryPolicy"]["allowed"] = true; g["id"] = "small"; Run(w, {{"type", "saveGroup"}, {"group", g}}, t);
        Check(w.Snapshot(t, 2, 600).at("groups")[1].at("temporaryPolicy").at("durations") == Json::array({10}), "durations within a small maximum");
    }
    // Passage lock: idle, then unlocked for 24 hours.
    {
        Fixture f(0, t);
        Check(Snap(f.w, t).at("unlock").at("phase") == "idle" && !Snap(f.w, t).at("unlock").contains("at"), "passage lock starts idle");
        auto c = Run(f.w, {{"type", "requestGroupUnlock"}, {"groupID", "test"}}, t).at("challenge");
        Submit(f.w, c, t);
        Check(Snap(f.w, t).at("unlock").at("phase") == "unlocked" && Snap(f.w, t).at("unlock").at("at").get<std::string>() == ISOTime(t + 86400), "passage unlock window reported");
        Check(Snap(f.w, t + 86400).at("unlock").at("phase") == "idle" && Snap(f.w, t + 86400).at("canEdit") == false, "window closes after a day");
    }
}
void CheckpointTests() {
    int64_t t = 6000000; Json disk; Workspace w(Workspace::Empty(), [&](const Json& value){ disk = value; });
    auto g = Group(); g["changePolicy"] = {{"kind", "checkpoints"}, {"words", 20}, {"delayDays", 1}};
    Run(w, {{"type", "saveGroup"}, {"group", g}}, t);
    auto unlock = [&](int64_t now){ Submit(w, Run(w, {{"type", "requestGroupUnlock"}, {"groupID", "test"}}, now).at("challenge"), now); };
    Check(Snap(w, t).at("unlock").at("phase") == "idle", "checkpoint lock starts idle");
    unlock(t);
    Check(Snap(w, t).at("unlock").at("phase") == "waiting" && Snap(w, t).at("unlock").at("at").get<std::string>() == ISOTime(t + 86400), "checkpoint waits a day");
    Check(Snap(w, t + 86400).at("unlock").at("phase") == "confirmationDue"
        && Snap(w, t + 86400).at("unlock").at("at").get<std::string>() == ISOTime(t + 2 * 86400), "checkpoint due with its deadline");
    unlock(t + 86400);
    Check(Snap(w, t + 86400).at("unlock").at("phase") == "unlocked" && Snap(w, t + 86400).at("canEdit") == true, "last checkpoint opens the edit window");
    // After the edit window closes, a new request starts over instead of failing for a day.
    const int64_t late = t + 2 * 86400 + 100;
    Check(Snap(w, late).at("unlock").at("phase") == "idle" && Snap(w, late).at("canEdit") == false, "closed window reports idle");
    unlock(late);
    Check(disk.at("unlocks").at("test").at("started") == late && disk.at("unlocks").at("test").at("confirmations") == 0, "closed window restarts the unlock");
    Check(Snap(w, late).at("unlock").at("phase") == "waiting", "restarted unlock waits again");
    Check(Snap(w, late + 2 * 86400 + 1).at("unlock").at("phase") == "cancelled" && Snap(w, late + 2 * 86400 + 1).at("canEdit") == false, "missed checkpoint lapses");
    // Completing the final checkpoint near the end of its confirmation window still yields a full 24h edit window.
    {
        Json disk2; Workspace w2(Workspace::Empty(), [&](const Json& value){ disk2 = value; });
        Run(w2, {{"type", "saveGroup"}, {"group", g}}, t);
        auto unlock2 = [&](int64_t now){ return Submit(w2, Run(w2, {{"type", "requestGroupUnlock"}, {"groupID", "test"}}, now).at("challenge"), now); };
        unlock2(t);
        const int64_t nearDeadline = t + 2 * 86400 - 10;
        const auto doneReply = unlock2(nearDeadline);
        Check(doneReply.at("message").get<std::string>() == "Editing is unlocked for 24 hours.", "final checkpoint reply states unlocked without stale reopen copy");
        Check(Snap(w2, nearDeadline).at("unlock").at("phase") == "unlocked" && Snap(w2, nearDeadline).at("canEdit") == true, "unlocked at late final checkpoint");
        Check(Snap(w2, t + 2 * 86400 + 100).at("unlock").at("phase") == "unlocked" && Snap(w2, t + 2 * 86400 + 100).at("canEdit") == true, "edit window extends past old fixed boundary");
        Check(Snap(w2, nearDeadline + 86400 - 1).at("canEdit") == true, "still unlocked at 24h - 1s from completion");
        Check(Snap(w2, nearDeadline + 86400).at("unlock").at("phase") == "idle" && Snap(w2, nearDeadline + 86400).at("canEdit") == false, "edit window closes 24h after completion");
    }
}
void HardeningTests() {
    int64_t t = 9000000;
    // 1. temporaryPolicy.maximumMinutes accepts 1..480 (aligned with SharedUI).
    {
        Json sink; Workspace w(Workspace::Empty(), [&](const Json& value){ sink = value; });
        for (int validMax : {1, 5, 10, 480}) {
            auto g = Group(); g["id"] = "m" + std::to_string(validMax); g["temporaryPolicy"]["maximumMinutes"] = validMax;
            Run(w, {{"type", "saveGroup"}, {"group", g}}, t);
        }
        for (int badMax : {0, -5, 481}) {
            auto g = Group(); g["id"] = "bad"; g["temporaryPolicy"]["maximumMinutes"] = badMax;
            Reject([&]{ Run(w, {{"type", "saveGroup"}, {"group", g}}, t); }, "out-of-range maximumMinutes rejected");
        }
    }
    // 2. Group name length validated by UTF-16 code units, not raw UTF-8 bytes.
    {
        Json sink; Workspace w(Workspace::Empty(), [&](const Json& value){ sink = value; });
        std::string accents120;
        for (int i = 0; i < 120; ++i) accents120 += "\xC3\xA9"; // U+00E9, 2 UTF-8 bytes = 1 UTF-16 unit
        auto g = Group(); g["name"] = accents120;
        Run(w, {{"type", "saveGroup"}, {"group", g}}, t);
        Check(sink.at("groups")[0].at("name").get<std::string>() == accents120, "120 multi-byte Unicode chars accepted");
        g["id"] = "too-long"; g["name"] = accents120 + "a";
        Reject([&]{ Run(w, {{"type", "saveGroup"}, {"group", g}}, t); }, "121 Unicode chars rejected");
        g["id"] = "bad-utf8"; g["name"] = std::string("bad\xFFname");
        Reject([&]{ Run(w, {{"type", "saveGroup"}, {"group", g}}, t); }, "invalid UTF-8 rejected");
    }
    // 3. startMinutes == endMinutes covers a full 24h on day d without wrapping into day d+1.
    {
        auto fullDay = Group();
        fullDay["schedule"]["slots"] = {{{"id", "eq"}, {"weekdays", {2}}, {"startMinutes", 540}, {"endMinutes", 540}}};
        Check(Workspace::Scheduled(fullDay, 2, 0) && Workspace::Scheduled(fullDay, 2, 540) && Workspace::Scheduled(fullDay, 2, 1439), "equal start/end covers all of day 2");
        Check(!Workspace::Scheduled(fullDay, 3, 0) && !Workspace::Scheduled(fullDay, 3, 539), "equal start/end does not wrap into day 3");
        fullDay["schedule"]["slots"] = {{{"id", "zero"}, {"weekdays", {7}}, {"startMinutes", 0}, {"endMinutes", 0}}};
        Check(Workspace::Scheduled(fullDay, 7, 0) && Workspace::Scheduled(fullDay, 7, 1439) && !Workspace::Scheduled(fullDay, 1, 0), "0..0 covers all of Saturday only");
    }
    // 4. Pre-validate remaining pause budget before issuing a passage.
    {
        Fixture f(0, t); // maximumMinutes = 60
        Submit(f.w, Request(f.w, 30, t), t);
        Check(RejectsWith([&]{ Request(f.w, 60, t); }, "exceed its saved maximum"), "over-budget duration rejected before issuing passage");
        // Within remaining budget (30 + 30 <= 60) still succeeds.
        Submit(f.w, Request(f.w, 30, t), t);
        Check(f.pause().at("total") == 60, "remaining budget grant succeeds");
    }
    // 5. ApplyChallenge accepts challenge.words >= requiredWords when a live pause expires while typing.
    {
        auto g = WaitGroup(0); g["temporaryPolicy"]["resetDays"] = nullptr;
        Fixture f(g, t);
        Submit(f.w, Request(f.w, 10, t), t); // live pause until t + 600; next passage escalates to 40 words
        auto escalated = Request(f.w, 10, t + 100);
        Check(Words(escalated) == 40, "escalated passage issued while pause is live");
        // Live pause expires while user is typing (t + 700 > t + 600), so required words drop back to 20.
        Submit(f.w, escalated, t + 700);
        Check(f.pause().at("until") == t + 700 + 600 && f.pause().at("total") == 10, "longer passage accepted after live pause expired");
    }
    // 6. ChallengeEndedError distinction: wrong passage is retryable; expired/consumed/revision-invalidated ends challenge.
    {
        Fixture f(0, t);
        auto c = Request(f.w, 10, t);
        Check(RejectsRetryable([&]{ Run(f.w, {{"type", "submitChallenge"}, {"challengeID", c.at("id")}, {"typed", "wrong words"}}, t); }), "wrong passage is retryable");
        // Same challenge still works after a typo.
        Submit(f.w, c, t);
        // Replaying consumed challenge sets challengeEnded.
        Check(RejectsChallengeEnded([&]{ Submit(f.w, c, t); }), "consumed challenge throws ChallengeEndedError");
        // Expired challenge sets challengeEnded.
        auto expiring = Request(f.w, 10, t);
        Check(RejectsChallengeEnded([&]{ Submit(f.w, expiring, t + 30 * 60 + 1); }), "expired challenge throws ChallengeEndedError");
        // Revision change invalidates challenge with ChallengeEndedError.
        auto revChallenge = Request(f.w, 10, t);
        auto stricter = WaitGroup(10);
        Run(f.w, {{"type", "saveGroup"}, {"group", stricter}}, t);
        Check(RejectsChallengeEnded([&]{ Submit(f.w, revChallenge, t); }), "revision-invalidated challenge throws ChallengeEndedError");
    }
    // 7. No stale "Reopen the group before saving" copy in unlock replies.
    {
        Fixture f(0, t);
        auto unlockChallenge = Run(f.w, {{"type", "requestGroupUnlock"}, {"groupID", "test"}}, t).at("challenge");
        auto unlockReply = Submit(f.w, unlockChallenge, t);
        Check(!Mentions(unlockReply.at("message"), "Reopen"), "unlock reply omits stale Reopen copy");
        auto alreadyReply = Run(f.w, {{"type", "requestGroupUnlock"}, {"groupID", "test"}}, t);
        Check(!Mentions(alreadyReply.at("message"), "Reopen"), "already-unlocked reply omits stale Reopen copy");
    }
}
void LongDurationTests() {
    // Single requests of 2, 4 and 8 hours, always within the group's own maximum and remaining budget.
    int64_t t = 8000000;
    auto withMaximum = [](int maximum) { auto g = WaitGroup(0); g["temporaryPolicy"]["maximumMinutes"] = maximum; return g; };
    {
        Fixture f(withMaximum(480), t);
        Check(Snap(f.w, t).at("temporaryPolicy").at("durations") == Json::array({10, 30, 60, 120, 240, 480}), "long durations within a 480-minute maximum");
        for (const int minutes : {120, 240, 480}) Check(Words(Request(f.w, minutes, t)) == 40, "long request issues twice the one-hour passage");
        Check(Words(Request(f.w, 60, t)) == 20 && Words(Request(f.w, 10, t)) == 20, "an hour or less is unchanged");
        Check(Snap(f.w, t).at("temporaryPassageWords") == 20, "snapshot keeps the one-hour passage");
        Check(RejectsWith([&]{ Request(f.w, 90, t); }, "Choose an allowed duration"), "unlisted duration refused");
        Submit(f.w, Request(f.w, 480, t), t);
        Check(f.pause().at("until") == t + 480 * 60 && f.pause().at("total") == 480 && f.pause().at("grants") == 1, "eight hours granted as one grant");
        Check(f.disk.at("backoff").at("test").at("grants") == 1, "a long request counts once for backoff");
        Check(Snap(f.w, t).at("temporaryPolicy").at("durations").empty(), "no durations once the whole maximum is used");
    }
    {
        // Passage growth applies to the one-hour count before the long-request multiple.
        Fixture f(withMaximum(480), t);
        Submit(f.w, Request(f.w, 120, t), t);
        Check(Snap(f.w, t).at("temporaryPolicy").at("durations") == Json::array({10, 30, 60, 120, 240}), "long durations within the remaining session budget");
        Check(Snap(f.w, t).at("temporaryPassageWords") == 40, "one-hour passage doubled in a live session");
        auto c = Request(f.w, 240, t);
        Check(Words(c) == 80, "four hours issue twice the grown one-hour passage");
        Submit(f.w, c, t);
        Check(f.pause().at("until") == t + 360 * 60 && f.pause().at("total") == 360 && f.pause().at("grants") == 2, "four hours stack on two");
        Check(RejectsWith([&]{ Submit(f.w, Request(f.w, 240, t), t); }, "exceed its saved maximum"), "four hours refused beyond the remaining budget");
    }
    {
        // Above the group's maximum, long durations are refused exactly like short ones.
        Fixture f(withMaximum(120), t);
        Check(Snap(f.w, t).at("temporaryPolicy").at("durations") == Json::array({10, 30, 60, 120}), "durations stop at a 120-minute maximum");
        Check(Words(Request(f.w, 120, t)) == 40, "two hours accepted within a 120-minute maximum");
        Check(RejectsWith([&]{ Request(f.w, 240, t); }, "Choose an allowed duration"), "four hours refused above a 120-minute maximum");
        Check(RejectsWith([&]{ Request(f.w, 480, t); }, "Choose an allowed duration"), "eight hours refused above a 120-minute maximum");
        Check(Snap(Fixture(0, t).w, t).at("temporaryPolicy").at("durations") == Json::array({10, 30, 60}), "a 60-minute maximum lists no long durations");
    }
    {
        // The long-request multiple never exceeds the longest passage.
        auto g = Group(); g["temporaryPolicy"]["words"] = 300; g["temporaryPolicy"]["maximumMinutes"] = 480;
        Json saved = Workspace::Empty(); saved["enabled"] = true; saved["groups"].push_back(g);
        saved["backoff"]["test"] = {{"started", t}, {"grants", 99}};                       // one hour: 300 x 100 = 30000 words
        Workspace w(saved, [](auto&){});
        Check(Snap(w, t).at("temporaryPassageWords") == 30000, "one-hour passage below the cap");
        auto c = Request(w, 120, t);
        Check(Words(c) == 38400, "two hours capped at the longest passage");
        Check(Words(Request(w, 480, t)) == 38400, "eight hours capped at the longest passage");
        Submit(w, c, t);
        Check(w.document().at("pauses").at("test").at("until") == t + 120 * 60, "capped passage still grants");
    }
}
const std::string kExplanation = "Checking the class schedule online";
Json UseHallPass(Workspace& w, const Json& groupIDs, const Json& minutes, const std::string& reason, int64_t now) {
    return Run(w, {{"type", "useHallPass"}, {"groupIDs", groupIDs}, {"minutes", minutes}, {"reason", reason}}, now);
}
Json SetPerWeek(Workspace& w, const Json& value, int64_t now) { return Run(w, {{"type", "setHallPassesPerWeek"}, {"value", value}}, now); }
Json HallPassOf(const Workspace& w, int64_t now) { return w.Snapshot(now, 2, 600).at("hallPass"); }
Json OtherGroup(const std::string& id, const std::string& path) { auto g = Group(); g["id"] = id; g["name"] = id + " apps"; g["applications"] = Json::array({path}); return g; }
void HallPassTests() {
    const int64_t t = 9000000, week = 7 * 86400; const Json test = Json::array({"test"});
    // Defaults: two a week, every group allowed and eligible, nothing stored until a pass is used.
    {
        Fixture f(0, t); const auto s = f.w.Snapshot(t, 2, 600);
        bool advertised = false; for (const auto& c : s.at("capabilities")) advertised = advertised || c == "hallPass";
        const auto& h = s.at("hallPass"); const auto& g = s.at("groups")[0];
        Check(advertised, "hallPass capability advertised");
        Check(h.at("perWeek") == 2 && h.at("left") == 2 && h.at("durations") == Json::array({30, 60, 120, 240, 480}) && h.at("minimumReason") == 20, "two hall passes a week by default");
        Check(!h.contains("nextBackAt") && !h.contains("pendingPerWeek") && !h.contains("unavailableReason") && !h.contains("active"), "nothing pending or running by default");
        Check(g.at("hallPassAllowed") == true && g.at("hallPassEligible").at("ok") == true && !g.at("hallPassEligible").contains("reason")
            && !g.contains("hallPassUntil"), "groups allow hall passes by default");
        Check(!f.disk.contains("hallPassUses") && !f.disk.contains("hallPassActive") && !f.disk.contains("hallPassesPerWeek"), "nothing stored before a hall pass is used");
    }
    // Using a pass: no passage, no wait; counted, recorded, and the group stops blocking until the end.
    {
        Fixture f(0, t); Check(Blocked(f.w, t), "blocking before the hall pass");
        const auto reply = UseHallPass(f.w, test, 60, kExplanation, t);
        Check(reply.at("message").get<std::string>() == "Hall pass started on this device until " + ISOTime(t + 3600) + ". Blocking resumes then.", "hall pass reply names its end");
        const auto& h = reply.at("snapshot").at("hallPass"); const auto& active = h.at("active");
        Check(h.at("left") == 1 && h.at("nextBackAt").get<std::string>() == ISOTime(t + week), "using a pass leaves one");
        Check(active.at("groupIDs") == test && active.at("startedAt").get<std::string>() == ISOTime(t) && active.at("endsAt").get<std::string>() == ISOTime(t + 3600)
            && active.at("reason").get<std::string>() == kExplanation, "running pass reported");
        Check(h.at("unavailableReason").get<std::string>() == "A hall pass is running. End it to use another.", "running pass blocks another");
        const auto g = Snap(f.w, t);
        Check(g.at("status") == "suspended" && g.at("hallPassUntil").get<std::string>() == ISOTime(t + 3600) && g.at("now").at("state") == "paused"
            && g.at("now").at("headline").get<std::string>() == "Hall pass until " + ISOTime(t + 3600), "group paused by the hall pass");
        Check(!Blocked(f.w, t) && !Blocked(f.w, t + 3599) && Blocked(f.w, t + 3600), "hall pass lifts blocking until its end");
        Check(Snap(f.w, t + 3600).at("status") == "blocking" && !Snap(f.w, t + 3600).contains("hallPassUntil") && !HallPassOf(f.w, t + 3600).contains("active"), "blocking again after the pass");
        const auto& history = f.disk.at("history");
        Check(history.size() == 1 && history[0].at("reason") == "hallPass" && history[0].at("explanation").get<std::string>() == kExplanation
            && history[0].at("groupID") == "test" && history[0].at("groupName") == "Test apps"
            && history[0].at("startedAt").get<std::string>() == ISOTime(t) && history[0].at("endsAt").get<std::string>() == ISOTime(t + 3600), "hall pass recorded in bypass history");
        Check(f.disk.at("hallPassUses") == Json::array({t}) && f.disk.at("hallPassActive").at("endsAt") == t + 3600
            && f.disk.at("pauses").empty() && f.disk.at("backoff").empty(), "hall pass stored without touching temporary access");
        Check(Snap(f.w, t).at("temporaryPolicy").at("durations") == Json::array({10, 30, 60}), "temporary-access budget untouched");
    }
    // The explanation: at least 20 code points after trimming, each multi-byte character counted once.
    {
        Fixture f(0, t); const std::string nineteen(19, 'a'), twenty(20, 'a');
        Check(RejectsWith([&]{ UseHallPass(f.w, test, 30, nineteen, t); }, "at least 20 characters"), "19 characters refused");
        Check(RejectsWith([&]{ UseHallPass(f.w, test, 30, "  \t" + nineteen + " \n", t); }, "at least 20 characters"), "padding around 19 characters refused");
        std::string accented; for (int i = 0; i < 19; ++i) accented += "\xC3\xA9";                // 19 code points, 38 bytes
        Check(RejectsWith([&]{ UseHallPass(f.w, test, 30, accented, t); }, "at least 20 characters"), "multi-byte characters count once each");
        Check(RejectsWith([&]{ UseHallPass(f.w, test, 30, std::string(1001, 'a'), t); }, "1000 characters"), "overlong explanation refused");
        Check(!f.disk.contains("hallPassUses"), "refused explanations use no pass");
        const auto emoji = accented + "\xF0\x9F\x99\x82";                                           // plus one four-byte character: 20 code points
        UseHallPass(f.w, test, 30, emoji, t);
        Check(f.disk.at("hallPassActive").at("reason").get<std::string>() == emoji, "20 multi-byte characters accepted");
        Run(f.w, {{"type", "endHallPass"}}, t + 60);
        UseHallPass(f.w, test, 30, " \n" + twenty + "\xC2\xA0 ", t + 120);
        Check(f.disk.at("hallPassActive").at("reason").get<std::string>() == twenty && f.disk.at("history").back().at("explanation").get<std::string>() == twenty,
            "20 characters accepted and stored trimmed");
    }
    // Durations: one of 30, 60, 120, 240 or 480 minutes; one pass at a time.
    {
        Fixture f(0, t);
        for (const Json& bad : {Json(45), Json(600), Json(10), Json(0), Json(-30), Json(30.5), Json("30")})
            Check(RejectsWith([&]{ UseHallPass(f.w, test, bad, kExplanation, t); }, "Choose 30 minutes"), "unlisted hall pass duration refused");
        UseHallPass(f.w, test, 480, kExplanation, t);
        Check(f.disk.at("hallPassActive").at("endsAt") == t + 480 * 60 && !Blocked(f.w, t + 480 * 60 - 1) && Blocked(f.w, t + 480 * 60), "eight-hour hall pass accepted");
        Check(RejectsWith([&]{ UseHallPass(f.w, test, 30, kExplanation, t + 60); }, "A hall pass is running"), "one hall pass at a time");
        Check(f.disk.at("hallPassUses").size() == 1 && f.disk.at("history").size() == 1, "refused second pass changes nothing");
    }
    // Groups: a non-empty list of distinct existing groups; groups outside the pass keep blocking.
    {
        Fixture f(0, t); Run(f.w, {{"type", "saveGroup"}, {"group", OtherGroup("other", "C:\\Apps\\other.exe")}}, t);
        Check(f.w.ActiveApplications(t, 2, 600).size() == 2, "two groups blocking");
        Check(RejectsWith([&]{ UseHallPass(f.w, Json::array(), 30, kExplanation, t); }, "Choose at least one"), "empty group list refused");
        Check(RejectsWith([&]{ UseHallPass(f.w, Json("test"), 30, kExplanation, t); }, "Choose at least one"), "group list must be a list");
        Check(RejectsWith([&]{ UseHallPass(f.w, Json::array({"test", "test"}), 30, kExplanation, t); }, "chosen once"), "duplicate group refused");
        Check(RejectsWith([&]{ UseHallPass(f.w, Json::array({"test", "missing"}), 30, kExplanation, t); }, "no longer exists"), "unknown group refused");
        Check(RejectsWith([&]{ Run(f.w, {{"type", "useHallPass"}, {"revision", "1"}, {"groupIDs", test}, {"minutes", 30}, {"reason", kExplanation}}, t); }, "Settings changed"), "stale revision refused");
        Check(!f.disk.contains("hallPassUses"), "refused requests use no pass");
        UseHallPass(f.w, test, 30, kExplanation, t);
        Check(f.w.ActiveApplications(t, 2, 600) == std::vector<std::string>{"c:\\apps\\other.exe"}, "groups outside the pass keep blocking");
        const auto s = f.w.Snapshot(t, 2, 600);
        Check(s.at("groups")[1].at("status") == "blocking" && !s.at("groups")[1].contains("hallPassUntil"), "group outside the pass reported blocking");
    }
    // Ending early restores blocking, keeps the use counted and ends the bypass entries.
    {
        Fixture f(0, t); UseHallPass(f.w, test, 120, kExplanation, t);
        const auto reply = Run(f.w, {{"type", "endHallPass"}}, t + 600);
        Check(reply.at("message").get<std::string>() == "Hall pass ended. Blocking applies again; the pass is not given back.", "end reply");
        Check(Blocked(f.w, t + 600) && Snap(f.w, t + 600).at("status") == "blocking" && !Snap(f.w, t + 600).contains("hallPassUntil"), "ending the hall pass restores blocking");
        Check(!f.disk.contains("hallPassActive") && f.disk.at("hallPassUses") == Json::array({t}) && reply.at("snapshot").at("hallPass").at("left") == 1
            && !reply.at("snapshot").at("hallPass").contains("active"), "ending early does not give the pass back");
        Check(f.disk.at("history")[0].at("endsAt").get<std::string>() == ISOTime(t + 600), "bypass entry ends when the pass is ended");
        const auto revision = f.disk.at("revision");
        Check(Run(f.w, {{"type", "endHallPass"}}, t + 700).at("message") == "No hall pass is running." && f.disk.at("revision") == revision, "ending with none running changes nothing");
    }
    // A used pass comes back exactly 7 days after its use, not a second before.
    {
        Fixture f(0, t);
        UseHallPass(f.w, test, 30, kExplanation, t); Run(f.w, {{"type", "endHallPass"}}, t + 60);
        UseHallPass(f.w, test, 30, kExplanation, t + 3600);
        auto h = HallPassOf(f.w, t + 7200);
        Check(h.at("left") == 0 && h.at("nextBackAt").get<std::string>() == ISOTime(t + week)
            && h.at("unavailableReason").get<std::string>() == "No hall passes left. The next one comes back " + ISOTime(t + week) + ".", "none left until the first comes back");
        Check(RejectsWith([&]{ UseHallPass(f.w, test, 30, kExplanation, t + week - 1); }, "No hall passes left"), "a pass is not back one second early");
        Check(HallPassOf(f.w, t + week - 1).at("left") == 0, "none left one second before seven days");
        h = HallPassOf(f.w, t + week);
        Check(h.at("left") == 1 && h.at("nextBackAt").get<std::string>() == ISOTime(t + 3600 + week), "first pass back exactly seven days after its use");
        h = HallPassOf(f.w, t + 3600 + week);
        Check(h.at("left") == 2 && !h.contains("nextBackAt"), "both back after seven days");
        UseHallPass(f.w, test, 30, kExplanation, t + week);
        Check(f.disk.at("hallPassUses") == Json::array({t + 3600, t + week}), "lapsed uses dropped when saving");
    }
    // Per week: lowering applies at once; a raise waits 7 days; cancel drops it; 0 to 7 only.
    {
        Fixture f(0, t);
        for (const Json& bad : {Json(8), Json(-1), Json(2.5), Json("3")})
            Check(RejectsWith([&]{ SetPerWeek(f.w, bad, t); }, "0 to 7"), "invalid per-week value refused");
        SetPerWeek(f.w, 1, t);
        Check(f.disk.at("hallPassesPerWeek") == 1 && !f.disk.contains("hallPassesPerWeekPending") && HallPassOf(f.w, t).at("perWeek") == 1
            && HallPassOf(f.w, t).at("left") == 1, "lowering applies at once");
        SetPerWeek(f.w, 4, t + 100);
        auto h = HallPassOf(f.w, t + 100);
        Check(h.at("perWeek") == 1 && h.at("pendingPerWeek").at("value") == 4
            && h.at("pendingPerWeek").at("effectiveAt").get<std::string>() == ISOTime(t + 100 + week), "raise waits seven days");
        SetPerWeek(f.w, 4, t + 200);
        Check(f.disk.at("hallPassesPerWeekPending").at("effectiveAt") == t + 100 + week, "repeating a waiting raise keeps its date");
        SetPerWeek(f.w, 5, t + 300);
        Check(f.disk.at("hallPassesPerWeekPending").at("value") == 5 && f.disk.at("hallPassesPerWeekPending").at("effectiveAt") == t + 300 + week,
            "a new raise replaces the old and starts over");
        Check(HallPassOf(f.w, t + 300 + week - 1).at("perWeek") == 1, "raise not in force a second early");
        h = HallPassOf(f.w, t + 300 + week);
        Check(h.at("perWeek") == 5 && h.at("left") == 5 && !h.contains("pendingPerWeek"), "raise in force after seven days");
        UseHallPass(f.w, test, 30, kExplanation, t + 300 + week);
        Check(f.disk.at("hallPassesPerWeek") == 5 && !f.disk.contains("hallPassesPerWeekPending"), "raise saved into the setting on the next commit");
        const int64_t later = t + 300 + week + 3600;
        SetPerWeek(f.w, 7, later);
        Check(f.disk.contains("hallPassesPerWeekPending"), "second raise waiting");
        Run(f.w, {{"type", "cancelHallPassChange"}}, later + 60);
        h = HallPassOf(f.w, later + week);
        Check(!f.disk.contains("hallPassesPerWeekPending") && h.at("perWeek") == 5 && !h.contains("pendingPerWeek"), "cancel drops the waiting raise");
        Check(Run(f.w, {{"type", "cancelHallPassChange"}}, later + 120).at("message") == "No hall pass change is waiting.", "cancel with nothing waiting is not an error");
        SetPerWeek(f.w, 7, later + 180); SetPerWeek(f.w, 3, later + 240);
        Check(f.disk.at("hallPassesPerWeek") == 3 && !f.disk.contains("hallPassesPerWeekPending"), "lowering replaces a waiting raise");
        SetPerWeek(f.w, 0, later + 300);
        h = HallPassOf(f.w, later + 300);
        Check(h.at("perWeek") == 0 && h.at("left") == 0 && !h.contains("nextBackAt") && h.at("unavailableReason") == "Hall passes are set to 0 per week.", "zero per week");
        Check(RejectsWith([&]{ UseHallPass(f.w, test, 30, kExplanation, later + 300); }, "set to 0 per week"), "no pass at zero per week");
    }
    // After lowering below the uses still counting, nextBackAt is the use whose lapse frees one.
    {
        Fixture f(0, t);
        UseHallPass(f.w, test, 30, kExplanation, t); Run(f.w, {{"type", "endHallPass"}}, t + 10);
        UseHallPass(f.w, test, 30, kExplanation, t + 100); Run(f.w, {{"type", "endHallPass"}}, t + 110);
        SetPerWeek(f.w, 1, t + 200);
        Check(HallPassOf(f.w, t + 200).at("left") == 0 && HallPassOf(f.w, t + 200).at("nextBackAt").get<std::string>() == ISOTime(t + 100 + week),
            "after lowering, a pass comes back when the newer use lapses");
        Check(HallPassOf(f.w, t + week).at("left") == 0 && HallPassOf(f.w, t + 100 + week).at("left") == 1, "lowered allowance returns on time");
    }
    // Eligibility: off groups and groups with the setting off are refused; an ineligible group in the pass keeps blocking.
    // (Windows has no lockdowns or Retreats, so those reasons cannot arise here.)
    {
        Fixture f(0, t);
        auto noPass = OtherGroup("noPass", "C:\\Apps\\other.exe"); noPass["hallPassAllowed"] = false;
        auto off = OtherGroup("off", "C:\\Apps\\third.exe"); off["enabled"] = false;
        Run(f.w, {{"type", "saveGroup"}, {"group", noPass}}, t); Run(f.w, {{"type", "saveGroup"}, {"group", off}}, t);
        Check(f.disk.at("groups")[1].at("hallPassAllowed") == false && !f.disk.at("groups")[0].contains("hallPassAllowed"), "setting stored only when sent");
        const auto s = f.w.Snapshot(t, 2, 600);
        Check(s.at("groups")[1].at("hallPassAllowed") == false && s.at("groups")[1].at("hallPassEligible").at("ok") == false
            && s.at("groups")[1].at("hallPassEligible").at("reason") == "Hall passes are turned off for this group.", "setting off reported");
        Check(s.at("groups")[2].at("hallPassEligible").at("ok") == false && s.at("groups")[2].at("hallPassEligible").at("reason") == "This group is off.", "disabled group reported");
        Check(RejectsWith([&]{ UseHallPass(f.w, Json::array({"test", "noPass"}), 30, kExplanation, t); }, "noPass apps: Hall passes are turned off for this group."), "group with hall passes off refused");
        Check(RejectsWith([&]{ UseHallPass(f.w, Json::array({"off"}), 30, kExplanation, t); }, "This group is off."), "disabled group refused");
        Check(!f.disk.contains("hallPassUses"), "refused groups use no pass");
        for (const Json& bad : {Json("no"), Json(1), Json(nullptr)}) {
            auto g = OtherGroup("bad", "C:\\Apps\\bad.exe"); g["hallPassAllowed"] = bad;
            Reject([&]{ Run(f.w, {{"type", "saveGroup"}, {"group", g}}, t); }, "invalid hall pass setting rejected");
        }
        UseHallPass(f.w, test, 60, kExplanation, t);
        Check(f.w.ActiveApplications(t, 2, 600) == std::vector<std::string>{"c:\\apps\\other.exe"}, "pass lifts only its group");
        auto stricter = WaitGroup(0); stricter["hallPassAllowed"] = false;
        Run(f.w, {{"type", "saveGroup"}, {"group", stricter}}, t + 60);
        Check(f.w.ActiveApplications(t + 60, 2, 600).size() == 2 && Snap(f.w, t + 60).at("status") == "blocking" && !Snap(f.w, t + 60).contains("hallPassUntil"),
            "an ineligible group in the pass keeps blocking");
        Check(RejectsWith([&]{ Run(f.w, {{"type", "saveGroup"}, {"group", WaitGroup(0)}}, t + 120); }, "Unlock this group"), "turning hall passes back on needs the unlock");
    }
    // The setting is part of the group's lock.
    {
        auto noPass = Group(); noPass["hallPassAllowed"] = false; auto onPass = Group(); onPass["hallPassAllowed"] = true;
        Check(!Workspace::SameOrStricter(noPass, Group()) && !Workspace::SameOrStricter(noPass, onPass), "turning hall passes on loosens");
        Check(Workspace::SameOrStricter(Group(), noPass) && Workspace::SameOrStricter(onPass, noPass) && Workspace::SameOrStricter(noPass, noPass)
            && Workspace::SameOrStricter(Group(), onPass), "turning hall passes off is stricter");
    }
    // Saved state: a pass never lasts past eight hours after it started; an ended one is cleared on the next commit.
    {
        Json saved = Workspace::Empty(); saved["enabled"] = true; saved["groups"].push_back(Group());
        saved["hallPassUses"] = Json::array({t});
        saved["hallPassActive"] = {{"groupIDs", test}, {"startedAt", t}, {"endsAt", t + 24 * 3600}, {"reason", kExplanation}};
        Json disk; Workspace w(saved, [&](const Json& value){ disk = value; });
        Check(!Blocked(w, t + 480 * 60 - 1) && Blocked(w, t + 480 * 60), "a saved pass never lasts past eight hours");
        Check(HallPassOf(w, t + 60).at("active").at("endsAt").get<std::string>() == ISOTime(t + 480 * 60)
            && Snap(w, t + 60).at("hallPassUntil").get<std::string>() == ISOTime(t + 480 * 60), "capped end reported");
        Check(!HallPassOf(w, t + 480 * 60).contains("active") && Snap(w, t + 480 * 60).at("status") == "blocking", "an expired pass is ignored");
        SetPerWeek(w, 2, t + 480 * 60);
        Check(!disk.contains("hallPassActive") && disk.at("hallPassUses") == Json::array({t}), "an expired pass is cleared on the next commit");
        // Device-local state survives a restart; damaged saved state is refused like any other.
        Workspace restored(disk, [](auto&){});
        Check(HallPassOf(restored, t + 480 * 60).at("left") == 1, "uses survive a restart");
        auto damaged = [&](const char* key, const Json& value) {
            Json doc = disk; doc[key] = value;
            Reject([&]{ Workspace broken(doc, [](auto&){}); }, "damaged hall pass state refused");
        };
        damaged("hallPassesPerWeek", 8); damaged("hallPassesPerWeekPending", Json{{"value", 3}}); damaged("hallPassUses", Json::array({"soon"}));
        damaged("hallPassActive", Json{{"groupIDs", Json::array()}, {"startedAt", t}, {"endsAt", t + 60}, {"reason", "x"}});
    }
}
Json UsePeek(Workspace& w, const std::string& groupID, int64_t now) { return Run(w, {{"type", "usePeek"}, {"groupID", groupID}}, now); }
// The older command form, accepted only with exactly one group.
Json UsePeekIDs(Workspace& w, const Json& groupIDs, int64_t now) { return Run(w, {{"type", "usePeek"}, {"groupIDs", groupIDs}}, now); }
Json SetPeek(Workspace& w, const Json& minutes, const Json& hours, int64_t now) {
    return Run(w, {{"type", "setPeekSettings"}, {"minutes", minutes}, {"intervalHours", hours}}, now);
}
Json PeekOf(const Workspace& w, int64_t now) { return w.Snapshot(now, 2, 600).at("peek"); }
Json SnapAt(const Workspace& w, int64_t now, size_t index) { return w.Snapshot(now, 2, 600).at("groups")[index]; }
std::string PeekReason(const Workspace& w, int64_t now, size_t index) { return SnapAt(w, now, index).at("peekEligible").value("reason", std::string()); }
std::vector<std::string> Apps(const Workspace& w, int64_t now) { return w.ActiveApplications(now, 2, 600); }
const std::string kProbe = "c:\\apps\\probe.exe", kOther = "c:\\apps\\other.exe";
// Peek clocks start after the one-off peek amnesty (kPeekAmnestyCutoff, 2026-12-16T13:54:06Z),
// before which no peek use or bonus cost counts.
constexpr int64_t kAfterPeekAmnesty = 1800000000;
void PeekTests() {
    const int64_t t = kAfterPeekAmnesty + 10000000, hour = 3600, day = 86400, delay = 4 * 86400; const Json test = Json::array({"test"});
    // Defaults: 8 minutes every 8 hours, every blocking group's own peek available, nothing stored.
    {
        Fixture f(0, t); const auto s = f.w.Snapshot(t, 2, 600);
        bool advertised = false; for (const auto& c : s.at("capabilities")) advertised = advertised || c == "peek";
        const auto& p = s.at("peek"); const auto& g = s.at("groups")[0];
        Check(advertised && p.at("minutes") == 8 && p.at("intervalHours") == 8, "eight-minute peeks every eight hours by default");
        Check(p.at("availableCount") == 1 && !p.contains("nextAvailableAt") && !p.contains("unavailableReason") && !p.contains("pending")
            && !p.contains("activePeeks") && !p.contains("active") && !p.contains("availableAt"), "a peek is available by default");
        Check(g.at("peekEligible").at("ok") == true && !g.at("peekEligible").contains("reason") && !g.contains("peekUntil") && !g.contains("peekAvailableAt"),
            "a blocking group can be peeked");
        Check(!f.disk.contains("peekUses") && !f.disk.contains("peekActives") && !f.disk.contains("peekLastStartedAt") && !f.disk.contains("peekActive")
            && !f.disk.contains("peekMinutes"), "nothing stored before a peek");
    }
    // Using a peek: the group stops blocking for its minutes, recorded with reason "peek"; its next peek waits out the interval.
    {
        Fixture f(0, t);
        const auto reply = UsePeek(f.w, "test", t);
        Check(reply.at("message").get<std::string>() == "Peek: Test apps open on this device until " + ISOTime(t + 480) + ".", "peek reply names the group and its end");
        const auto& p = reply.at("snapshot").at("peek");
        Check(p.at("activePeeks") == Json::array({{{"groupID", "test"}, {"startedAt", ISOTime(t)}, {"endsAt", ISOTime(t + 480)}}})
            && p.at("availableCount") == 0 && p.at("nextAvailableAt").get<std::string>() == ISOTime(t + 8 * hour)
            && !p.contains("unavailableReason") && !p.contains("active") && !p.contains("availableAt"), "running peek reported");
        const auto g = Snap(f.w, t);
        Check(g.at("status") == "suspended" && g.at("peekUntil").get<std::string>() == ISOTime(t + 480) && g.at("now").at("state") == "paused"
            && g.at("now").at("headline").get<std::string>() == "Peek until " + ISOTime(t + 480), "group paused by the peek");
        Check(g.at("peekEligible").at("ok") == false && g.at("peekEligible").at("reason").get<std::string>() == "A peek is running until " + ISOTime(t + 480) + "."
            && g.at("peekAvailableAt").get<std::string>() == ISOTime(t + 8 * hour), "a peeked group reports its running peek and next peek");
        Check(!Blocked(f.w, t) && !Blocked(f.w, t + 479) && Blocked(f.w, t + 480), "peek lifts blocking for exactly its minutes");
        Check(Snap(f.w, t + 480).at("status") == "blocking" && !Snap(f.w, t + 480).contains("peekUntil"), "blocking again after the peek");
        const auto& history = f.disk.at("history");
        Check(history.size() == 1 && history[0].at("reason") == "peek" && !history[0].contains("explanation") && history[0].at("groupID") == "test"
            && history[0].at("startedAt").get<std::string>() == ISOTime(t) && history[0].at("endsAt").get<std::string>() == ISOTime(t + 480), "peek recorded in bypass history");
        Check(f.disk.at("peekUses") == Json{{"test", t}} && f.disk.at("peekActives").size() == 1 && f.disk.at("peekActives")[0].at("minutes") == 8
            && !f.disk.contains("peekLastStartedAt") && !f.disk.contains("peekActive") && !f.disk.contains("hallPassUses")
            && f.disk.at("pauses").empty() && f.disk.at("backoff").empty(), "peek stored per group and touches no hall pass or temporary access");
        Check(PeekReason(f.w, t + 480, 0) == "Next peek at " + ISOTime(t + 8 * hour) + "." && !PeekOf(f.w, t + 480).contains("activePeeks")
            && PeekOf(f.w, t + 480).at("availableCount") == 0, "interval reported after the peek");
        Check(RejectsWith([&]{ UsePeek(f.w, "test", t + 60); }, "Test apps: A peek is running until " + ISOTime(t + 480) + "."), "a running peek cannot be extended");
        Check(RejectsWith([&]{ UsePeek(f.w, "test", t + 8 * hour - 1); }, "Test apps: Next peek at " + ISOTime(t + 8 * hour)), "second peek refused one second early");
        const auto back = PeekOf(f.w, t + 8 * hour);
        Check(back.at("availableCount") == 1 && !back.contains("nextAvailableAt") && !Snap(f.w, t + 8 * hour).contains("peekAvailableAt"), "peek available exactly at the interval");
        UsePeek(f.w, "test", t + 8 * hour);
        Check(f.disk.at("peekUses") == Json{{"test", t + 8 * hour}} && f.disk.at("history").size() == 2, "second peek at exactly last start + interval");
    }
    // One peek per group: peeking one group never uses another's; peeks on two groups run at once, each with its own end.
    {
        Fixture f(0, t); Run(f.w, {{"type", "saveGroup"}, {"group", OtherGroup("other", "C:\\Apps\\other.exe")}}, t);
        Check(PeekOf(f.w, t).at("availableCount") == 2, "two blocking groups, two peeks");
        UsePeek(f.w, "test", t);
        Check(Apps(f.w, t) == std::vector<std::string>{kOther}, "a peek lifts only its own group");
        auto p = PeekOf(f.w, t);
        Check(p.at("availableCount") == 1 && p.at("nextAvailableAt").get<std::string>() == ISOTime(t + 8 * hour)
            && SnapAt(f.w, t, 1).at("peekEligible").at("ok") == true && !SnapAt(f.w, t, 1).contains("peekAvailableAt"), "the other group's peek is still available");
        const auto reply = UsePeek(f.w, "other", t + 120);
        Check(reply.at("message").get<std::string>() == "Peek: other apps open on this device until " + ISOTime(t + 600) + ".", "second group peeked from its own allowance");
        p = PeekOf(f.w, t + 130);
        Check(p.at("activePeeks") == Json::array({{{"groupID", "test"}, {"startedAt", ISOTime(t)}, {"endsAt", ISOTime(t + 480)}},
            {{"groupID", "other"}, {"startedAt", ISOTime(t + 120)}, {"endsAt", ISOTime(t + 600)}}}), "both running peeks reported, each with its own end");
        Check(p.at("availableCount") == 0 && p.at("nextAvailableAt").get<std::string>() == ISOTime(t + 8 * hour), "next available is the earliest group");
        Check(SnapAt(f.w, t + 130, 0).at("peekUntil").get<std::string>() == ISOTime(t + 480) && SnapAt(f.w, t + 130, 1).at("peekUntil").get<std::string>() == ISOTime(t + 600),
            "each group reports its own peek end");
        Check(Apps(f.w, t + 130).empty() && Apps(f.w, t + 480) == std::vector<std::string>{kProbe} && Apps(f.w, t + 599) == std::vector<std::string>{kProbe}
            && Apps(f.w, t + 600).size() == 2, "each peek ends on its own");
        Check(f.disk.at("peekUses") == Json{{"other", t + 120}, {"test", t}} && f.disk.at("peekActives").size() == 2, "both uses stored");
        Check(f.disk.at("history").size() == 2 && f.disk.at("history")[0].at("groupID") == "test" && f.disk.at("history")[1].at("groupID") == "other",
            "one bypass entry per peek");
        // Rolling, per group: the first group's peek comes back first.
        Check(SnapAt(f.w, t + 8 * hour, 0).at("peekEligible").at("ok") == true
            && PeekReason(f.w, t + 8 * hour, 1) == "Next peek at " + ISOTime(t + 120 + 8 * hour) + "."
            && SnapAt(f.w, t + 8 * hour, 1).at("peekAvailableAt").get<std::string>() == ISOTime(t + 120 + 8 * hour), "each group's peek returns on its own schedule");
        p = PeekOf(f.w, t + 8 * hour);
        Check(p.at("availableCount") == 1 && p.at("nextAvailableAt").get<std::string>() == ISOTime(t + 120 + 8 * hour), "count and next available follow the groups");
        Check(RejectsWith([&]{ UsePeek(f.w, "other", t + 8 * hour); }, "other apps: Next peek at " + ISOTime(t + 120 + 8 * hour)), "the other group still waits");
        UsePeek(f.w, "test", t + 8 * hour);
        Check(f.disk.at("peekUses") == Json{{"other", t + 120}, {"test", t + 8 * hour}} && !f.disk.at("peekActives").empty(), "only the peeked group's use moves");
        // Uses older than the longest interval (24 hours) are dropped on commit.
        Run(f.w, {{"type", "setEnforcement"}, {"enabled", true}}, t + 120 + day);
        Check(f.disk.at("peekUses") == Json{{"test", t + 8 * hour}} && !f.disk.contains("peekActives"), "a use is dropped after 24 hours");
        Run(f.w, {{"type", "setEnforcement"}, {"enabled", true}}, t + 8 * hour + day);
        Check(!f.disk.contains("peekUses"), "all uses dropped once 24 hours old");
    }
    // The command names one group; the older list form is accepted only with exactly one group.
    {
        Fixture f(0, t); Run(f.w, {{"type", "saveGroup"}, {"group", OtherGroup("other", "C:\\Apps\\other.exe")}}, t);
        Check(RejectsWith([&]{ UsePeekIDs(f.w, Json::array({"test", "other"}), t); }, "A peek covers one group. Peek at each group on its own."), "two groups refused");
        Check(RejectsWith([&]{ UsePeekIDs(f.w, Json::array(), t); }, "Choose a blocking group"), "empty peek group list refused");
        Check(RejectsWith([&]{ UsePeekIDs(f.w, Json::array({"test", "test"}), t); }, "A peek covers one group"), "duplicate peek group refused");
        Check(RejectsWith([&]{ Run(f.w, {{"type", "usePeek"}}, t); }, "Choose a blocking group"), "a peek without a group refused");
        Check(RejectsWith([&]{ Run(f.w, {{"type", "usePeek"}, {"groupID", 5}}, t); }, "Expected text"), "a group ID must be text");
        Check(RejectsWith([&]{ UsePeek(f.w, "missing", t); }, "no longer exists"), "unknown peek group refused");
        Check(!f.disk.contains("peekUses") && !f.disk.contains("peekActives") && f.disk.at("history").empty(), "refused peeks are not counted");
        const auto reply = UsePeekIDs(f.w, test, t);
        Check(reply.at("message").get<std::string>() == "Peek: Test apps open on this device until " + ISOTime(t + 480) + "."
            && f.disk.at("peekUses") == Json{{"test", t}} && f.disk.at("peekActives").size() == 1, "the list form with one group is accepted");
    }
    // Eligibility: hall-pass reasons first, then the running hall pass, then blocking right now.
    {
        Fixture f(0, t);
        auto later = OtherGroup("later", "C:\\Apps\\other.exe"); later["schedule"]["slots"][0]["weekdays"] = Json::array({1});
        auto noPass = OtherGroup("noPass", "C:\\Apps\\third.exe"); noPass["hallPassAllowed"] = false;
        Run(f.w, {{"type", "saveGroup"}, {"group", later}}, t); Run(f.w, {{"type", "saveGroup"}, {"group", noPass}}, t);
        const auto s = f.w.Snapshot(t, 2, 600);
        Check(s.at("groups")[1].at("peekEligible").at("ok") == false && s.at("groups")[1].at("peekEligible").at("reason") == "Not blocking right now."
            && s.at("groups")[2].at("peekEligible").at("reason") == "Hall passes are turned off for this group.", "peek eligibility reasons reported");
        Check(s.at("peek").at("availableCount") == 1 && !s.at("peek").contains("nextAvailableAt") && !s.at("peek").contains("unavailableReason"),
            "only eligible groups are counted");
        Check(RejectsWith([&]{ UsePeek(f.w, "later", t); }, "later apps: Not blocking right now."), "group outside its window refused");
        Check(RejectsWith([&]{ UsePeek(f.w, "noPass", t); }, "Hall passes are turned off for this group."), "group with hall passes off refused");
        Check(!f.disk.contains("peekUses"), "refused peeks are not counted");
        UseHallPass(f.w, test, 60, kExplanation, t);
        Check(Snap(f.w, t).at("peekEligible").at("reason") == "Already paused by the hall pass." && PeekOf(f.w, t).at("availableCount") == 0, "hall-passed group reported");
        Check(RejectsWith([&]{ UsePeek(f.w, "test", t); }, "Already paused by the hall pass."), "hall-passed group refused");
    }
    // Enforcement off is the one device-wide reason.
    {
        Json saved = Workspace::Empty(); saved["groups"].push_back(Group());
        Workspace w(saved, [](auto&){});
        const auto p = PeekOf(w, t);
        Check(p.at("unavailableReason") == "Blocking is off on this device." && p.at("availableCount") == 0
            && SnapAt(w, t, 0).at("peekEligible").at("reason") == "Not blocking right now.", "enforcement off reported for the device");
        Check(RejectsWith([&]{ UsePeek(w, "test", t); }, "Blocking is off on this device."), "no peek while enforcement is off");
    }
    {
        Fixture f(0, t); Submit(f.w, Request(f.w, 10, t), t);
        Check(RejectsWith([&]{ UsePeek(f.w, "test", t); }, "Not blocking right now."), "temporarily open group refused");
    }
    {
        // As with hall passes, a group that stops being eligible during the peek blocks again at once.
        Fixture f(0, t); UsePeek(f.w, "test", t);
        auto stricter = WaitGroup(0); stricter["hallPassAllowed"] = false;
        Run(f.w, {{"type", "saveGroup"}, {"group", stricter}}, t + 60);
        Check(Blocked(f.w, t + 60) && !Snap(f.w, t + 60).contains("peekUntil"), "an ineligible group in the peek keeps blocking");
    }
    // Saved state: never more than 30 minutes, nor more than the peek's own length; an ended one is cleared on commit.
    {
        Json saved = Workspace::Empty(); saved["enabled"] = true; saved["groups"].push_back(Group());
        saved["peekUses"] = {{"test", t}}; saved["peekActives"] = Json::array({{{"groupID", "test"}, {"startedAt", t}, {"endsAt", t + 24 * hour}}});
        Json disk; Workspace w(saved, [&](const Json& value){ disk = value; });
        Check(!Blocked(w, t + 1799) && Blocked(w, t + 1800) && PeekOf(w, t + 60).at("activePeeks")[0].at("endsAt").get<std::string>() == ISOTime(t + 1800)
            && Snap(w, t + 60).at("peekUntil").get<std::string>() == ISOTime(t + 1800), "a stored peek never lasts past 30 minutes");
        saved["peekActives"][0]["minutes"] = 8;
        Workspace eight(saved, [](auto&){});
        Check(!Blocked(eight, t + 479) && Blocked(eight, t + 480), "a stored peek never outlasts its own length");
        Run(w, {{"type", "setEnforcement"}, {"enabled", true}}, t + 1800);
        Check(!disk.contains("peekActives") && disk.at("peekUses") == Json{{"test", t}}, "an ended peek is cleared on the next commit");
        Workspace restored(disk, [](auto&){});
        Check(PeekReason(restored, t + 1800, 0) == "Next peek at " + ISOTime(t + 8 * hour) + ".", "uses survive a restart");
        auto damaged = [&](const char* key, const Json& value) {
            Json doc = disk; doc[key] = value;
            Reject([&]{ Workspace broken(doc, [](auto&){}); }, "damaged peek state refused");
        };
        const auto active = [&](const Json& groupID, const Json& minutes) {
            Json a{{"groupID", groupID}, {"startedAt", t}, {"endsAt", t + 60}}; if (!minutes.is_null()) a["minutes"] = minutes; return a;
        };
        damaged("peekMinutes", 31); damaged("peekIntervalHours", 0); damaged("peekPending", Json{{"minutes", 8}});
        damaged("peekUses", Json::array({t})); damaged("peekUses", Json{{"test", "soon"}}); damaged("peekUses", Json{{"", t}});
        damaged("peekActives", active("test", 8)); damaged("peekActives", Json::array({active("test", 31)})); damaged("peekActives", Json::array({active(5, 8)}));
        damaged("peekActives", Json::array({active("", 8)})); damaged("peekActives", Json::array({active("test", 8), active("test", 8)}));
        damaged("peekActives", Json::array({Json{{"groupID", "test"}, {"startedAt", t}}}));
        damaged("peekLastStartedAt", "x");
        damaged("peekActive", Json{{"groupIDs", test}, {"startedAt", t}, {"endsAt", t + 60}, {"minutes", 31}});
    }
    // Upgrade from the shared peek: the old last start counts against every group until it ages out, and never gives a peek back.
    {
        Json saved = Workspace::Empty(); saved["enabled"] = true; saved["groups"].push_back(Group());
        saved["groups"].push_back(OtherGroup("other", "C:\\Apps\\other.exe")); saved["peekLastStartedAt"] = t;
        Json disk; Workspace w(saved, [&](const Json& value){ disk = value; });
        const auto p = PeekOf(w, t + 60);
        Check(p.at("availableCount") == 0 && p.at("nextAvailableAt").get<std::string>() == ISOTime(t + 8 * hour)
            && PeekReason(w, t + 60, 0) == "Next peek at " + ISOTime(t + 8 * hour) + "." && PeekReason(w, t + 60, 1) == "Next peek at " + ISOTime(t + 8 * hour) + "."
            && SnapAt(w, t + 60, 1).at("peekAvailableAt").get<std::string>() == ISOTime(t + 8 * hour), "the old last start blocks every group's peek");
        Check(RejectsWith([&]{ UsePeek(w, "test", t + 60); }, "Next peek at") && RejectsWith([&]{ UsePeek(w, "other", t + 8 * hour - 1); }, "Next peek at"),
            "no group can peek before the old interval ends");
        Check(PeekOf(w, t + 8 * hour).at("availableCount") == 2, "every group's peek is back once the old interval ends");
        UsePeek(w, "test", t + 8 * hour);
        Check(disk.at("peekLastStartedAt") == t && disk.at("peekUses") == Json{{"test", t + 8 * hour}} && PeekOf(w, t + 8 * hour).at("availableCount") == 1,
            "the old start is kept while it could matter and no longer written");
        Run(w, {{"type", "setEnforcement"}, {"enabled", true}}, t + day);
        Check(!disk.contains("peekLastStartedAt") && disk.at("peekUses") == Json{{"test", t + 8 * hour}}, "the old start is dropped after 24 hours");
    }
    // Upgrade: an old shared peek on two groups becomes two running peeks, and both groups' peeks count as used; a group it did not name is unaffected.
    {
        Json saved = Workspace::Empty(); saved["enabled"] = true; saved["groups"].push_back(Group());
        saved["groups"].push_back(OtherGroup("other", "C:\\Apps\\other.exe")); saved["groups"].push_back(OtherGroup("third", "C:\\Apps\\third.exe"));
        saved["peekActive"] = {{"groupIDs", Json::array({"test", "other"})}, {"startedAt", t}, {"endsAt", t + 480}, {"minutes", 8}};
        Json disk; Workspace w(saved, [&](const Json& value){ disk = value; });
        const auto& doc = w.document();
        Check(!doc.contains("peekActive") && doc.at("peekActives") == Json::array({
                {{"groupID", "test"}, {"startedAt", t}, {"endsAt", t + 480}, {"minutes", 8}}, {{"groupID", "other"}, {"startedAt", t}, {"endsAt", t + 480}, {"minutes", 8}}})
            && doc.at("peekUses") == Json{{"other", t}, {"test", t}}, "the old peek becomes one running peek per group");
        Check(Apps(w, t + 60) == std::vector<std::string>{"c:\\apps\\third.exe"} && Apps(w, t + 480).size() == 3, "both groups stay paused until the old end");
        const auto p = PeekOf(w, t + 60);
        Check(p.at("activePeeks").size() == 2 && p.at("activePeeks")[1].at("groupID") == "other" && p.at("availableCount") == 1
            && PeekReason(w, t + 60, 0) == "A peek is running until " + ISOTime(t + 480) + "." && PeekReason(w, t + 60, 1) == "A peek is running until " + ISOTime(t + 480) + "."
            && SnapAt(w, t + 60, 2).at("peekEligible").at("ok") == true, "both migrated peeks running; the group it did not name can still peek");
        Check(PeekReason(w, t + 480, 0) == "Next peek at " + ISOTime(t + 8 * hour) + "." && PeekReason(w, t + 480, 1) == "Next peek at " + ISOTime(t + 8 * hour) + ".",
            "both groups' peeks count as used");
        Check(RejectsWith([&]{ UsePeek(w, "other", t + 600); }, "other apps: Next peek at " + ISOTime(t + 8 * hour)), "a migrated group cannot peek again early");
        UsePeek(w, "third", t + 600);
        Check(!disk.contains("peekActive") && disk.at("peekUses") == Json{{"other", t}, {"test", t}, {"third", t + 600}}
            && disk.at("peekActives").size() == 1 && disk.at("peekActives")[0].at("groupID") == "third", "migration saved on the next commit; ended peeks dropped");
    }
    // Settings: tightening applies at once; loosening waits 4 days; cancel drops it; out-of-range values refused.
    {
        Fixture f(0, t);
        for (const Json& bad : {Json(0), Json(31), Json(8.5), Json("8")})
            Check(RejectsWith([&]{ SetPeek(f.w, bad, 8, t); }, "1 to 30 minutes"), "invalid peek length refused");
        for (const Json& bad : {Json(0), Json(25), Json(1.5), Json("8")})
            Check(RejectsWith([&]{ SetPeek(f.w, 8, bad, t); }, "every 1 to 24 hours"), "invalid peek interval refused");
        SetPeek(f.w, 5, 12, t);
        Check(f.disk.at("peekMinutes") == 5 && f.disk.at("peekIntervalHours") == 12 && !f.disk.contains("peekPending")
            && PeekOf(f.w, t).at("minutes") == 5 && PeekOf(f.w, t).at("intervalHours") == 12, "tightening applies at once");
        SetPeek(f.w, 10, 6, t + 100);
        auto p = PeekOf(f.w, t + 100);
        Check(p.at("minutes") == 5 && p.at("intervalHours") == 12 && p.at("pending").at("minutes") == 10 && p.at("pending").at("intervalHours") == 6
            && p.at("pending").at("effectiveAt").get<std::string>() == ISOTime(t + 100 + delay), "loosening waits four days");
        const auto revision = f.disk.at("revision");
        SetPeek(f.w, 10, 6, t + 200);
        Check(f.disk.at("peekPending").at("effectiveAt") == t + 100 + delay && f.disk.at("revision") == revision, "repeating a waiting loosening keeps its date");
        SetPeek(f.w, 12, 6, t + 300);
        Check(f.disk.at("peekPending").at("minutes") == 12 && f.disk.at("peekPending").at("effectiveAt") == t + 300 + delay, "a new loosening starts over");
        Check(PeekOf(f.w, t + 300 + delay - 1).at("minutes") == 5, "loosening not in force a second early");
        p = PeekOf(f.w, t + 300 + delay);
        Check(p.at("minutes") == 12 && p.at("intervalHours") == 6 && !p.contains("pending"), "loosening in force after four days");
        const int64_t later = t + 300 + delay;
        Run(f.w, {{"type", "setEnforcement"}, {"enabled", true}}, later);
        Check(f.disk.at("peekMinutes") == 12 && f.disk.at("peekIntervalHours") == 6 && !f.disk.contains("peekPending"), "loosening saved on the next commit");
        SetPeek(f.w, 20, 6, later + 60);
        Check(f.disk.contains("peekPending"), "another loosening waiting");
        Run(f.w, {{"type", "cancelPeekChange"}}, later + 120);
        Check(!f.disk.contains("peekPending") && PeekOf(f.w, later + delay).at("minutes") == 12, "cancel drops the waiting change");
        Check(Run(f.w, {{"type", "cancelPeekChange"}}, later + 180).at("message") == "No peek change is waiting.", "cancel with nothing waiting is not an error");
        SetPeek(f.w, 20, 6, later + 240); SetPeek(f.w, 10, 6, later + 300);
        Check(f.disk.at("peekMinutes") == 10 && !f.disk.contains("peekPending"), "tightening replaces a waiting loosening");
    }
    // A mixed change: the longer interval applies now, the longer peek waits 4 days.
    {
        Fixture f(0, t); UsePeek(f.w, "test", t);
        SetPeek(f.w, 15, 12, t + 600);
        const auto p = PeekOf(f.w, t + 600);
        Check(f.disk.at("peekMinutes") == 8 && f.disk.at("peekIntervalHours") == 12 && p.at("minutes") == 8 && p.at("intervalHours") == 12
            && p.at("pending").at("minutes") == 15 && p.at("pending").at("intervalHours") == 12, "mixed change: interval now, length pending");
        Check(p.at("nextAvailableAt").get<std::string>() == ISOTime(t + 12 * hour) && Snap(f.w, t + 600).at("peekAvailableAt").get<std::string>() == ISOTime(t + 12 * hour),
            "the interval in force now decides the group's next peek");
        Check(PeekOf(f.w, t + 600 + delay).at("minutes") == 15, "longer peek applies after four days");
    }
    // A loosening recorded under the earlier 7-day delay keeps its recorded date: never sooner, never later.
    {
        Json saved = Workspace::Empty(); saved["enabled"] = true; saved["groups"].push_back(Group());
        saved["peekMinutes"] = 5; saved["peekIntervalHours"] = 8;
        saved["peekPending"] = {{"minutes", 10}, {"intervalHours", 8}, {"bonusPenaltyDays", 4}, {"effectiveAt", t + 7 * day}};
        Json disk = saved; Workspace w(saved, [&](const Json& d) { disk = d; });
        Check(PeekOf(w, t + delay).at("minutes") == 5 && PeekOf(w, t + 7 * day - 1).at("minutes") == 5, "an older pending change does not apply after only four days");
        Check(PeekOf(w, t + 7 * day).at("minutes") == 10, "an older pending change applies at its recorded date");
        Run(w, {{"type", "setPeekSettings"}, {"minutes", 10}, {"intervalHours", 8}}, t + 60);
        Check(disk.at("peekPending").at("effectiveAt") == t + 7 * day, "asking again for the waiting value keeps the recorded date");
        Run(w, {{"type", "setPeekSettings"}, {"minutes", 12}, {"intervalHours", 8}}, t + 120);
        Check(disk.at("peekPending").at("effectiveAt") == t + 120 + delay, "a different loosening waits the new four days");
    }
}
Json UseBonus(Workspace& w, const std::string& groupID, int64_t now) { return Run(w, {{"type", "useBonusPeek"}, {"groupID", groupID}}, now); }
Json SetPeekDays(Workspace& w, int minutes, int hours, const Json& days, int64_t now) {
    return Run(w, {{"type", "setPeekSettings"}, {"minutes", minutes}, {"intervalHours", hours}, {"bonusPenaltyDays", days}}, now);
}
Json BonusOf(const Workspace& w, int64_t now, size_t index = 0) { return SnapAt(w, now, index).at("bonusPeek"); }
// One enforced group whose regular peek was used a minute before `now`, with the given saved state.
Json UsedPeekDocument(int64_t now, int minutes) {
    Json saved = Workspace::Empty(); saved["enabled"] = true; saved["groups"].push_back(Group());
    saved["peekMinutes"] = minutes; saved["peekUses"] = {{"test", now - 60}};
    return saved;
}
Json Penalty(const std::string& id, const Json& startedAt, const Json& minutes, const Json& expiresAt) {
    return {{"id", id}, {"startedAt", startedAt}, {"minutes", minutes}, {"expiresAt", expiresAt}};
}
void BonusPeekTests() {
    const int64_t t = kAfterPeekAmnesty + 20000000, hour = 3600, day = 86400, delay = 4 * 86400;
    // The cost is ceil(L/5) of the effective length L, and a bonus peek lasts exactly L minutes; refused when nothing would be left.
    for (const auto& [length, cost] : std::vector<std::pair<int, int>>{{8, 2}, {6, 2}, {5, 1}, {4, 1}, {3, 1}, {2, 1}, {30, 6}}) {
        Json disk; Workspace w(UsedPeekDocument(t, length), [&](const Json& value){ disk = value; });
        Check(BonusOf(w, t) == Json{{"ok", true}, {"minutes", length}, {"cost", cost}}, "bonus peek offered with its length and cost");
        UseBonus(w, "test", t);
        Check(disk.at("peekPenalties").size() == 1 && disk.at("peekPenalties")[0].at("minutes") == cost
            && disk.at("peekPenalties")[0].at("expiresAt") == t + 4 * day && disk.at("peekPenalties")[0].at("startedAt") == t, "cost recorded for four days");
        Check(PeekOf(w, t).at("effectiveMinutes") == length - cost && PeekOf(w, t).at("minutes") == length, "peeks shortened by the cost; the setting stays");
        Check(!Blocked(w, t + length * 60 - 1) && Blocked(w, t + length * 60), "a bonus peek lasts exactly its length");
    }
    {
        Json disk; Workspace w(UsedPeekDocument(t, 1), [&](const Json& value){ disk = value; });
        Check(BonusOf(w, t) == Json{{"ok", false}, {"reason", "Peeks are already at 1 minute."}, {"minutes", 1}, {"cost", 1}}, "no bonus peek at one minute");
        Check(RejectsWith([&]{ UseBonus(w, "test", t); }, "Test apps: Peeks are already at 1 minute."), "a one-minute bonus peek refused");
        Check(disk.is_null(), "refused bonus peek stores nothing");
    }
    // Offered only once the regular peek is used, and never while a peek runs; it never moves the regular peek's timer.
    {
        Fixture f(0, t);
        const auto s = f.w.Snapshot(t, 2, 600);
        bool advertised = false; for (const auto& c : s.at("capabilities")) advertised = advertised || c == "bonusPeek";
        const auto& p = s.at("peek");
        Check(advertised && p.at("effectiveMinutes") == 8 && p.at("bonusPenaltyDays") == 4 && !p.contains("penalties") && !p.contains("pendingBonusPenaltyDays"),
            "bonus peek defaults reported");
        Check(BonusOf(f.w, t) == Json{{"ok", false}, {"reason", "Your regular peek is available."}, {"minutes", 8}, {"cost", 2}}, "no bonus while the regular peek is available");
        Check(RejectsWith([&]{ UseBonus(f.w, "test", t); }, "Test apps: Your regular peek is available."), "bonus refused while the regular peek is available");
        Check(RejectsWith([&]{ Run(f.w, {{"type", "useBonusPeek"}}, t); }, "Choose a blocking group") && RejectsWith([&]{ UseBonus(f.w, "missing", t); }, "no longer exists"),
            "bonus peek needs an existing group");
        UsePeek(f.w, "test", t);
        Check(BonusOf(f.w, t + 60).at("reason") == "A peek is running until " + ISOTime(t + 480) + "." && RejectsWith([&]{ UseBonus(f.w, "test", t + 60); }, "A peek is running"),
            "no bonus during the regular peek");
        Check(BonusOf(f.w, t + 480).at("ok") == true && PeekReason(f.w, t + 480, 0) == "Next peek at " + ISOTime(t + 8 * hour) + ".", "bonus offered once the regular peek is used");
        const auto reply = UseBonus(f.w, "test", t + 600);
        Check(reply.at("message").get<std::string>() == "Bonus peek: Test apps open on this device until " + ISOTime(t + 600 + 480) + ". Peeks are 6 minutes now; these 2 minutes come back at "
            + ISOTime(t + 600 + 4 * day) + ".", "bonus peek reply");
        const auto& rp = reply.at("snapshot").at("peek");
        Check(rp.at("activePeeks") == Json::array({{{"groupID", "test"}, {"startedAt", ISOTime(t + 600)}, {"endsAt", ISOTime(t + 1080)}, {"bonus", true}}})
            && rp.at("penalties") == Json::array({{{"minutes", 2}, {"expiresAt", ISOTime(t + 600 + 4 * day)}}}) && rp.at("effectiveMinutes") == 6 && rp.at("minutes") == 8,
            "running bonus peek and its cost reported");
        const auto g = Snap(f.w, t + 700);
        Check(g.at("status") == "suspended" && g.at("now").at("headline").get<std::string>() == "Bonus peek until " + ISOTime(t + 1080)
            && g.at("peekUntil").get<std::string>() == ISOTime(t + 1080) && g.at("bonusPeek").at("reason").get<std::string>().find("A peek is running") == 0,
            "group paused by the bonus peek");
        Check(RejectsWith([&]{ UseBonus(f.w, "test", t + 700); }, "A peek is running") && RejectsWith([&]{ UsePeek(f.w, "test", t + 700); }, "A peek is running"),
            "a bonus peek cannot be extended");
        Check(f.disk.at("peekUses") == Json{{"test", t}} && g.at("peekAvailableAt").get<std::string>() == ISOTime(t + 8 * hour), "the regular peek's timer is untouched");
        const auto& history = f.disk.at("history");
        Check(history.size() == 2 && history[1].at("reason") == "bonusPeek" && history[1].at("bonusCostMinutes") == 2
            && history[1].at("endsAt").get<std::string>() == ISOTime(t + 1080), "bonus peek recorded in history with its cost");
        // The regular peek comes back on its own schedule and lasts the effective length.
        Check(SnapAt(f.w, t + 8 * hour, 0).at("peekEligible").at("ok") == true && BonusOf(f.w, t + 8 * hour).at("reason") == "Your regular peek is available.",
            "regular peek back at its interval");
        UsePeek(f.w, "test", t + 8 * hour);
        Check(!Blocked(f.w, t + 8 * hour + 359) && Blocked(f.w, t + 8 * hour + 360) && f.disk.at("peekActives").back().at("minutes") == 6,
            "a regular peek lasts the effective length");
    }
    // Costs stack, each comes back at its own expiry, and expired ones are pruned.
    {
        Json disk; Workspace w(UsedPeekDocument(t, 8), [&](const Json& value){ disk = value; });
        UseBonus(w, "test", t);
        Check(BonusOf(w, t + 480) == Json{{"ok", true}, {"minutes", 6}, {"cost", 2}}, "the next bonus peek is shorter and costs its own share");
        const int64_t second = t + 2 * hour;
        UseBonus(w, "test", second);
        Check(!Blocked(w, second + 359) && Blocked(w, second + 360), "the second bonus peek lasts the effective length");
        auto p = PeekOf(w, second);
        Check(p.at("effectiveMinutes") == 4 && p.at("penalties") == Json::array({{{"minutes", 2}, {"expiresAt", ISOTime(t + 4 * day)}},
            {{"minutes", 2}, {"expiresAt", ISOTime(second + 4 * day)}}}), "costs stack, soonest first");
        Check(PeekOf(w, t + 4 * day - 1).at("effectiveMinutes") == 4 && PeekOf(w, t + 4 * day).at("effectiveMinutes") == 6
            && PeekOf(w, t + 4 * day).at("penalties").size() == 1, "the first cost comes back at its expiry");
        Run(w, {{"type", "setEnforcement"}, {"enabled", true}}, t + 4 * day);
        Check(disk.at("peekPenalties").size() == 1 && disk.at("peekPenalties")[0].at("expiresAt") == second + 4 * day, "only expired costs are pruned");
        Check(PeekOf(w, second + 4 * day - 1).at("effectiveMinutes") == 6, "the second cost counts until its own expiry");
        p = PeekOf(w, second + 4 * day);
        Check(p.at("effectiveMinutes") == 8 && !p.contains("penalties"), "every cost back after expiry");
        Run(w, {{"type", "setEnforcement"}, {"enabled", true}}, second + 4 * day);
        Check(!disk.contains("peekPenalties"), "no costs stored once all expired");
    }
    // The effective length never drops below one minute.
    {
        Json saved = UsedPeekDocument(t, 8); saved["peekUses"] = Json::object();
        saved["peekPenalties"] = Json::array({Penalty("a", t, 5, t + day), Penalty("b", t, 5, t + day)});
        Json disk; Workspace w(saved, [&](const Json& value){ disk = value; });
        Check(PeekOf(w, t).at("effectiveMinutes") == 1, "effective length floors at one minute");
        UsePeek(w, "test", t);
        Check(!Blocked(w, t + 59) && Blocked(w, t + 60), "a regular peek at the floor lasts one minute");
        Check(BonusOf(w, t + 60).at("reason") == "Peeks are already at 1 minute.", "no bonus peek at the floor");
    }
    // Corrupt saved costs are clamped, never refused or dropped early, so editing one can never loosen peeks.
    {
        const auto effective = [&](const Json& penalty) {
            Json saved = UsedPeekDocument(t, 8); saved["peekPenalties"] = Json::array({penalty});
            Workspace w(saved, [](auto&){}); return PeekOf(w, t).at("effectiveMinutes").get<int>();
        };
        Check(effective(Penalty("a", t, 1000, t + day)) == 1, "a cost over 30 minutes counts as 30");
        Check(effective(Penalty("a", t, 0, t + day)) == 7 && effective(Penalty("a", t, -5, t + day)) == 7, "a cost under 1 minute counts as 1");
        Check(effective(Penalty("a", t, Json(UINT64_MAX), t + day)) == 1, "a huge cost counts as 30");
        Json saved = UsedPeekDocument(t, 8);
        saved["peekPenalties"] = Json::array({Penalty("long", t, 2, t + 365 * day), Penalty("future", t + 10 * day, 1, t + 30 * day),
            Penalty("old", t - 2 * day, 3, t - day), Penalty("forever", Json(UINT64_MAX), 1, Json(UINT64_MAX))});
        Json disk; Workspace w(saved, [&](const Json& value){ disk = value; });
        const auto p = PeekOf(w, t);
        Check(p.at("effectiveMinutes") == 4 && p.at("penalties") == Json::array({{{"minutes", 2}, {"expiresAt", ISOTime(t + 14 * day)}},
            {{"minutes", 1}, {"expiresAt", ISOTime(t + 300 + 14 * day)}}, {{"minutes", 1}, {"expiresAt", ISOTime(t + 300 + 14 * day)}}}),
            "costs lasting over 14 days, or starting far ahead, are clamped; expired ones ignored");
        Run(w, {{"type", "setEnforcement"}, {"enabled", true}}, t);
        Check(disk.at("peekPenalties").size() == 3 && disk.at("peekPenalties")[1].at("startedAt") == t + 300 && disk.at("peekPenalties")[1].at("expiresAt") == t + 300 + 14 * day,
            "clamped costs saved on commit; the expired one pruned");
        Workspace restored(disk, [](auto&){});
        Check(PeekOf(restored, t + 14 * day).at("effectiveMinutes") == 6 && PeekOf(restored, t + 300 + 14 * day - 1).at("effectiveMinutes") == 6 && PeekOf(restored, t + 300 + 14 * day).at("effectiveMinutes") == 8,
            "a clamped cost still expires");
        auto damaged = [&](const char* key, const Json& value) {
            Json doc = disk; doc[key] = value;
            Reject([&]{ Workspace broken(doc, [](auto&){}); }, "damaged bonus peek state refused");
        };
        Json many = Json::array(); for (int i = 0; i < 257; ++i) many.push_back(Penalty("p" + std::to_string(i), t, 1, t + day));
        damaged("peekPenalties", Json::object()); damaged("peekPenalties", many); damaged("peekPenalties", Json::array({Penalty("", t, 1, t + day)}));
        damaged("peekPenalties", Json::array({Penalty("a", t, "2", t + day)})); damaged("peekPenalties", Json::array({Penalty("a", t, 1.5, t + day)}));
        damaged("peekPenalties", Json::array({Json{{"id", "a"}, {"startedAt", t}, {"minutes", 1}}}));
        damaged("peekBonusPenaltyDays", 0); damaged("peekBonusPenaltyDays", 15);
        damaged("peekPending", Json{{"minutes", 8}, {"intervalHours", 8}, {"bonusPenaltyDays", 15}, {"effectiveAt", t}});
        damaged("peekActives", Json::array({Json{{"groupID", "test"}, {"startedAt", t}, {"endsAt", t + 60}, {"bonus", "yes"}}}));
    }
    // A saved bonus peek never outlasts its own length.
    {
        Json saved = UsedPeekDocument(t, 8);
        saved["peekActives"] = Json::array({{{"groupID", "test"}, {"startedAt", t}, {"endsAt", t + day}, {"minutes", 6}, {"bonus", true}}});
        Workspace w(saved, [](auto&){});
        Check(!Blocked(w, t + 359) && Blocked(w, t + 360) && PeekOf(w, t).at("activePeeks")[0].at("bonus") == true, "a bonus peek is bounded at its length");
    }
    // The cost duration: longer applies at once, shorter waits 4 days, costs already taken keep their expiry.
    {
        Fixture f(0, t); UsePeek(f.w, "test", t);
        for (const Json& bad : {Json(0), Json(15), Json(2.5), Json("4")})
            Check(RejectsWith([&]{ SetPeekDays(f.w, 8, 8, bad, t); }, "1 to 14 days"), "invalid cost duration refused");
        UseBonus(f.w, "test", t + 600);
        SetPeekDays(f.w, 8, 8, 10, t + 700);
        auto p = PeekOf(f.w, t + 700);
        Check(f.disk.at("peekBonusPenaltyDays") == 10 && p.at("bonusPenaltyDays") == 10 && !f.disk.contains("peekPending") && !p.contains("pendingBonusPenaltyDays"),
            "a longer cost duration applies at once");
        Check(p.at("penalties")[0].at("expiresAt").get<std::string>() == ISOTime(t + 600 + 4 * day), "a cost already taken keeps its expiry");
        const auto reply = SetPeekDays(f.w, 8, 8, 2, t + 800);
        Check(Mentions(reply.at("message"), "apply at " + ISOTime(t + 800 + delay)), "shorter cost duration reply names its date");
        p = PeekOf(f.w, t + 800);
        Check(p.at("bonusPenaltyDays") == 10 && p.at("pendingBonusPenaltyDays") == Json{{"value", 2}, {"effectiveAt", ISOTime(t + 800 + delay)}} && !p.contains("pending"),
            "a shorter cost duration waits four days; only it is shown waiting");
        const auto revision = f.disk.at("revision");
        SetPeek(f.w, 8, 8, t + 900);
        Check(f.disk.at("revision") == revision && f.disk.at("peekPending").at("bonusPenaltyDays") == 2, "absent cost duration keeps the waiting one");
        // A bonus peek taken while the shorter value waits costs for the duration in force.
        UseBonus(f.w, "test", t + 2 * hour);
        Check(f.disk.at("peekPenalties").back().at("expiresAt") == t + 2 * hour + 10 * day, "a new cost lasts the duration in force");
        Check(PeekOf(f.w, t + 800 + delay - 1).at("bonusPenaltyDays") == 10 && PeekOf(f.w, t + 800 + delay).at("bonusPenaltyDays") == 2
            && !PeekOf(f.w, t + 800 + delay).contains("pendingBonusPenaltyDays"), "the shorter duration in force after four days");
        Check(PeekOf(f.w, t + 800 + delay).at("penalties").back().at("expiresAt").get<std::string>() == ISOTime(t + 2 * hour + 10 * day), "earlier costs keep their expiry when it shortens");
        Run(f.w, {{"type", "setEnforcement"}, {"enabled", true}}, t + 800 + delay);
        Check(f.disk.at("peekBonusPenaltyDays") == 2 && !f.disk.contains("peekPending"), "the shorter duration saved on the next commit");
        SetPeekDays(f.w, 8, 8, 1, t + 800 + delay);
        Check(PeekOf(f.w, t + 800 + delay).contains("pendingBonusPenaltyDays"), "another shorter duration waiting");
        Run(f.w, {{"type", "cancelPeekChange"}}, t + 900 + delay);
        Check(!f.disk.contains("peekPending") && PeekOf(f.w, t + 900 + 2 * delay).at("bonusPenaltyDays") == 2, "cancel drops a waiting cost duration");
    }
    // Mixed requests: the tightening parts apply at once, the rest waits.
    {
        Fixture f(0, t);
        SetPeekDays(f.w, 15, 12, 6, t);
        auto p = PeekOf(f.w, t);
        Check(p.at("minutes") == 8 && p.at("intervalHours") == 12 && p.at("bonusPenaltyDays") == 6 && p.at("pending").at("minutes") == 15
            && !p.contains("pendingBonusPenaltyDays"), "longer interval and cost duration now, longer peek pending");
        SetPeekDays(f.w, 5, 12, 2, t + 60);
        p = PeekOf(f.w, t + 60);
        Check(p.at("minutes") == 5 && p.at("bonusPenaltyDays") == 6 && !p.contains("pending") && p.at("pendingBonusPenaltyDays").at("value") == 2,
            "shorter peek now, shorter cost duration pending; pending shown only for what differs");
        Check(PeekOf(f.w, t + 60 + delay).at("bonusPenaltyDays") == 2 && PeekOf(f.w, t + 60 + delay).at("minutes") == 5, "the waiting part applies after four days");
    }
}
// The one-off amnesty for the owner's testing: peek uses and bonus costs from before
// 2026-12-16T13:54:06Z never count and are dropped on load; later ones count as always.
void PeekAmnestyTests() {
    const int64_t cutoff = 1797429246, now = cutoff + 2 * 3600, day = 86400;
    Json saved = Workspace::Empty(); saved["enabled"] = true; saved["groups"].push_back(Group());
    saved["groups"].push_back(OtherGroup("other", "C:\\Apps\\other.exe"));
    saved["peekMinutes"] = 5; saved["peekIntervalHours"] = 23;
    saved["peekUses"] = {{"test", cutoff - 3600}, {"other", cutoff + 60}};
    saved["peekLastStartedAt"] = cutoff - 60;
    saved["peekPenalties"] = Json::array({Penalty("a", cutoff - 3600, 1, cutoff - 3600 + 4 * day),
        Penalty("b", cutoff - 1800, 1, cutoff - 1800 + 4 * day), Penalty("c", cutoff - 60, 1, cutoff - 60 + 4 * day)});
    {
        Json disk; Workspace w(saved, [&](const Json& value){ disk = value; });
        Check(PeekOf(w, now).at("effectiveMinutes") == 5, "costs before the cutoff no longer shorten peeks");
        Check(SnapAt(w, now, 0).at("peekEligible").at("ok") == true, "a peek used before the cutoff is available again");
        Check(PeekReason(w, now, 1).find("Next peek") == 0, "a peek used after the cutoff still waits out its interval");
        // Ignored on read at once; dropped from the saved document at the next commit.
        Run(w, {{"type", "setEnforcement"}, {"enabled", true}}, now);
        Check(!disk.contains("peekPenalties") && !disk.contains("peekLastStartedAt")
            && disk.at("peekUses") == Json{{"other", cutoff + 60}}, "earlier uses and costs dropped; a later use kept");
    }
    {
        saved["peekPenalties"].push_back(Penalty("d", cutoff, 2, cutoff + 4 * day));
        Workspace w(saved, [](const Json&){});
        Check(PeekOf(w, now).at("effectiveMinutes") == 3, "a cost from the cutoff on counts as always");
    }
}
// The one-off correction of a time between peeks over 8 hours saved before build 128.
void PeekIntervalCorrectionTests() {
    const int64_t t = kAfterPeekAmnesty, day = 86400;
    const auto saved = [](int hours) {
        Json doc = Workspace::Empty(); doc["groups"].push_back(Group());
        doc["peekMinutes"] = 5; doc["peekIntervalHours"] = hours; doc["peekBonusPenaltyDays"] = 6; return doc;
    };
    {
        Json disk; const auto save = [&](const Json& value){ disk = value; };
        Workspace w(saved(23), save);
        auto p = PeekOf(w, t);
        Check(p.at("intervalHours") == 8 && !p.contains("pending"), "a 23 hour interval becomes 8 at once");
        Check(p.at("minutes") == 5 && p.at("bonusPenaltyDays") == 6, "length and bonus cost days untouched");
        SetPeek(w, 5, 23, t);
        Check(disk.at("peekIntervalHours") == 23 && disk.at("peekIntervalCorrected") == true, "a later longer interval is saved and marked");
        Workspace again(disk, save);
        Check(PeekOf(again, t).at("intervalHours") == 23, "the correction applies only once");
        SetPeek(again, 5, 8, t);
        Check(PeekOf(again, t + 4 * day - 1).at("intervalHours") == 23 && PeekOf(again, t + 4 * day).at("intervalHours") == 8, "loosening again waits four days");
        Workspace waiting(disk, save);
        Check(PeekOf(waiting, t).at("intervalHours") == 23 && PeekOf(waiting, t).at("pending").at("intervalHours") == 8, "a later waiting change is left alone");
    }
    for (int hours : {1, 6, 8}) {
        Workspace w(saved(hours), [](const Json&){});
        Check(PeekOf(w, t).at("intervalHours") == hours, "8 hours or less untouched");
    }
    {
        Workspace w(Workspace::Empty(), [](const Json&){});
        SetPeek(w, 8, 12, t);
        Check(PeekOf(w, t).at("intervalHours") == 12, "a new workspace keeps a longer interval");
    }
    {
        auto doc = saved(23); doc["peekPending"] = {{"minutes", 5}, {"intervalHours", 8}, {"bonusPenaltyDays", 6}, {"effectiveAt", t + day}};
        Workspace same(doc, [](const Json&){});
        Check(!same.document().contains("peekPending") && PeekOf(same, t).at("intervalHours") == 8, "a waiting 8 hours has nothing left to do");
        doc["peekPending"] = {{"minutes", 10}, {"intervalHours", 23}, {"effectiveAt", t + day}};
        Workspace length(doc, [](const Json&){});
        Check(PeekOf(length, t).at("minutes") == 5 && PeekOf(length, t + day).at("minutes") == 10 && PeekOf(length, t + day).at("intervalHours") == 8,
            "a waiting longer peek keeps its date, with the corrected interval");
        doc["peekPending"] = {{"minutes", 5}, {"intervalHours", 4}, {"effectiveAt", t + day}};
        Workspace shorter(doc, [](const Json&){});
        Check(PeekOf(shorter, t + day - 1).at("intervalHours") == 8 && PeekOf(shorter, t + day).at("intervalHours") == 4, "a waiting shorter interval keeps its date");
    }
    {
        auto doc = saved(8); doc["peekIntervalCorrected"] = "yes";
        Reject([&]{ Workspace broken(doc, [](const Json&){}); }, "damaged correction mark refused");
    }
}
// Peek downtime and batch temporary access.
int64_t MondayMidnight() {
    int64_t days = (kAfterPeekAmnesty + 10000000) / 86400 + 1;
    while ((4 + days) % 7 != 1) ++days; // 1970-01-01 was a Thursday; 1 = Monday when Sunday is 0.
    return days * 86400;
}
// The local (weekday, minute) a PC at `offset` minutes from UTC shows at `now`.
void LocalTime(int64_t now, int offset, int& weekday, int& minute) {
    const int64_t week = (((now / 60 + offset + 4 * 1440) % 10080) + 10080) % 10080;
    weekday = static_cast<int>(week / 1440) + 1; minute = static_cast<int>(week % 1440);
}
Json At(Workspace& w, Json command, int64_t now, int offset = 0) {
    if (!command.contains("revision")) command["revision"] = std::to_string(w.document().at("revision").get<uint64_t>());
    int weekday, minute; LocalTime(now, offset, weekday, minute);
    return w.Handle(command, now, weekday, minute);
}
Json SnapshotAt(Workspace& w, int64_t now, int offset = 0) { return At(w, {{"type", "snapshot"}}, now, offset).at("snapshot"); }
Json Window(const Json& days, int start, int end) { return {{"days", days}, {"start", start}, {"end", end}}; }
Json SetDowntime(Workspace& w, const Json& windows, int64_t now, int offset = 0) {
    return At(w, {{"type", "setPeekSettings"}, {"minutes", 8}, {"intervalHours", 8}, {"downtime", windows}}, now, offset);
}
int WordCount(const Json& passage) { std::istringstream in(passage.get<std::string>()); std::string word; int n = 0; while (in >> word) ++n; return n; }
bool Has(const Json& list, const char* value) { for (const auto& item : list) if (item == value) return true; return false; }
void PeekDowntimeTests() {
    const int64_t monday = MondayMidnight(), hour = 3600, day = 86400, delay = 4 * day;
    const Json weeknights = Json::array({Window({2, 3, 4, 5, 6}, 1320, 420)}); // Mon-Fri 22:00 to 07:00 the next day.
    const Json everyNight = Json::array({Window({1, 2, 3, 4, 5, 6, 7}, 1320, 420)});
    // Defaults: advertised, no windows, nothing stored; a document from before downtime reads as none.
    {
        Fixture f(0, monday); const auto s = SnapshotAt(f.w, monday + 23 * hour);
        Check(Has(s.at("capabilities"), "peekDowntime") && s.at("peek").at("downtime") == Json::array() && !s.at("peek").contains("inDowntimeUntil")
            && !s.at("peek").contains("pendingDowntime") && !s.at("groups")[0].at("bonusPeek").contains("passageWords"), "no downtime by default");
        Check(s.at("groups")[0].at("peekEligible").at("ok") == true && !f.disk.contains("peekDowntime") && !f.disk.contains("peekZoneOffsets"), "nothing stored without downtime");
        Json legacy = Workspace::Empty(); legacy["enabled"] = true; legacy["groups"].push_back(Group()); legacy["peekMinutes"] = 5;
        Workspace old(legacy, [](auto&){});
        const auto o = SnapshotAt(old, monday + 23 * hour);
        Check(o.at("peek").at("downtime") == Json::array() && o.at("groups")[0].at("peekEligible").at("ok") == true, "a document without downtime has none");
    }
    // Coverage: days are the days a window starts on; one that crosses midnight runs into the next day.
    {
        Fixture f(0, monday); SetDowntime(f.w, weeknights, monday);
        Check(f.disk.at("peekDowntime") == weeknights && !f.disk.contains("peekPending"), "adding downtime applies at once");
        const auto inside = [&](int64_t at) { return SnapshotAt(f.w, at).at("peek").contains("inDowntimeUntil"); };
        Check(!inside(monday + 21 * hour + 59 * 60) && inside(monday + 22 * hour), "downtime starts at its start");
        Check(inside(monday + day + 7 * hour - 60) && !inside(monday + day + 7 * hour), "a window that crosses midnight ends the next morning");
        Check(!inside(monday + 3 * hour), "Monday before dawn is Sunday's night, which is not a chosen day");
        Check(inside(monday + 5 * day + 3 * hour) && !inside(monday + 5 * day + 23 * hour) && !inside(monday + 6 * day + 3 * hour),
            "Friday's window covers Saturday before dawn; Saturday and Sunday nights are open");
        const auto s = SnapshotAt(f.w, monday + 22 * hour + 30 * 60);
        const std::string until = ISOTime(monday + day + 7 * hour), reason = "Peek downtime until " + until + ".";
        Check(s.at("peek").at("inDowntimeUntil").get<std::string>() == until && s.at("peek").at("availableCount") == 0
            && s.at("groups")[0].at("peekEligible").at("ok") == false && s.at("groups")[0].at("peekEligible").at("reason").get<std::string>() == reason,
            "during downtime no group's regular peek is available, and it says until when");
        Check(RejectsWith([&]{ At(f.w, {{"type", "usePeek"}, {"groupID", "test"}}, monday + 22 * hour + 30 * 60); }, "Test apps: " + reason)
            && !f.disk.contains("peekUses"), "a regular peek is refused during downtime and uses nothing");
        // Equal start and end is 24 hours.
        Fixture g(0, monday); SetDowntime(g.w, Json::array({Window({4}, 600, 600)}), monday);
        Check(!SnapshotAt(g.w, monday + 2 * day + 10 * hour - 60).at("peek").contains("inDowntimeUntil")
            && SnapshotAt(g.w, monday + 2 * day + 10 * hour).at("peek").at("inDowntimeUntil").get<std::string>() == ISOTime(monday + 3 * day + 10 * hour),
            "equal start and end covers 24 hours");
        // The whole week: it never ends, so a week from now is reported.
        Fixture h(0, monday); SetDowntime(h.w, Json::array({Window({1, 2, 3, 4, 5, 6, 7}, 0, 0)}), monday);
        Check(SnapshotAt(h.w, monday + 5 * hour).at("peek").at("inDowntimeUntil").get<std::string>() == ISOTime(monday + 5 * hour + 7 * day), "downtime all week reports a week ahead");
    }
    // Malformed windows are refused.
    {
        Fixture f(0, monday);
        Json many = Json::array(); for (int i = 0; i < 17; ++i) many.push_back(Window({1}, i, i + 1));
        for (const Json& bad : {Json("x"), Json::array({Window(Json::array(), 0, 60)}), Json::array({Window({8}, 0, 60)}), Json::array({Window({2, 2}, 0, 60)}),
            Json::array({Window({2}, 1440, 60)}), Json::array({Window({2}, 0, -1)}), Json::array({Json{{"days", {2}}, {"start", 1.5}, {"end", 60}}}), Json::array({Json{{"days", {2}}, {"start", 0}}}), many})
            Reject([&]{ SetDowntime(f.w, bad, monday); }, "malformed downtime refused");
        Check(!f.disk.contains("peekDowntime"), "a refused change stores nothing");
    }
    // Tighten at once, loosen after four days; a mixed change does both.
    {
        Fixture f(0, monday); SetDowntime(f.w, weeknights, monday);
        SetDowntime(f.w, everyNight, monday + 60);
        Check(f.disk.at("peekDowntime") == everyNight && !f.disk.contains("peekPending") && !SnapshotAt(f.w, monday + 60).at("peek").contains("pendingDowntime"),
            "widening (a superset of the covered time) applies at once");
        const Json later = Json::array({Window({1, 2, 3, 4, 5, 6, 7}, 1380, 420)}); // An hour less each night.
        const auto reply = SetDowntime(f.w, later, monday + 120);
        const auto& p = reply.at("snapshot").at("peek");
        Check(p.at("downtime") == everyNight && p.at("pendingDowntime") == Json{{"windows", later}, {"effectiveAt", ISOTime(monday + 120 + delay)}}
            && f.disk.at("peekDowntime") == everyNight, "shrinking waits four days");
        Check(SnapshotAt(f.w, monday + 22 * hour + 60).at("peek").contains("inDowntimeUntil"), "the removed hour still counts while it waits");
        // Asking again without `downtime` (or for the same) keeps what was asked for and its date.
        At(f.w, {{"type", "setPeekSettings"}, {"minutes", 8}, {"intervalHours", 8}}, monday + 500);
        SetDowntime(f.w, later, monday + 600);
        Check(f.disk.at("peekPending").at("effectiveAt") == monday + 120 + delay && f.disk.at("peekPending").at("downtime") == later, "a waiting downtime change keeps its date");
        const int64_t applied = monday + 120 + delay;
        Check(SnapshotAt(f.w, applied - 1).at("peek").at("downtime") == everyNight && SnapshotAt(f.w, applied).at("peek").at("downtime") == later
            && !SnapshotAt(f.w, applied).at("peek").contains("pendingDowntime"), "the shrink applies exactly four days later");
        // Cancelling keeps the stricter windows.
        Fixture c(0, monday); SetDowntime(c.w, everyNight, monday); SetDowntime(c.w, Json::array(), monday + 60);
        Check(c.disk.at("peekDowntime") == everyNight && c.disk.at("peekPending").at("downtime") == Json::array(), "removing all downtime waits");
        At(c.w, {{"type", "cancelPeekChange"}}, monday + 120);
        Check(c.disk.at("peekDowntime") == everyNight && !c.disk.contains("peekPending") && SnapshotAt(c.w, monday + 60 + delay).at("peek").at("downtime") == everyNight,
            "cancelling the change keeps the downtime");
        // Mixed: new hours apply now, removed hours stay until the wait is over.
        Fixture m(0, monday); SetDowntime(m.w, weeknights, monday);
        const Json midday = Json::array({Window({3}, 600, 720)}); // Tuesday 10:00 to 12:00 only.
        SetDowntime(m.w, midday, monday + 60);
        Check(m.disk.at("peekDowntime") == Json::array({weeknights[0], midday[0]}) && m.disk.at("peekPending").at("downtime") == midday, "a mixed change covers both until the wait ends");
        Check(SnapshotAt(m.w, monday + day + 11 * hour).at("peek").contains("inDowntimeUntil") && SnapshotAt(m.w, monday + 23 * hour).at("peek").contains("inDowntimeUntil"),
            "the added and the removed hours are both in force meanwhile");
        const auto after = SnapshotAt(m.w, monday + 7 * day + 23 * hour);
        Check(after.at("peek").at("downtime") == midday && !after.at("peek").contains("inDowntimeUntil"), "after four days only the requested windows remain");
        // A longer peek and wider downtime together: the downtime applies now, the length waits.
        Fixture l(0, monday);
        At(l.w, {{"type", "setPeekSettings"}, {"minutes", 12}, {"intervalHours", 8}, {"downtime", weeknights}}, monday);
        Check(l.disk.at("peekDowntime") == weeknights && l.disk.at("peekMinutes") == 8 && l.disk.at("peekPending").at("minutes") == 12
            && !SnapshotAt(l.w, monday + 60).at("peek").contains("pendingDowntime"), "tightening downtime is not held back by a waiting loosening");
    }
    // Damaged saved downtime is read the stricter way, never dropped.
    {
        Json damaged = Workspace::Empty(); damaged["enabled"] = true; damaged["groups"].push_back(Group()); damaged["peekDowntime"] = "none";
        Workspace w(damaged, [](auto&){});
        Check(SnapshotAt(w, monday + 12 * hour).at("peek").contains("inDowntimeUntil"), "unreadable downtime counts as the whole week");
        damaged["peekDowntime"] = Json::array({Json{{"days", {9}}, {"start", "late"}, {"end", 5}}});
        Workspace v(damaged, [](auto&){});
        Check(v.document().at("peekDowntime") == Json::array({Window({1, 2, 3, 4, 5, 6, 7}, 0, 0)}), "a damaged window covers every day, all day");
    }
    // Bonus peeks during downtime: offered even with the regular peek unused, behind a 20-word passage, at the usual cost.
    {
        Fixture f(0, monday); SetDowntime(f.w, weeknights, monday);
        const int64_t t = monday + 22 * hour + 600;
        Check(RejectsWith([&]{ At(f.w, {{"type", "useBonusPeek"}, {"groupID", "test"}}, monday + 20 * hour); }, "Your regular peek is available")
            && !SnapshotAt(f.w, monday + 20 * hour).at("groups")[0].at("bonusPeek").contains("passageWords"), "outside downtime a bonus peek is as before");
        const auto offer = SnapshotAt(f.w, t).at("groups")[0].at("bonusPeek");
        Check(offer == Json{{"ok", true}, {"minutes", 8}, {"cost", 2}, {"passageWords", 20}}, "bonus peek offered during downtime with its passage and cost");
        const auto reply = At(f.w, {{"type", "useBonusPeek"}, {"groupID", "test"}}, t);
        const auto challenge = reply.at("challenge");
        Check(WordCount(challenge.at("passage")) == 20 && challenge.at("title") == "Bonus peek: Test apps" && Mentions(challenge.at("detail"), "costs 2 minutes"),
            "the bonus peek asks for a 20-word passage first");
        Check(!f.disk.contains("peekActives") && !f.disk.contains("peekPenalties") && f.disk.at("history").empty() && Blocked(f.w, t), "nothing opens and nothing is charged before the passage");
        Check(RejectsRetryable([&]{ At(f.w, {{"type", "submitChallenge"}, {"challengeID", challenge.at("id")}, {"typed", "not the passage"}}, t + 30); })
            && !f.disk.contains("peekActives") && !f.disk.contains("peekPenalties"), "a wrong passage opens nothing");
        const auto done = At(f.w, {{"type", "submitChallenge"}, {"challengeID", challenge.at("id")}, {"typed", challenge.at("passage")}}, t + 60);
        Check(f.disk.at("peekActives") == Json::array({{{"groupID", "test"}, {"startedAt", t + 60}, {"endsAt", t + 60 + 480}, {"minutes", 8}, {"bonus", true}}})
            && f.disk.at("peekPenalties").size() == 1 && f.disk.at("peekPenalties")[0].at("minutes") == 2
            && f.disk.at("peekPenalties")[0].at("expiresAt") == t + 60 + 4 * day && !f.disk.contains("peekUses"), "the verified passage starts the bonus peek and takes its cost");
        Check(f.disk.at("history").size() == 1 && f.disk.at("history")[0].at("reason") == "bonusPeek" && f.disk.at("history")[0].at("bonusCostMinutes") == 2
            && done.at("snapshot").at("peek").at("effectiveMinutes") == 6, "recorded as a bonus peek with its cost");
        int weekday, minute; LocalTime(t + 120, 0, weekday, minute);
        Check(f.w.ActiveApplications(t + 120, weekday, minute).empty() && f.w.ActiveApplications(t + 60 + 480, weekday, minute).size() == 1, "the bonus peek opens the group for its length");
        Check(RejectsChallengeEnded([&]{ At(f.w, {{"type", "submitChallenge"}, {"challengeID", challenge.at("id")}, {"typed", challenge.at("passage")}}, t + 90); }), "a used passage cannot start another");
        // A passage finished after downtime has ended, with the regular peek available, starts nothing.
        Fixture e(0, monday); SetDowntime(e.w, weeknights, monday);
        const auto late = At(e.w, {{"type", "useBonusPeek"}, {"groupID", "test"}}, monday + day + 7 * hour - 600).at("challenge");
        Check(RejectsChallengeEnded([&]{ At(e.w, {{"type", "submitChallenge"}, {"challengeID", late.at("id")}, {"typed", late.at("passage")}}, monday + day + 7 * hour + 60); })
            && !e.disk.contains("peekActives") && !e.disk.contains("peekPenalties"), "everything is checked again when the passage is submitted");
    }
    // A regular peek already running when downtime starts runs to its end.
    {
        Fixture f(0, monday); SetDowntime(f.w, weeknights, monday);
        const int64_t t = monday + 22 * hour - 120;
        At(f.w, {{"type", "usePeek"}, {"groupID", "test"}}, t);
        const auto s = SnapshotAt(f.w, monday + 22 * hour + 60);
        int weekday, minute; LocalTime(monday + 22 * hour + 60, 0, weekday, minute);
        Check(s.at("peek").contains("inDowntimeUntil") && s.at("groups")[0].at("peekUntil").get<std::string>() == ISOTime(t + 480)
            && f.w.ActiveApplications(monday + 22 * hour + 60, weekday, minute).empty() && f.w.ActiveApplications(t + 480, weekday, minute).size() == 1,
            "a peek running when downtime starts runs to its end");
    }
    // Moving the clock's zone does not open peeks: an offset seen in the last four days still counts.
    {
        Fixture f(0, monday); SetDowntime(f.w, everyNight, monday);
        Check(f.disk.at("peekZoneOffsets") == Json::array({{{"offset", 0}, {"seenAt", monday}}}), "the offset downtime was set under is remembered at once");
        SnapshotAt(f.w, monday + 22 * hour + 600);
        Check(f.disk.at("peekZoneOffsets").size() == 1 && f.disk.at("peekZoneOffsets")[0].at("offset") == 0, "the local offset is remembered while downtime is set");
        const auto revision = f.disk.at("revision");
        // 22:30 UTC, but the PC now claims a zone three hours behind (19:30 local).
        const auto moved = SnapshotAt(f.w, monday + 22 * hour + 1800, -180);
        Check(moved.at("groups")[0].at("peekEligible").at("ok") == false && moved.at("peek").at("inDowntimeUntil").get<std::string>() == ISOTime(monday + day + 10 * hour),
            "the earlier zone's downtime still applies, until both readings are clear");
        Check(f.disk.at("peekZoneOffsets").size() == 2 && f.disk.at("revision") == revision, "the new offset is remembered too, without a new revision");
        Check(RejectsWith([&]{ At(f.w, {{"type", "usePeek"}, {"groupID", "test"}}, monday + 22 * hour + 1800, -180); }, "Peek downtime until"), "a regular peek stays refused after the zone moves");
        // A PC that never showed the other zone is judged by its own local time alone.
        Fixture g(0, monday); SetDowntime(g.w, everyNight, monday, -180);
        Check(SnapshotAt(g.w, monday + 22 * hour + 1800, -180).at("groups")[0].at("peekEligible").at("ok") == true, "local time alone decides when no other zone was seen");
        // Four days (and the hourly refresh) after an offset was last seen it no longer counts.
        Check(SnapshotAt(f.w, monday + 4 * day + 22 * hour + 1800, -180).at("groups")[0].at("peekEligible").at("ok") == false, "an offset still counts just inside four days");
        Check(SnapshotAt(f.w, monday + 5 * day + 22 * hour + 1800, -180).at("groups")[0].at("peekEligible").at("ok") == true, "an offset not seen for more than four days no longer counts");
    }
}
Json BatchGroup(const std::string& id, int words, int wait, int maximum = 60) {
    auto g = Group(); g["id"] = id; g["name"] = id; g["applications"] = {"C:\\Apps\\" + id + ".exe"};
    g["temporaryPolicy"] = {{"allowed", true}, {"words", words}, {"maximumMinutes", maximum}, {"resetDays", 2}, {"waitMinutes", wait}};
    return g;
}
struct BatchFixture {
    Json disk = Workspace::Empty();
    Workspace w{Workspace::Empty(), [this](const Json& value){ disk = value; }};
    BatchFixture(const std::vector<Json>& groups, int64_t now) {
        for (const auto& group : groups) Run(w, {{"type", "saveGroup"}, {"group", group}}, now);
        Run(w, {{"type", "setEnforcement"}, {"enabled", true}}, now);
    }
    Json group(const std::string& id, int64_t now) const {
        const Json snapshot = w.Snapshot(now, 2, 600);
        for (const auto& g : snapshot.at("groups")) if (g.at("id") == id) return g;
        throw std::runtime_error("no such group in the snapshot");
    }
    Json request(const Json& ids, int minutes, int64_t now) {
        Json command{{"type", "requestTemporaryAccess"}, {"groupID", ids[0]}, {"minutes", minutes}, {"reason", "conscious"}};
        if (ids.size() > 1) command["groupIDs"] = ids;
        return Run(w, command, now).at("challenge");
    }
    Json open(const Json& ids, int minutes, int64_t now) { return Submit(w, request(ids, minutes, now), now); }
    Json add(const std::string& anchor, const Json& ids, int64_t now) { return Run(w, {{"type", "addToTemporaryAccess"}, {"anchorGroupID", anchor}, {"groupIDs", ids}}, now); }
};
Json WithoutID(Json entry) { entry.erase("id"); return entry; }
void BatchAccessTests() {
    const int64_t t = 3000000;
    // One challenge for several groups: the longest passage and the longest wait among them.
    {
        BatchFixture f({BatchGroup("a", 40, 0), BatchGroup("b", 20, 10), BatchGroup("c", 30, 5)}, t);
        Check(Has(f.w.Snapshot(t, 2, 600).at("capabilities"), "batchAccess"), "batch access advertised");
        const auto c = f.request({"a", "b", "c"}, 30, t);
        Check(c.at("batch") == Json{{"groupIDs", {"a", "b", "c"}}, {"minutes", 30}, {"words", 40}, {"waitMinutes", 10}, {"wordsSetBy", "a"}, {"waitSetBy", "b"}}
            && WordCount(c.at("passage")) == 40 && c.at("title") == "Temporary access: 3 groups" && Mentions(c.at("detail"), "set by a") && Mentions(c.at("detail"), "set by b"),
            "the combined challenge is the maximum of each component and names who sets it");
        Check(f.disk.at("pauses").empty(), "nothing opens before the passage");
        Submit(f.w, c, t);
        for (const char* id : {"a", "b", "c"})
            Check(f.disk.at("pauses").at(id) == Json{{"opensAt", t + 600}, {"until", t + 600 + 1800}, {"total", 30}, {"grants", 1}}
                && f.disk.at("backoff").at(id) == Json{{"started", t}, {"grants", 1}}, "each group records its own pause and backoff, opening after the combined wait");
        Check(f.disk.at("history").size() == 3 && f.disk.at("history")[1].at("groupID") == "b" && f.disk.at("history")[1].at("reason") == "conscious"
            && f.disk.at("history")[1].at("reflection") == "Read one intentional article", "each group gets its own history entry");
        // The group that sets the wait is recorded exactly as its own solo request would be.
        BatchFixture solo({BatchGroup("a", 40, 0), BatchGroup("b", 20, 10), BatchGroup("c", 30, 5)}, t);
        solo.open({"b"}, 30, t);
        Check(solo.disk.at("pauses").at("b") == f.disk.at("pauses").at("b") && solo.disk.at("backoff").at("b") == f.disk.at("backoff").at("b")
            && WithoutID(solo.disk.at("history")[0]) == WithoutID(f.disk.at("history")[1]), "per-group accounting is identical to a solo request");
        Check(f.group("b", t + 700).at("temporaryPassageWords") == solo.group("b", t + 700).at("temporaryPassageWords")
            && f.group("b", t + 700).at("temporaryPassageWords") == 40, "the next passage grows exactly as after a solo grant");
        // The anchor is the group that itself needed the most words, with its OWN wait, not the batch's.
        Check(f.disk.at("batches").size() == 1 && f.disk.at("batches").at("a").at("words") == 40 && f.disk.at("batches").at("a").at("wait") == 0, "the anchor keeps its own requirement");
        Check(!f.w.Snapshot(t + 599, 2, 600).contains("accessBatches") && !f.group("a", t + 599).contains("suspendedUntil"), "nothing is open, and no anchor is listed, during the wait");
        Check(f.w.Snapshot(t + 600, 2, 600).at("accessBatches") == Json::array({{{"anchorGroupID", "a"}, {"untilAt", ISOTime(t + 2400)}, {"groupIDs", Json::array()}}}), "the open anchor is listed");
        // No group waits: no waitSetBy.
        BatchFixture n({BatchGroup("a", 40, 0, 480), BatchGroup("b", 20, 0, 480)}, t);
        const auto plain = n.request({"b", "a"}, 120, t);
        Check(!plain.at("batch").contains("waitSetBy") && plain.at("batch").at("waitMinutes") == 0 && plain.at("batch").at("words") == 80, "a long request doubles the combined passage");
    }
    // Refused requests, and all or nothing.
    {
        auto off = BatchGroup("off", 20, 0); off["temporaryPolicy"]["allowed"] = false;
        BatchFixture f({BatchGroup("a", 40, 0), BatchGroup("b", 20, 10), off, BatchGroup("short", 20, 0, 10)}, t);
        const auto ask = [&](const Json& ids, const char* primary = "a") {
            Run(f.w, {{"type", "requestTemporaryAccess"}, {"groupID", primary}, {"groupIDs", ids}, {"minutes", 30}, {"reason", "conscious"}}, t); };
        Check(RejectsWith([&]{ ask({"a", "off"}); }, "off: This group's saved policy does not allow temporary access."), "a group with temporary access off cannot be batched");
        Check(RejectsWith([&]{ ask({"a", "short"}); }, "short: Choose an allowed duration."), "every group must accept the duration on its own");
        Reject([&]{ ask({"a"}); }, "a batch needs two groups"); Reject([&]{ ask({"a", "a"}); }, "a batch names each group once");
        Reject([&]{ ask({"b", "short"}); }, "a batch must include the requested group"); Reject([&]{ ask({"a", "missing"}); }, "a batch names existing groups");
        Json many = Json::array(); for (int i = 0; i < 17; ++i) many.push_back(i == 0 ? "a" : "b");
        Reject([&]{ ask(many); }, "a batch names at most 16 groups");
        Check(f.disk.at("pauses").empty() && f.disk.at("backoff").empty() && f.disk.at("history").empty(), "refused batches grant nothing");
        // A group whose scheduled access would end before the batch's wait does: refused at the request...
        BatchFixture g({BatchGroup("x", 20, 0), BatchGroup("y", 20, 10)}, t);
        g.open({"x"}, 30, t);
        const auto c = g.request({"x", "y"}, 10, t + 60);
        Check(c.at("batch").at("words") == 40 && c.at("batch").at("wordsSetBy") == "x", "a group already open sets the passage with its doubled length");
        // ...and when time has passed, at the passage: nothing is granted to any group.
        const auto before = g.disk;
        Check(RejectsChallengeEnded([&]{ Submit(g.w, c, t + 1300); }) && g.disk == before && !g.disk.at("pauses").contains("y") && !g.disk.at("backoff").contains("y"),
            "if one group fails when the passage is submitted, none is opened");
        Check(RejectsWith([&]{ g.request({"x", "y"}, 10, t + 1300); }, "x: Access is already scheduled."), "the same refusal a solo request gets, naming the group");
    }
    // Adding to a running access: only strictly weaker groups, judged against the anchor.
    {
        auto off = BatchGroup("off", 20, 0); off["temporaryPolicy"]["allowed"] = false;
        BatchFixture f({BatchGroup("s", 40, 10), BatchGroup("w1", 20, 0), BatchGroup("same", 40, 10), BatchGroup("lesswait", 40, 5), BatchGroup("morewords", 60, 0),
            BatchGroup("morewait", 20, 20), off, BatchGroup("lesswords", 20, 10), BatchGroup("short", 20, 0, 10)}, t);
        f.open({"s"}, 30, t);
        const int64_t opens = t + 600, until = t + 2400, now = opens + 60;
        Check(!f.group("w1", t + 1).contains("batchAddable") && RejectsWith([&]{ f.add("s", {"w1"}, t + 1); }, "no longer open"), "nothing can be added while the anchor is still waiting");
        const auto addable = [&](const char* id) { return f.group(id, now).at("batchAddable"); };
        Check(addable("w1") == Json{{"ok", true}, {"anchorGroupID", "s"}, {"untilAt", ISOTime(until)}}, "fewer words and a shorter wait: addable until the anchor ends");
        Check(addable("lesswait").at("ok") == true && addable("lesswords").at("ok") == true, "strictly less on one component and equal on the other is weaker");
        Check(addable("same").at("ok") == false && addable("same").at("reason") == "Same requirement as s. Only weaker groups can be added.", "an equal group is not strictly weaker");
        Check(addable("morewords").at("ok") == false && addable("morewords").at("reason") == "Needs a 60-word passage; s took 40.", "a longer passage is not weaker");
        Check(addable("morewait").at("ok") == false && addable("morewait").at("reason") == "Waits 20 min; s waited 10.", "a longer wait is not weaker");
        Check(addable("off").at("ok") == false && addable("off").at("reason") == "Temporary access is off for this group.", "a group with temporary access off is excluded");
        Check(addable("short").at("ok") == true && addable("short").at("untilAt").get<std::string>() == ISOTime(now + 600), "a group's own maximum ends it earlier");
        Check(!f.group("s", now).contains("batchAddable"), "the anchor itself is not offered");
        for (const char* id : {"same", "morewords", "morewait", "off"}) Reject([&]{ f.add("s", {id}, now); }, "a group that is not strictly weaker cannot be added");
        const auto untouched = f.disk;
        Check(RejectsWith([&]{ f.add("s", {"lesswait", "same"}, now); }, "same: Same requirement") && f.disk == untouched, "one refused group refuses the whole add");
        Reject([&]{ f.add("s", {"w1", "w1"}, now); }, "an add names each group once"); Reject([&]{ f.add("s", Json::array(), now); }, "an add names a group");
        Reject([&]{ f.add("s", {"s"}, now); }, "the anchor cannot be added to itself");
        const auto reply = f.add("s", {"w1", "short"}, now);
        Check(Mentions(reply.at("message"), "Added w1 and short"), "the add says what it opened");
        Check(f.disk.at("pauses").at("w1") == Json{{"opensAt", now}, {"until", until}, {"total", 29}, {"grants", 1}, {"added", true}}, "an added group ends with the anchor and is charged the time that was left");
        Check(f.disk.at("pauses").at("short") == Json{{"opensAt", now}, {"until", now + 600}, {"total", 10}, {"grants", 1}, {"added", true}}, "an added group never passes its own maximum");
        Check(f.disk.at("backoff").at("w1") == Json{{"started", now}, {"grants", 1}} && f.disk.at("backoff").at("short") == Json{{"started", now}, {"grants", 1}},
            "an added group records its backoff as a grant of its own");
        const auto& last = f.disk.at("history").back();
        Check(f.disk.at("history").size() == 3 && last.at("groupID") == "short" && last.at("reason") == "unspecified" && last.at("startedAt").get<std::string>() == ISOTime(now)
            && last.at("endsAt").get<std::string>() == ISOTime(now + 600), "an added group gets its own history entry");
        Check(f.group("w1", now).at("status") == "suspended" && f.group("w1", now).at("suspendedUntil").get<std::string>() == ISOTime(until)
            && f.group("w1", until).at("status") == "blocking", "the added group is open until the anchor's end, no longer");
        Check(f.group("w1", now + 60).at("temporaryPassageWords") == 40, "its next passage has grown as after any grant");
        Check(f.w.Snapshot(now, 2, 600).at("accessBatches") == Json::array({{{"anchorGroupID", "s"}, {"untilAt", ISOTime(until)}, {"groupIDs", {"w1", "short"}}}}), "the batch lists what was added");
        // No chaining: an added group is not an anchor, so nothing is judged against it.
        Check(!f.disk.at("batches").contains("w1") && f.group("w1", now).at("batchAddable").at("ok") == false && f.group("w1", now).at("batchAddable").at("reason") == "Already open."
            && f.group("w1", now).at("batchAddable").at("anchorGroupID") == "s" && f.group("lesswords", now).at("batchAddable").at("anchorGroupID") == "s"
            && RejectsWith([&]{ f.add("w1", {"lesswords"}, now); }, "no longer open"), "an added group gives nothing to add against");
        // Extending the anchor later never extends what was added, and never raises what it is judged by.
        f.open({"s"}, 10, now + 120);
        Check(f.disk.at("pauses").at("s").at("until") == until + 600 && f.disk.at("pauses").at("w1").at("until") == until && f.disk.at("batches").at("s").at("words") == 40
            && f.disk.at("batches").at("s").at("added").size() == 2, "extending the anchor leaves added groups and its record as they were");
        // The add-on that ran out is no longer listed.
        Check(f.w.Snapshot(now + 600, 2, 600).at("accessBatches")[0].at("groupIDs") == Json::array({"w1"}), "an ended add-on leaves the list");
        // Ending the anchor early ends what was added to it.
        const auto cancelled = Run(f.w, {{"type", "cancelTemporaryAccess"}, {"groupID", "s"}}, now + 180);
        Check(!f.disk.at("pauses").contains("s") && !f.disk.at("pauses").contains("w1") && !f.disk.contains("batches")
            && Mentions(cancelled.at("message"), "added to it ended too") && !cancelled.at("snapshot").contains("accessBatches")
            && f.group("w1", now + 180).at("status") == "blocking", "ending the anchor early ends the added groups");
        Check(f.disk.at("backoff").at("w1").at("grants") == 1, "ending early gives no backoff back");
    }
    // Ending an added group alone leaves the anchor; a changed or ended anchor takes no more groups.
    {
        BatchFixture f({BatchGroup("s", 40, 0), BatchGroup("w1", 20, 0), BatchGroup("w2", 20, 0)}, t);
        f.open({"s"}, 30, t); f.add("s", {"w1"}, t + 60);
        Run(f.w, {{"type", "cancelTemporaryAccess"}, {"groupID", "w1"}}, t + 120);
        Check(f.disk.at("pauses").contains("s") && f.disk.at("batches").at("s").at("added").empty() && f.group("w2", t + 120).at("batchAddable").at("ok") == true,
            "ending an added group leaves the anchor open");
        Check(f.group("w1", t + 120).at("batchAddable").at("ok") == false && Mentions(f.group("w1", t + 120).at("batchAddable").at("reason"), "Same requirement"),
            "a group whose backoff has grown to the anchor's passage is no longer weaker");
        Check(!f.group("w2", t + 1800).contains("batchAddable") && RejectsWith([&]{ f.add("s", {"w2"}, t + 1800); }, "no longer open"), "nothing can be added once the anchor has ended");
        auto stricter = BatchGroup("s", 60, 0);
        Run(f.w, {{"type", "saveGroup"}, {"group", stricter}}, t + 180);
        Check(f.disk.at("pauses").contains("s") && !f.group("w2", t + 180).contains("batchAddable") && !f.w.Snapshot(t + 180, 2, 600).contains("accessBatches")
            && RejectsWith([&]{ f.add("s", {"w2"}, t + 180); }, "no longer open"), "a change to the anchor's policy ends adding to it");
    }
    // The passage compared is the one the group would need for the time that is left.
    {
        BatchFixture f({BatchGroup("s", 40, 0, 480), BatchGroup("w", 40, 0, 480), BatchGroup("light", 20, 0, 480)}, t);
        f.open({"s"}, 120, t);
        Check(f.disk.at("batches").at("s").at("words") == 80, "a long request records its doubled passage");
        Check(f.group("w", t + 60).at("batchAddable").at("ok") == false && Mentions(f.group("w", t + 60).at("batchAddable").at("reason"), "Same requirement"),
            "with more than an hour left the group needs its own long passage");
        Check(f.group("w", t + 3600).at("batchAddable").at("ok") == true && f.group("light", t + 60).at("batchAddable").at("ok") == true, "with an hour or less left it needs less");
    }
    // A batch's anchor: the other members are not anchors, and the anchor's own wait (not the batch's) is the bar.
    {
        BatchFixture f({BatchGroup("a", 40, 0), BatchGroup("b", 20, 10), BatchGroup("c", 20, 5), BatchGroup("d", 20, 0)}, t);
        f.open({"a", "b"}, 30, t);
        const int64_t now = t + 660;
        Check(f.group("c", now).at("batchAddable") == Json{{"ok", false}, {"reason", "Waits 5 min; a waited 0."}, {"anchorGroupID", "a"}, {"untilAt", ISOTime(t + 2400)}},
            "a wait longer than the anchor's own is not weaker, though the batch waited longer");
        Check(f.group("d", now).at("batchAddable").at("ok") == true && RejectsWith([&]{ f.add("b", {"d"}, now); }, "no longer open"), "only the anchor of a batch takes add-ons");
        // Ending the anchor leaves the groups started with it; they were opened by the challenge itself.
        f.add("a", {"d"}, now);
        Run(f.w, {{"type", "cancelTemporaryAccess"}, {"groupID", "a"}}, now + 60);
        Check(f.disk.at("pauses").contains("b") && !f.disk.at("pauses").contains("d") && !f.disk.at("pauses").contains("a"), "ending the anchor ends add-ons, not co-started groups");
    }
    // An added group that later extends itself with its own challenge still does not become an anchor.
    {
        BatchFixture f({BatchGroup("s", 40, 0), BatchGroup("w1", 30, 0), BatchGroup("w2", 20, 0)}, t);
        f.open({"s"}, 30, t); f.add("s", {"w1"}, t + 60);
        f.open({"w1"}, 10, t + 120);
        Check(f.disk.at("pauses").at("w1").at("until") == t + 1800 + 600 && f.disk.at("pauses").at("w1").at("added") == true && !f.disk.at("batches").contains("w1")
            && f.disk.at("batches").at("s").at("added").empty(), "an add-on extended by its own challenge is on its own, and still no anchor");
        Check(f.group("w2", t + 1900).contains("batchAddable") == false && RejectsWith([&]{ f.add("w1", {"w2"}, t + 1900); }, "no longer open"), "nothing chains from it after the anchor ends");
        Run(f.w, {{"type", "cancelTemporaryAccess"}, {"groupID", "s"}}, t + 180);
        Check(f.disk.at("pauses").contains("w1"), "ending the anchor leaves an access the group extended itself");
        // Once that access is over, a fresh request of its own makes it an anchor like any group.
        f.open({"w1"}, 10, t + 90000);
        Check(f.disk.at("batches").contains("w1") && !f.disk.at("pauses").at("w1").contains("added"), "a later access of its own is an anchor again");
    }
    // A damaged batch record is dropped (nothing can then be added); deleting an anchor ends its add-ons.
    {
        BatchFixture f({BatchGroup("s", 40, 0), BatchGroup("w1", 20, 0)}, t);
        f.open({"s"}, 30, t);
        Json damaged = f.disk; damaged["batches"]["s"]["words"] = "many";
        Workspace w(damaged, [](auto&){});
        Check(!w.Snapshot(t + 60, 2, 600).contains("accessBatches") && !w.Snapshot(t + 60, 2, 600).at("groups")[1].contains("batchAddable"), "a damaged batch record offers nothing");
        auto open = BatchGroup("s", 40, 0); open["changePolicy"] = {{"kind", "none"}, {"words", 20}, {"delayDays", 0}};
        BatchFixture g({open, BatchGroup("w1", 20, 0)}, t);
        g.open({"s"}, 30, t); g.add("s", {"w1"}, t + 60);
        Run(g.w, {{"type", "deleteGroup"}, {"groupID", "s"}}, t + 120);
        Check(!g.disk.at("pauses").contains("w1") && !g.disk.contains("batches"), "deleting the anchor ends what was added to it");
    }
}
int main() {
    try {
        int64_t now = 1000000; Json disk = Workspace::Empty(); bool failSave = false;
        Workspace workspace(disk, [&](const Json& value){ if(failSave) throw std::runtime_error("disk full"); disk = value; });
        auto run = [&](Json command){ if (command.at("type") == "requestTemporaryAccess" && !command.contains("reflection")) command["reflection"] = "Read one intentional article"; if(!command.contains("revision")) command["revision"] = std::to_string(workspace.document().at("revision").get<uint64_t>()); return workspace.Handle(command, now, 2, 600); };
        run({{"type", "saveGroup"}, {"group", Group()}});
        Check(workspace.ActiveApplications(now, 2, 600).empty(), "save must not enable global enforcement");
        run({{"type", "setEnforcement"}, {"enabled", true}});
        Reject([&]{run({{"type", "requestTemporaryAccess"}, {"groupID", "test"}, {"minutes", 10}, {"reason", "conscious"}, {"reflection", "short"}});}, "short reflection rejected before issuing passage");
        Check(workspace.ActiveApplications(now, 2, 600).size() == 1, "enabled scheduled group active");
        auto weaker = Group(); weaker["enabled"] = false;
        Reject([&]{run({{"type","saveGroup"},{"group",weaker}});}, "weakening needs unlock");
        auto stronger = Group(); stronger["temporaryPolicy"]["resetDays"] = 4;
        Check(Workspace::SameOrStricter(Group(), stronger), "longer backoff is stricter");
        stronger["temporaryPolicy"]["resetDays"] = 1;
        Check(!Workspace::SameOrStricter(Group(), stronger), "shorter backoff weakens");
        auto noBackoff = Group(); noBackoff["temporaryPolicy"]["resetDays"] = nullptr;
        Check(Workspace::SameOrStricter(noBackoff, Group()), "enabling backoff needs no unlock");
        auto allowed = Group(); allowed["schedule"]["mode"] = "allow";
        Check(!Workspace::SameOrStricter(Group(), allowed), "inverting windows weakens");
        auto overnight = Group(); overnight["schedule"]["slots"] = {{{"id","x"},{"weekdays",{1}},{"startMinutes",1380},{"endMinutes",60}}};
        Check(Workspace::Scheduled(overnight, 1, 1400) && Workspace::Scheduled(overnight,2,30) && !Workspace::Scheduled(overnight,2,61), "overnight Sunday to Monday");
        auto challenge = run({{"type","requestTemporaryAccess"},{"groupID","test"},{"minutes",10},{"reason","conscious"}}).at("challenge");
        Reject([&]{run({{"type","submitChallenge"},{"challengeID",challenge.at("id")},{"typed","wrong"}});}, "wrong passage rejected");
        Check(workspace.ActiveApplications(now,2,600).size()==1, "request alone cannot grant");
        now += 29 * 60;
        run({{"type","submitChallenge"},{"challengeID",challenge.at("id")},{"typed",challenge.at("passage")}});
        Check(workspace.ActiveApplications(now,2,600).empty(), "successful temporary pause excludes group");
        Check(workspace.Snapshot(now,2,600).at("groups")[0].at("status") == "suspended", "pause displayed");
        Check(workspace.Snapshot(now,2,600).at("groups")[0].at("temporaryPassageWords") == 40,
              "snapshot shows escalated next passage rather than twenty-word base");
        Check(disk.at("history").size()==1 && disk.at("backoff").at("test").at("grants")==1, "history durable after grant");
        Reject([&]{run({{"type","submitChallenge"},{"challengeID",challenge.at("id")},{"typed",challenge.at("passage")}});}, "replay rejected");
        Reject([&]{run({{"type","requestTemporaryAccess"},{"groupID","test"},{"minutes",60},{"reason","edulgence"}});}, "cumulative maximum pre-checked before issuing passage");
        auto expiring = run({{"type","requestTemporaryAccess"},{"groupID","test"},{"minutes",30},{"reason","edulgence"}}).at("challenge");
        now += 601;
        Check(workspace.ActiveApplications(now,2,600).size()==1, "pause expires without renderer");
        now += 1200;
        Check(RejectsChallengeEnded([&]{run({{"type","submitChallenge"},{"challengeID",expiring.at("id")},{"typed",expiring.at("passage")}});}), "expired passage rejected with challengeEnded");
        auto unlock = run({{"type","requestGroupUnlock"},{"groupID","test"}}).at("challenge");
        run({{"type","submitChallenge"},{"challengeID",unlock.at("id")},{"typed",unlock.at("passage")}});
        Check(workspace.Snapshot(now,2,600).at("groups")[0].at("canEdit")==true, "passage unlock opens window");
        failSave = true;
        auto revision = workspace.document().at("revision");
        Reject([&]{run({{"type","saveGroup"},{"group",weaker}});}, "disk failure propagated");
        Check(workspace.document().at("revision")==revision && workspace.ActiveApplications(now,2,600).size()==1, "failed commit retains enforcement");
        failSave = false;
        Reject([&]{run({{"type","saveGroup"},{"revision","1"},{"group",weaker}});}, "stale write rejected");
        auto domains = Group(); domains["domains"] = {"example.com"};
        Reject([&]{run({{"type","saveGroup"},{"group",domains}});}, "unsupported website not falsely saved");
        auto protectedApp = Group(); protectedApp["applications"] = {"C:\\Windows\\System32\\svchost.exe"};
        Reject([&]{run({{"type","saveGroup"},{"group",protectedApp}});}, "network system process protected");
        auto other = Group(); other["id"] = "other"; run({{"type","saveGroup"},{"group",other}});
        other["enabled"] = false;
        Reject([&]{run({{"type","saveGroup"},{"group",other}});}, "one group unlock cannot weaken another");
        auto disable = run({{"type","setEnforcement"},{"enabled",false}}).at("challenge");
        Check(workspace.document().at("enabled")==true, "disable request retains blocks");
        run({{"type","submitChallenge"},{"challengeID",disable.at("id")},{"typed",disable.at("passage")}});
        Check(workspace.ActiveApplications(now,2,600).empty(), "verified emergency disable works");
        Workspace restored(disk, [](auto&){});
        Check(restored.document().at("groups").size()==2 && restored.document().at("history").size()==2, "restart restores config and history, including the disable");
        WaitTests();
        DepthTests();
        HistoryTests();
        DisableTests();
        ContractTests();
        CheckpointTests();
        LongDurationTests();
        HardeningTests();
        HallPassTests();
        PeekTests();
        BonusPeekTests();
        PeekAmnestyTests();
        PeekIntervalCorrectionTests();
        PeekDowntimeTests();
        BatchAccessTests();
        std::cout << checks << " workspace checks passed\n";
    } catch (const std::exception& e) { std::cerr << e.what() << '\n'; return 1; }
}
