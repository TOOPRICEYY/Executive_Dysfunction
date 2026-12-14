#include "WorkspaceService.h"
#include <sddl.h>
#include <algorithm>
#include <cctype>
#include <codecvt>
#include <fstream>
#include <iterator>
#include <locale>
#include <ctime>
#include <stdexcept>

namespace {
using holdfast::Json;
constexpr size_t kWorkspaceLimit = 4 * 1024 * 1024;
struct Time { int64_t now; int day; int minute; };
Time Clock() {
    // A backwards clock change cannot prolong temporary grants in this process.
    static const int64_t started = static_cast<int64_t>(std::time(nullptr));
    static const ULONGLONG tick = GetTickCount64();
    const auto now = std::max<int64_t>(std::time(nullptr), started + (GetTickCount64() - tick) / 1000);
    const std::time_t date = now; std::tm local{}; localtime_s(&local, &date);
    return {now, local.tm_wday + 1, local.tm_hour * 60 + local.tm_min};
}
std::string Folded(std::string value) { for (auto& c : value) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c))); return value; }
bool Redirected(const std::filesystem::path& path) {
    const auto attributes = GetFileAttributesW(path.c_str());
    return attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_REPARSE_POINT);
}
Json ReadWorkspace(const std::filesystem::path& path) {
    if (Redirected(path)) throw std::runtime_error("Refusing a redirected workspace file");
    if (std::filesystem::file_size(path) > kWorkspaceLimit) throw std::runtime_error("Workspace exceeds safety limit");
    std::ifstream input(path, std::ios::binary);
    if (!input) throw std::runtime_error("Cannot open the saved workspace");
    const std::string text((std::istreambuf_iterator<char>(input)), std::istreambuf_iterator<char>());
    // Bounded nesting: copying or dumping a deeper document could overflow the stack.
    return holdfast::ParseBounded(text.data(), text.data() + text.size());
}
void WriteAtomically(const std::filesystem::path& target, const std::filesystem::path& temporary, const std::string& data) {
    // The installer protects this directory. Refuse reparse points at both leaf paths.
    if (Redirected(target) || Redirected(temporary)) throw std::runtime_error("Refusing a redirected workspace file");
    HANDLE file = CreateFileW(temporary.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) throw std::runtime_error("Cannot create workspace transaction");
    DWORD written = 0;
    const bool saved = WriteFile(file, data.data(), static_cast<DWORD>(data.size()), &written, nullptr) && written == data.size() && FlushFileBuffers(file);
    CloseHandle(file);
    if (!saved || !MoveFileExW(temporary.c_str(), target.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) throw std::runtime_error("Cannot commit workspace; existing settings retained");
}
bool WaitIO(HANDLE pipe, OVERLAPPED& operation, HANDLE stop, DWORD timeout, DWORD& bytes) {
    HANDLE events[]{stop, operation.hEvent};
    const auto wait = WaitForMultipleObjects(2, events, FALSE, timeout);
    if (wait != WAIT_OBJECT_0 + 1) { CancelIoEx(pipe, &operation); WaitForSingleObject(operation.hEvent, INFINITE); return false; }
    return GetOverlappedResult(pipe, &operation, &bytes, FALSE) != FALSE;
}
bool Transfer(HANDLE pipe, void* buffer, DWORD length, bool write, HANDLE stop, DWORD& transferred) {
    OVERLAPPED operation{}; operation.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!operation.hEvent) return false;
    const auto result = write ? WriteFile(pipe, buffer, length, &transferred, &operation) : ReadFile(pipe, buffer, length, &transferred, &operation);
    const bool success = result || (GetLastError() == ERROR_IO_PENDING && WaitIO(pipe, operation, stop, 5000, transferred));
    CloseHandle(operation.hEvent); return success;
}
}
WorkspaceService::WorkspaceService(std::filesystem::path directory, HANDLE stop, std::function<bool(const std::vector<std::u16string>&)> validate, Log log)
    : directory_(std::move(directory)), stop_(stop), validate_(std::move(validate)), log_(std::move(log)) {
    const auto path = directory_ / L"workspace.json", backup = directory_ / L"workspace.json.bak";
    const auto save = [this](const Json& value){ Save(value); };
    try {
        if (std::filesystem::exists(path)) workspace_ = std::make_unique<holdfast::Workspace>(ReadWorkspace(path), save);
        else if (!std::filesystem::exists(backup)) workspace_ = std::make_unique<holdfast::Workspace>(holdfast::Workspace::Empty(), save);
        // A missing file with a backup present is treated as damage, never as a fresh start.
    } catch (const std::exception&) { workspace_.reset(); }
    if (!workspace_) {
        // A damaged file must not silently become an empty, unlocked workspace.
        try {
            if (std::filesystem::exists(backup)) workspace_ = std::make_unique<holdfast::Workspace>(ReadWorkspace(backup), save);
        } catch (const std::exception&) { workspace_.reset(); }
        if (workspace_) {
            loadProblem_ = "The saved workspace could not be read, so the service restored its last good copy. Check that recent changes are still there.";
            if (log_) log_(L"workspace-restored-from-backup", 0);
        } else {
            loadProblem_ = "The saved workspace and its backup could not be read. Saved groups are not being enforced and no change can be saved "
                "until an administrator repairs workspace.json in %ProgramData%\\Holdfast.";
            if (log_) log_(L"workspace-load-failed", 0);
        }
    }
    server_ = std::thread([this]{ Serve(); });
}
WorkspaceService::~WorkspaceService() { if (server_.joinable()) server_.join(); }
void WorkspaceService::Save(const Json& document) {
    const auto data = document.dump();
    if (data.size() > kWorkspaceLimit) throw std::runtime_error("Workspace is full; no changes saved");
    WriteAtomically(directory_ / L"workspace.json", directory_ / L"workspace.new", data);
    // The last good copy a damaged workspace.json falls back to. Best effort: the commit above already succeeded.
    try { WriteAtomically(directory_ / L"workspace.json.bak", directory_ / L"workspace.bak.new", data); }
    catch (const std::exception&) { if (log_) log_(L"workspace-backup-failed", GetLastError()); }
}
std::vector<std::u16string> WorkspaceService::ActivePaths() {
    std::lock_guard lock(mutex_); const auto time = Clock();
    if (!workspace_) return {};
    plannedRevision_ = workspace_->document().at("revision").get<uint64_t>();
    std::vector<std::u16string> result; std::wstring_convert<std::codecvt_utf8_utf16<char16_t>, char16_t> codec;
    for (const auto& path : workspace_->ActiveApplications(time.now, time.day, time.minute)) result.push_back(codec.from_bytes(path));
    return result;
}
void WorkspaceService::Acknowledge(bool success, size_t filters, DWORD error, const std::vector<std::u16string>& unresolved) {
    std::lock_guard lock(mutex_);
    acknowledgedRevision_ = success ? plannedRevision_ : 0;
    filters_ = filters; error_ = error;
    unresolved_.clear();
    std::wstring_convert<std::codecvt_utf8_utf16<char16_t>, char16_t> codec;
    for (const auto& path : unresolved) {
        try { unresolved_.insert(Folded(codec.to_bytes(path))); } catch (const std::exception&) { /* not a workspace path */ }
    }
}
Json WorkspaceService::Handle(const Json& request) {
    std::lock_guard lock(mutex_); const auto time = Clock();
    const bool named = request.is_object() && request.contains("id") && request.at("id").is_string();
    Json reply{{"version", 1}, {"id", named ? request.at("id") : Json("")}, {"ok", false}};
    try {
        if (!workspace_) throw std::runtime_error(loadProblem_);
        if (request.at("version") != 1 || !named || request.at("id").get<std::string>().size() != 36) throw std::runtime_error("Invalid protocol request");
        if (request.at("command").at("type") == "saveGroup") {
            const auto& group = request.at("command").at("group");
            // Existing paths on a saved group may belong to an uninstalled app; do not
            // let a missing legacy path prevent stricter edits on a locked group.
            std::set<std::string> existingPaths;
            if (group.is_object() && group.contains("id") && group.at("id").is_string()) {
                const auto groupId = group.at("id").get<std::string>();
                for (const auto& saved : workspace_->document().at("groups")) {
                    if (saved.at("id") == groupId) {
                        for (const auto& app : saved.at("applications")) existingPaths.insert(Folded(app.get<std::string>()));
                        break;
                    }
                }
            }
            std::wstring_convert<std::codecvt_utf8_utf16<char16_t>, char16_t> codec;
            std::vector<std::u16string> newPaths;
            for (const auto& path : group.at("applications")) {
                const auto raw = path.get<std::string>();
                if (!existingPaths.contains(Folded(raw))) newPaths.push_back(codec.from_bytes(raw));
            }
            if (!newPaths.empty() && !validate_(newPaths)) throw std::runtime_error("One of these application files is missing, protected, or redirected. Choose the installed executable again.");
        }
        auto result = workspace_->Handle(request.at("command"), time.now, time.day, time.minute);
        if (result.contains("snapshot")) {
            auto& snapshot = result["snapshot"];
            const bool acknowledged = acknowledgedRevision_ == workspace_->document().at("revision").get<uint64_t>();
            const std::string detail = "Selected application networking only. Websites and all-device sync are not connected on Windows. Active WFP filters: " + std::to_string(filters_) + ".";
            snapshot["enforcement"] = {{"state", error_ != 0 ? "error" : !acknowledged ? "unknown" : filters_ > 0 ? "active" : "disabled"},
                {"title", error_ != 0 ? "Application filters need attention" : !acknowledged ? "Applying changes" : filters_ > 0 ? "Application networking blocked" : "Application filters idle"},
                {"detail", loadProblem_.empty() ? detail : loadProblem_ + " " + detail}};
            // A schedule is only shown as blocking while filters are confirmed in place.
            const bool unconfirmed = !acknowledged || error_ != 0;
            if (unconfirmed || filters_ == 0) for (auto& group : snapshot["groups"]) if (group["status"] == "blocking") {
                group["status"] = "unsupported";
                group["detail"] = unconfirmed ? "Waiting for a successful filter acknowledgement; blocking is not confirmed."
                    : "No application filters are active, so this group is not blocking right now.";
                group.erase("now");
            }
            // An application that no longer resolves is not filtered; only its groups say so.
            if (!unresolved_.empty()) for (auto& group : snapshot["groups"]) if (group["status"] == "blocking") {
                bool missing = false;
                for (const auto& path : group["applications"]) missing = missing || unresolved_.contains(Folded(path.get<std::string>()));
                if (missing) {
                    group["status"] = "unsupported";
                    group["detail"] = "An application in this group is no longer at its saved path, so it is not blocked; the group's other applications still are. Choose the installed executable again.";
                    group.erase("now");
                }
            }
        }
        reply["ok"] = true; reply["result"] = result;
    } catch (const holdfast::ChallengeEndedError& error) {
        reply["error"] = error.what();
        reply["challengeEnded"] = true;
    } catch (const nlohmann::json::exception&) {
        reply["error"] = "Invalid protocol request.";
    } catch (const std::exception& error) {
        reply["error"] = error.what();
    }
    return reply;
}
void WorkspaceService::Serve() {
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(L"D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;IU)", SDDL_REVISION_1, &descriptor, nullptr)) {
        if (log_) log_(L"workspace-pipe-security-failed", GetLastError());
        return;
    }
    SECURITY_ATTRIBUTES security{sizeof(security), descriptor, FALSE};
    HANDLE connectEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!connectEvent) {
        if (log_) log_(L"workspace-pipe-event-failed", GetLastError());
        LocalFree(descriptor);
        return;
    }
    // Keep a single persistent pipe handle across DisconnectNamedPipe -> ConnectNamedPipe
    // so there is no destroy/recreate race or pipe-squatting window between requests.
    HANDLE pipe = INVALID_HANDLE_VALUE;
    DWORD retry = 1000;
    while (WaitForSingleObject(stop_, 0) == WAIT_TIMEOUT) {
        if (pipe == INVALID_HANDLE_VALUE) {
            pipe = CreateNamedPipeW(HoldfastWorkspacePipe, PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
                PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 4 * 1024 * 1024, 512 * 1024, 5000, &security);
            if (pipe == INVALID_HANDLE_VALUE) {
                // FIRST_PIPE_INSTANCE refuses a name another process already holds. Keep
                // trying with backoff rather than leaving the interface disconnected for good.
                const DWORD error = GetLastError();
                if (log_ && retry == 1000) log_(L"workspace-pipe-create-failed", error);
                if (WaitForSingleObject(stop_, retry) != WAIT_TIMEOUT) break;
                retry = std::min<DWORD>(retry * 2, 60000);
                continue;
            }
            retry = 1000;
        }
        ResetEvent(connectEvent);
        OVERLAPPED connect{}; connect.hEvent = connectEvent;
        DWORD unused = 0;
        bool connected = ConnectNamedPipe(pipe, &connect) != FALSE;
        if (!connected) {
            const DWORD error = GetLastError();
            if (error == ERROR_PIPE_CONNECTED) {
                connected = true;
            } else if (error == ERROR_IO_PENDING) {
                connected = WaitIO(pipe, connect, stop_, INFINITE, unused);
            } else if (error == ERROR_NO_DATA) {
                DisconnectNamedPipe(pipe);
                continue;
            } else {
                if (log_) log_(L"workspace-pipe-connect-failed", error);
                CloseHandle(pipe);
                pipe = INVALID_HANDLE_VALUE;
                continue;
            }
        }
        if (connected) {
            std::string input(512 * 1024, '\0'); DWORD bytes = 0;
            if (Transfer(pipe, input.data(), static_cast<DWORD>(input.size()), false, stop_, bytes)) {
                try {
                    // Bounded nesting: an over-deep request is refused before anything copies or dumps it.
                    auto response = Handle(holdfast::ParseBounded(input.data(), input.data() + bytes)).dump();
                    if (response.size() <= 4 * 1024 * 1024 && Transfer(pipe, response.data(), static_cast<DWORD>(response.size()), true, stop_, bytes)) {
                        // DisconnectNamedPipe discards unread outgoing bytes,
                        // even after an overlapped WriteFile completes. A bounded
                        // receipt avoids both lost replies and an unbounded
                        // FlushFileBuffers against a stalled client.
                        char receipt = 0;
                        Transfer(pipe, &receipt, 1, false, stop_, bytes);
                    }
                } catch (...) { /* malformed request: no state changes, disconnect */ }
            }
            if (!DisconnectNamedPipe(pipe)) {
                if (log_) log_(L"workspace-pipe-disconnect-failed", GetLastError());
                CloseHandle(pipe);
                pipe = INVALID_HANDLE_VALUE;
            }
        }
    }
    if (pipe != INVALID_HANDLE_VALUE) {
        DisconnectNamedPipe(pipe);
        CloseHandle(pipe);
    }
    CloseHandle(connectEvent);
    LocalFree(descriptor);
}
