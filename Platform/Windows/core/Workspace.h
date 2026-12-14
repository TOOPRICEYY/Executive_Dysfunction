#pragma once
#include <nlohmann/json.hpp>
#include <functional>
#include <stdexcept>
#include <string>
#include <vector>

namespace holdfast {
using Json = nlohmann::json;
// Thrown by submitChallenge when the passage can no longer be used (expired,
// consumed, invalidated by a saved change, or no longer satisfies current policy).
class ChallengeEndedError : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};
// All times supplied by the trusted host. Renderer values never authorize a grant.
class Workspace {
public:
    using Save = std::function<void(const Json&)>;
    Workspace(Json document, Save save);
    static Json Empty();
    Json Handle(const Json& command, int64_t now, int weekday, int minute);
    Json Snapshot(int64_t now, int weekday, int minute) const;
    std::vector<std::string> ActiveApplications(int64_t now, int weekday, int minute) const;
    const Json& document() const { return document_; }
    static bool Scheduled(const Json& group, int weekday, int minute);
    static bool SameOrStricter(const Json& oldGroup, const Json& newGroup);
private:
    Json document_;
    Json challenges_ = Json::object();
    Save save_;
    // `now` lets the commit tidy device-local hall-pass state (lapsed uses, an ended pass, a raise now in force).
    void Commit(Json next, int64_t now);
    Json Challenge(const Json& command, int words, int64_t now, const std::string& title, const std::string& detail = {});
    Json ApplyChallenge(const Json& command, int64_t now);
    const Json& Group(const std::string& id) const;
    bool Unlocked(const Json& group, int64_t now) const;
    // Words a request of `minutes` needs now: the one-hour passage, doubled for requests longer than an hour.
    int PassageWords(const Json& group, int64_t now, int minutes = 60) const;
};
std::string ISOTime(int64_t seconds);
std::string NewIdentifier();
// Deepest container nesting accepted from a pipe request or the saved file.
// Copying or dumping a json value recurses, so unbounded nesting could
// overflow the service thread's stack; real documents nest about 7 deep.
inline constexpr int MaxJsonDepth = 16;
// Parses [begin, end) and throws if the input is invalid or nests deeper than MaxJsonDepth.
Json ParseBounded(const char* begin, const char* end);
}
