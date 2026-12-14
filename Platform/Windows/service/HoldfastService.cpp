#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <winsvc.h>
#include <objbase.h>
#include <shlobj.h>
#include <strsafe.h>
#include <cstdarg>
#include <cwchar>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <set>
#include <string>
#include <chrono>
#include <memory>
#include <vector>
#include <algorithm>
#include "../core/Policy.h"
#include "../include/guard_protocol.h"
#include "WfpNetworkEnforcer.h"
#ifdef HOLDFAST_WORKSPACE
#include "WorkspaceService.h"
#endif

namespace {
constexpr wchar_t kServiceName[] = L"HoldfastEnforcement";
constexpr wchar_t kRegistryPath[] = L"SOFTWARE\\Holdfast";
constexpr wchar_t kRevisionValue[] = L"AcceptedPolicyRevision";
SERVICE_STATUS_HANDLE gStatusHandle = nullptr;
HANDLE gStopEvent = nullptr;
ULONGLONG gLastFailureLogTick = 0;

std::filesystem::path PolicyPath();

void AppendDiagnostic(const wchar_t* format, ...) {
    static std::mutex logMutex;
    std::lock_guard lock(logMutex);
    const auto policyPath = PolicyPath();
    if (policyPath.empty()) return;
    const auto directory = policyPath.parent_path();
    const auto current = directory / L"enforcement.log";
    const auto previous = directory / L"enforcement.previous.log";
    HANDLE file = ::CreateFileW(
        current.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;

    LARGE_INTEGER size{};
    bool needsBom = ::GetFileSizeEx(file, &size) && size.QuadPart == 0;
    if (size.QuadPart >= 1024 * 1024) {
        ::CloseHandle(file);
        ::MoveFileExW(current.c_str(), previous.c_str(), MOVEFILE_REPLACE_EXISTING);
        file = ::CreateFileW(
            current.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (file == INVALID_HANDLE_VALUE) return;
        needsBom = true;
    }

    DWORD written = 0;
    if (needsBom) {
        const wchar_t bom = 0xFEFF;
        ::WriteFile(file, &bom, sizeof(bom), &written, nullptr);
    }

    SYSTEMTIME now{};
    ::GetSystemTime(&now);
    wchar_t message[1024]{};
    int prefix = ::StringCchPrintfW(
        message, ARRAYSIZE(message), L"%04u-%02u-%02uT%02u:%02u:%02u.%03uZ ",
        now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond, now.wMilliseconds
    ) == S_OK ? static_cast<int>(::wcslen(message)) : 0;
    va_list arguments;
    va_start(arguments, format);
    ::StringCchVPrintfW(message + prefix, ARRAYSIZE(message) - prefix, format, arguments);
    va_end(arguments);
    ::StringCchCatW(message, ARRAYSIZE(message), L"\r\n");
    ::WriteFile(file, message, static_cast<DWORD>(::wcslen(message) * sizeof(wchar_t)), &written, nullptr);
    ::CloseHandle(file);
}

bool ShouldLogFailure() {
    const ULONGLONG now = ::GetTickCount64();
    if (gLastFailureLogTick != 0 && now - gLastFailureLogTick < 60'000) return false;
    gLastFailureLogTick = now;
    return true;
}

void SetState(DWORD state, DWORD error = NO_ERROR) {
    SERVICE_STATUS status{};
    status.dwServiceType = SERVICE_WIN32_OWN_PROCESS;
    status.dwCurrentState = state;
    status.dwWin32ExitCode = error;
    status.dwControlsAccepted = state == SERVICE_RUNNING ? SERVICE_ACCEPT_STOP : 0;
    ::SetServiceStatus(gStatusHandle, &status);
}

std::filesystem::path PolicyPath() {
    PWSTR folder = nullptr;
    if (FAILED(::SHGetKnownFolderPath(FOLDERID_ProgramData, KF_FLAG_DEFAULT, nullptr, &folder)) || !folder) return {};
    std::filesystem::path result(folder);
    ::CoTaskMemFree(folder);
    return result / L"Holdfast" / L"policy.bin";
}

bool LoadPolicy(ED_GUARD_POLICY& policy) {
    // This development protocol is authored by the elevated local control
    // tool. Its trust boundary is the installer-protected directory ACL, NOT
    // the Apple JSON/HMAC format. No cloud input is accepted by this service.
    // Readers must share delete access so an atomic policy replacement is not
    // intermittently rejected while the service samples the previous file.
    HANDLE file = ::CreateFileW(PolicyPath().c_str(), GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    LARGE_INTEGER size{};
    DWORD read = 0;
    const bool valid = ::GetFileSizeEx(file, &size) && size.QuadPart == sizeof(policy) &&
        ::ReadFile(file, &policy, static_cast<DWORD>(sizeof(policy)), &read, nullptr) && read == sizeof(policy);
    ::CloseHandle(file);
    return valid;
}

uint64_t Now() {
    return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::seconds>(
        std::chrono::system_clock::now().time_since_epoch()).count());
}

void WriteStatus(const char* phase, const holdfast::PolicyState& state, size_t paths, DWORD error, bool force = false) {
    const auto policyPath = PolicyPath();
    if (policyPath.empty()) return;
    static std::string lastSignature;
    static ULONGLONG lastWriteTick = 0;
    const std::string signature = std::string(phase) + "|" + std::to_string(state.revision()) + "|"
        + std::to_string(state.deadline()) + "|" + std::to_string(paths) + "|" + std::to_string(error);
    const ULONGLONG tick = ::GetTickCount64();
    // Skip redundant 1-second rewrites when status is unchanged, while still refreshing
    // the heartbeat well within the UI's 10-second freshness window.
    if (!force && signature == lastSignature && lastWriteTick != 0 && tick - lastWriteTick < 5000) return;

    const auto directory = policyPath.parent_path();
    const auto target = directory / L"status.json";
    const auto temporary = directory / L"status.tmp";
    std::ofstream out(temporary, std::ios::binary | std::ios::trunc);
    out << "{\"schemaVersion\":1,\"capability\":\"application-network-only\",\"phase\":\"" << phase
        << "\",\"updatedAtUnixSeconds\":" << Now() << ",\"revision\":" << state.revision()
        << ",\"validUntilUnixSeconds\":" << state.deadline() << ",\"applications\":" << paths
        << ",\"filters\":" << paths * 2 << ",\"errorCode\":" << error << "}\n";
    out.close();
    if (out && ::MoveFileExW(temporary.c_str(), target.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        lastSignature = signature;
        lastWriteTick = tick;
    }
}

bool SafeResolvedPath(const std::u16string& path) {
    wchar_t windows[MAX_PATH]{};
    if (!::GetWindowsDirectoryW(windows, ARRAYSIZE(windows))) return false;
    std::wstring protectedRoot(windows);
    protectedRoot += L"\\";
    const std::wstring native(path.begin(), path.end());
    HANDLE file = ::CreateFileW(native.c_str(), FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    // Heap buffer: this also runs on the workspace pipe thread.
    std::vector<wchar_t> resolved(32768);
    const DWORD count = ::GetFinalPathNameByHandleW(file, resolved.data(), static_cast<DWORD>(resolved.size()), FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    ::CloseHandle(file);
    if (!count || count >= resolved.size()) return false;
    std::wstring canonical(resolved.data());
    if (canonical.starts_with(L"\\\\?\\")) canonical.erase(0, 4);
    // Refuse aliases/junctions and system images; the file WFP resolves must
    // be precisely the path the administrator reviewed.
    return _wcsicmp(canonical.c_str(), native.c_str()) == 0 &&
        _wcsnicmp(canonical.c_str(), protectedRoot.c_str(), protectedRoot.size()) != 0;
}

bool SafeResolvedPaths(const std::vector<std::u16string>& paths) {
    return std::all_of(paths.begin(), paths.end(), SafeResolvedPath);
}

bool ReadAcceptedRevision(uint64_t& value) {
    value = 0;
    DWORD bytes = sizeof(value);
    const LSTATUS status = ::RegGetValueW(
        HKEY_LOCAL_MACHINE, kRegistryPath, kRevisionValue,
        RRF_RT_REG_QWORD, nullptr, &value, &bytes);
    return status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND || status == ERROR_PATH_NOT_FOUND;
}

bool SaveAcceptedRevision(unsigned long long value) {
    HKEY key = nullptr;
    DWORD disposition = 0;
    LSTATUS status = ::RegCreateKeyExW(
        HKEY_LOCAL_MACHINE, kRegistryPath, 0, nullptr, 0,
        KEY_SET_VALUE, nullptr, &key, &disposition);
    if (status != ERROR_SUCCESS) return false;
    status = ::RegSetValueExW(
        key, kRevisionValue, 0, REG_QWORD,
        reinterpret_cast<const BYTE*>(&value), sizeof(value));
    ::RegCloseKey(key);
    return status == ERROR_SUCCESS;
}

DWORD WINAPI ControlHandler(DWORD control, DWORD, void*, void*) {
    if (control == SERVICE_CONTROL_STOP) {
        SetState(SERVICE_STOP_PENDING);
        ::SetEvent(gStopEvent);
    }
    return NO_ERROR;
}

void WINAPI ServiceMain(DWORD, wchar_t**) {
    gStatusHandle = ::RegisterServiceCtrlHandlerExW(kServiceName, ControlHandler, nullptr);
    if (!gStatusHandle) return;
    gStopEvent = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!gStopEvent) { SetState(SERVICE_STOPPED, ::GetLastError()); return; }
    const auto policyPath = PolicyPath();
    if (policyPath.empty()) {
        ::CloseHandle(gStopEvent);
        SetState(SERVICE_STOPPED, ERROR_PATH_NOT_FOUND);
        return;
    }
    SetState(SERVICE_RUNNING);
    AppendDiagnostic(L"event=service-start");

    auto state = std::make_unique<holdfast::PolicyState>();
    auto policy = std::make_unique<ED_GUARD_POLICY>();
    auto enforcer = std::make_unique<WfpNetworkEnforcer>();
    std::vector<std::u16string> applied;
    uint64_t acceptedRevision = 0;
    if (!ReadAcceptedRevision(acceptedRevision)) {
        AppendDiagnostic(L"event=revision-barrier-unreadable");
        WriteStatus("error", *state, 0, ERROR_INVALID_DATA, true);
        ::CloseHandle(gStopEvent);
        SetState(SERVICE_STOPPED, ERROR_INVALID_DATA);
        return;
    }
    bool reconciled = false;
    std::vector<std::u16string> planned;    // The desired set `applied` was built from.
    std::vector<std::u16string> unresolved; // Desired paths left out because they no longer resolve.
    DWORD lastError = ERROR_SUCCESS;
    uint64_t healthTick = 0;
#ifdef HOLDFAST_WORKSPACE
    std::unique_ptr<WorkspaceService> workspace;
    try {
        workspace = std::make_unique<WorkspaceService>(policyPath.parent_path(), gStopEvent, SafeResolvedPaths,
            [](const wchar_t* event, unsigned long code) { AppendDiagnostic(L"event=%ls error=%lu", event, code); });
    }
    catch (...) { AppendDiagnostic(L"event=workspace-load-failed"); }
#endif
    while (::WaitForSingleObject(gStopEvent, 1000) == WAIT_TIMEOUT) {
        const auto now = Now();
        if (LoadPolicy(*policy)) {
            auto validation = holdfast::ValidatePolicy(*policy, sizeof(*policy), now, acceptedRevision);
            if (validation.valid && (policy->revision == acceptedRevision || SaveAcceptedRevision(policy->revision))) {
                state->Accept(*policy, sizeof(*policy), now);
                acceptedRevision = policy->revision;
            } else if (ShouldLogFailure()) {
                AppendDiagnostic(L"event=policy-rejected revision=%llu acceptedRevision=%llu", policy->revision, acceptedRevision);
            }
        }
        auto desired = state->ActivePaths(now);
#ifdef HOLDFAST_WORKSPACE
        if (workspace) {
            const auto groups = workspace->ActivePaths();
            desired.insert(desired.end(), groups.begin(), groups.end());
            std::sort(desired.begin(), desired.end());
            desired.erase(std::unique(desired.begin(), desired.end()), desired.end());
        }
#endif
        if (::GetTickCount64() - healthTick >= 5000) {
            healthTick = ::GetTickCount64();
            if (reconciled && !applied.empty() && !enforcer->Healthy()) reconciled = false;
            if (!unresolved.empty()) planned.clear(); // Re-check: a missing application may be back.
        }
        if (!reconciled || desired != planned) {
            // A path that no longer resolves (or now resolves elsewhere) is left out
            // and reported; every other application stays blocked. Never fail open.
            std::vector<std::u16string> skipped;
            const auto enforceable = holdfast::ResolvablePaths(desired, SafeResolvedPath, skipped);
            if (skipped != unresolved && !skipped.empty()) AppendDiagnostic(
                L"event=unresolved-paths count=%lu", static_cast<unsigned long>(skipped.size()));
            unresolved = std::move(skipped);
            if (reconciled && enforceable == applied) {
                planned = desired; // Nothing to rebuild.
            } else {
                const auto result = enforcer->Replace(enforceable);
                if (!result.failedPaths.empty()) {
                    unresolved.insert(unresolved.end(), result.failedPaths.begin(), result.failedPaths.end());
                    AppendDiagnostic(L"event=wfp-path-failed count=%lu", static_cast<unsigned long>(result.failedPaths.size()));
                }
                lastError = result.errorCode;
                reconciled = result.success;
                if (result.success) {
                    if (result.failedPaths.empty()) {
                        applied = enforceable;
                    } else {
                        std::set<std::u16string> failed(result.failedPaths.begin(), result.failedPaths.end());
                        applied.clear();
                        for (const auto& path : enforceable) if (!failed.contains(path)) applied.push_back(path);
                    }
                    planned = desired;
                } else {
                    if (result.filtersAdded == 0) applied.clear();
                    planned.clear();
                }
                if (result.success || ShouldLogFailure()) AppendDiagnostic(
                    L"event=wfp-reconcile revision=%llu ruleCount=%lu wfpFilters=%lu success=%u stage=%ls error=%lu",
                    state->revision(), static_cast<unsigned long>(enforceable.size()), result.filtersAdded,
                    result.success ? 1u : 0u, result.stage, result.errorCode);
            }
        }
        WriteStatus(!reconciled ? "error" : applied.empty() ? "idle" : "enforcing", *state, applied.size(), lastError);
#ifdef HOLDFAST_WORKSPACE
        if (workspace) workspace->Acknowledge(reconciled, applied.size() * 2, lastError, unresolved);
#endif
    }
    enforcer.reset(); // Dynamic WFP session deletion also works on process crash.
#ifdef HOLDFAST_WORKSPACE
    workspace.reset(); // Stop event cancels pending IPC before the service exits.
#endif
    WriteStatus("stopped", *state, 0, ERROR_SUCCESS, true);
    AppendDiagnostic(L"event=service-stop");
    ::CloseHandle(gStopEvent);
    SetState(SERVICE_STOPPED);
}
} // namespace

int wmain(int argc, wchar_t** argv) {
    if (argc == 2 && std::wstring(argv[1]) == L"--recover") {
        const auto result = RemoveAllOwnedWfpFilters();
        return result.success ? 0 : static_cast<int>(result.errorCode);
    }
    SERVICE_TABLE_ENTRYW table[] = {
        {const_cast<wchar_t*>(kServiceName), ServiceMain},
        {nullptr, nullptr}
    };
    return ::StartServiceCtrlDispatcherW(table) ? 0 : static_cast<int>(::GetLastError());
}
