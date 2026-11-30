#pragma once
#include <windows.h>
#include "../core/Workspace.h"
#include <filesystem>
#include <functional>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>
inline constexpr wchar_t HoldfastWorkspacePipe[] = L"\\\\.\\pipe\\Holdfast.Workspace.v1";
class WorkspaceService {
public:
    using Log = std::function<void(const wchar_t* event, unsigned long code)>;
    // Never throws for a damaged saved workspace: it falls back to the last good
    // copy (workspace.json.bak) or, failing that, answers every request with an error.
    WorkspaceService(std::filesystem::path directory, HANDLE stop, std::function<bool(const std::vector<std::u16string>&)> validate, Log log);
    ~WorkspaceService();
    std::vector<std::u16string> ActivePaths();
    // `unresolved`: active paths left unenforced because they no longer resolve.
    void Acknowledge(bool success, size_t filterCount, DWORD error, const std::vector<std::u16string>& unresolved);
private:
    std::unique_ptr<holdfast::Workspace> workspace_;
    std::filesystem::path directory_;
    HANDLE stop_;
    std::thread server_;
    std::mutex mutex_;
    uint64_t acknowledgedRevision_ = 0;
    uint64_t plannedRevision_ = 0;
    DWORD error_ = ERROR_SUCCESS;
    size_t filters_ = 0;
    std::function<bool(const std::vector<std::u16string>&)> validate_;
    Log log_;
    std::string loadProblem_;            // Set when the saved workspace could not be loaded as-is.
    std::set<std::string> unresolved_;   // UTF-8, ASCII-lowercased like the workspace's active paths.
    void Serve();
    holdfast::Json Handle(const holdfast::Json& request);
    void Save(const holdfast::Json& document);
};
