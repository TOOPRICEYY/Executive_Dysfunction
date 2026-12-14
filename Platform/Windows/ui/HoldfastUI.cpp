// Native window, origin boundary and read-only status adapter only.
// Screens, forms, themes and interactions all live in /SharedUI.
#include <windows.h>
#include <shellapi.h>
#include <shlobj.h>
#include <wrl.h>
#include <WebView2.h>
#include <nlohmann/json.hpp>
#include <algorithm>
#include <atomic>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#include "WorkspaceClient.h"
#ifdef HOLDFAST_AUTO_UPDATE
#include <winsparkle.h>
#include "HoldfastUpdateConfig.h"
#endif

using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;
using Json = nlohmann::json;
namespace fs = std::filesystem;
namespace {
constexpr auto origin = L"https://holdfast.invalid/index.html";
ComPtr<ICoreWebView2Controller> controller;
ComPtr<ICoreWebView2> webview;
fs::path executableDirectory;
fs::path smokeOutputPath;
bool explicitSmokePath = false;
bool smokeTest = false, gotSnapshot = false;
bool workspaceConnected = false;
bool windowClosing = false;
unsigned smokeTicks = 0;
HWND mainWindow = nullptr;
constexpr UINT replyMessage = WM_APP + 1;
constexpr UINT pickApplicationsMessage = WM_APP + 2;

struct WorkerEntry {
    std::thread thread;
    std::atomic<bool> done{false};
};
std::vector<std::unique_ptr<WorkerEntry>> workers;
std::mutex snapshotMutex;
Json lastKnownSnapshot;

std::string Utf8(const std::wstring& value);

void ReapFinishedWorkers() {
    auto it = workers.begin();
    while (it != workers.end()) {
        if ((*it)->done.load()) {
            if ((*it)->thread.joinable()) (*it)->thread.join();
            it = workers.erase(it);
        } else {
            ++it;
        }
    }
}

void DrainPendingMessages() {
    MSG pending{};
    while (PeekMessageW(&pending, nullptr, replyMessage, pickApplicationsMessage, PM_REMOVE)) {
        if (pending.message == replyMessage) {
            delete reinterpret_cast<Json*>(pending.lParam);
        } else if (pending.message == pickApplicationsMessage) {
            delete reinterpret_cast<std::string*>(pending.lParam);
        }
    }
}

void JoinAllWorkers() {
    for (auto& entry : workers) {
        if (entry && entry->thread.joinable()) entry->thread.join();
    }
    workers.clear();
}

std::string Utf8(const std::wstring& value) {
    if (value.empty()) return {};
    const int length = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.data(), static_cast<int>(value.size()), nullptr, 0, nullptr, nullptr);
    if (length <= 0) throw std::runtime_error("Invalid UTF-16 text.");
    std::string result(static_cast<size_t>(length), '\0');
    const int written = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.data(), static_cast<int>(value.size()), result.data(), length, nullptr, nullptr);
    if (written != length) throw std::runtime_error("Failed to encode UTF-8 text.");
    return result;
}

std::wstring Wide(const std::string& value) {
    if (value.empty()) return {};
    const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(), static_cast<int>(value.size()), nullptr, 0);
    if (length <= 0) throw std::runtime_error("Invalid UTF-8 text.");
    std::wstring result(static_cast<size_t>(length), L'\0');
    const int written = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(), static_cast<int>(value.size()), result.data(), length);
    if (written != length) throw std::runtime_error("Failed to decode UTF-8 text.");
    return result;
}

bool TryWriteTextFile(const fs::path& path, const std::string& content) {
    std::ofstream out(path, std::ios::binary | std::ios::trunc);
    if (!out) return false;
    out.write(content.data(), static_cast<std::streamsize>(content.size()));
    out.flush();
    return static_cast<bool>(out);
}

void WriteSmokeReport(const Json& report) {
    const std::string payload = report.dump();
    const fs::path target = smokeOutputPath.empty() ? (executableDirectory / L"ui-smoke.json") : smokeOutputPath;
    if (TryWriteTextFile(target, payload)) return;
    if (!explicitSmokePath) {
        std::error_code ec;
        const auto fallback = fs::temp_directory_path(ec) / L"holdfast-ui-smoke.json";
        if (!ec) TryWriteTextFile(fallback, payload);
    }
}

bool ReadSharedFile(const fs::path& path, size_t maxBytes, std::string& out) {
    // Share delete access so atomic MoveFileExW replacements from the service
    // never fail with a sharing violation while the UI samples status.json.
    HANDLE file = CreateFileW(path.c_str(), GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
        OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    LARGE_INTEGER size{};
    if (!GetFileSizeEx(file, &size) || size.QuadPart < 0 || static_cast<unsigned long long>(size.QuadPart) > maxBytes) {
        CloseHandle(file);
        return false;
    }
    std::string buffer(static_cast<size_t>(size.QuadPart), '\0');
    size_t offset = 0;
    while (offset < buffer.size()) {
        DWORD read = 0;
        const DWORD chunk = static_cast<DWORD>(std::min<size_t>(buffer.size() - offset, 65536));
        if (!ReadFile(file, buffer.data() + offset, chunk, &read, nullptr)) {
            CloseHandle(file);
            return false;
        }
        if (read == 0) break;
        offset += read;
    }
    CloseHandle(file);
    buffer.resize(offset);
    out = std::move(buffer);
    return true;
}

Json PickApplications() {
    ComPtr<IFileOpenDialog> dialog;
    if (FAILED(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog))) || !dialog)
        throw std::runtime_error("Cannot open application picker.");
    DWORD options = 0;
    if (FAILED(dialog->GetOptions(&options)))
        throw std::runtime_error("Cannot read application picker options.");
    if (FAILED(dialog->SetOptions(options | FOS_ALLOWMULTISELECT | FOS_FORCEFILESYSTEM | FOS_FILEMUSTEXIST)))
        throw std::runtime_error("Cannot configure application picker.");
    COMDLG_FILTERSPEC filter{L"Windows applications", L"*.exe"};
    if (FAILED(dialog->SetFileTypes(1, &filter)))
        throw std::runtime_error("Cannot set application picker filter.");
    if (FAILED(dialog->SetTitle(L"Choose applications whose networking Holdfast will block")))
        throw std::runtime_error("Cannot set application picker title.");
    const auto selected = dialog->Show(mainWindow);
    if (selected == HRESULT_FROM_WIN32(ERROR_CANCELLED)) return {{"message", "Application selection cancelled."}};
    if (FAILED(selected)) throw std::runtime_error("Application picker failed.");
    ComPtr<IShellItemArray> items;
    if (FAILED(dialog->GetResults(&items)) || !items)
        throw std::runtime_error("Could not read selected applications.");
    DWORD count = 0;
    if (FAILED(items->GetCount(&count)))
        throw std::runtime_error("Could not count selected applications.");
    Json paths = Json::array();
    for (DWORD i = 0; i < count; ++i) {
        ComPtr<IShellItem> item;
        if (FAILED(items->GetItemAt(i, &item)) || !item) continue;
        PWSTR path = nullptr;
        if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &path)) && path) {
            paths.push_back(Utf8(path));
            CoTaskMemFree(path);
        }
    }
    return {{"applications", paths}};
}

fs::path KnownFolder(REFKNOWNFOLDERID id) {
    PWSTR value = nullptr;
    if (FAILED(SHGetKnownFolderPath(id, KF_FLAG_DEFAULT, nullptr, &value)) || !value) throw std::runtime_error("Known folder unavailable");
    fs::path result(value); CoTaskMemFree(value); return result;
}

bool ServiceRunning() {
    auto manager = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
    if (!manager) return false;
    auto service = OpenServiceW(manager, L"HoldfastEnforcement", SERVICE_QUERY_STATUS);
    SERVICE_STATUS_PROCESS state{}; DWORD bytes = 0;
    const bool running = service && QueryServiceStatusEx(service, SC_STATUS_PROCESS_INFO,
        reinterpret_cast<BYTE*>(&state), sizeof(state), &bytes) && state.dwCurrentState == SERVICE_RUNNING;
    if (service) CloseServiceHandle(service); CloseServiceHandle(manager);
    return running;
}

Json DisconnectedSnapshot(const std::string& reason) {
    const bool running = ServiceRunning();
    Json snapshot = {
        {"schema", 1}, {"revision", "windows-unavailable"}, {"platform", "windows"}, {"capabilities", Json::array()},
        {"workspaceUnavailable", true},
        {"enforcement", {
            {"state", running ? "error" : "unknown"},
            {"title", running ? "Workspace service unavailable" : "Application service is stopped"},
            {"detail", reason + " The Holdfast workspace service could not be reached. No settings were changed."}
        }},
        {"sync", {{"state", "unavailable"}, {"detail", "Apple cross-device sync is not connected to this Windows build."}}},
        {"groups", Json::array()}, {"retreats", Json::array()}, {"bypasses", Json::array()}, {"lockdown", nullptr}
    };
    {
        std::lock_guard lock(snapshotMutex);
        if (lastKnownSnapshot.is_object()) {
            if (lastKnownSnapshot.contains("groups") && lastKnownSnapshot["groups"].is_array()) {
                snapshot["groups"] = lastKnownSnapshot["groups"];
            }
            if (lastKnownSnapshot.contains("bypasses") && lastKnownSnapshot["bypasses"].is_array()) {
                snapshot["bypasses"] = lastKnownSnapshot["bypasses"];
            }
            if (lastKnownSnapshot.contains("enforcementEnabled") && lastKnownSnapshot["enforcementEnabled"].is_boolean()) {
                snapshot["enforcementEnabled"] = lastKnownSnapshot["enforcementEnabled"];
            }
        }
    }
    try {
        auto statusPath = KnownFolder(FOLDERID_ProgramData) / L"Holdfast" / L"status.json";
        std::string text;
        if (!ReadSharedFile(statusPath, 65536, text)) return snapshot;
        auto status = Json::parse(text);
        const auto revision = status.at("revision").get<unsigned long long>();
        const auto phase = status.at("phase").get<std::string>();
        const auto updated = status.at("updatedAtUnixSeconds").get<long long>();
        const auto now = static_cast<long long>(std::time(nullptr));
        snapshot["revision"] = std::to_string(revision);
        const bool fresh = updated <= now + 2 && updated >= now - 10;
        auto& enforcement = snapshot["enforcement"];
        if (!running) {
            enforcement["state"] = "unknown";
            enforcement["title"] = "Application service is stopped";
        } else if (!fresh) {
            enforcement["state"] = "unknown";
            enforcement["title"] = "Waiting for fresh service status";
        } else {
            enforcement["state"] = "error";
            enforcement["title"] = "Workspace connection unavailable";
        }
        enforcement["detail"] = reason + " Service phase: " + phase + ". Reported filters: "
            + std::to_string(status.at("filters").get<unsigned>())
            + ". No settings were changed.";
    } catch (...) { /* Never infer active enforcement from corrupt or inaccessible state. */ }
    return snapshot;
}

void Fail(const wchar_t* message) {
    if (smokeTest) {
        std::string errorText = "UI startup failed.";
        try { errorText = Utf8(message); } catch (...) {}
        WriteSmokeReport(Json({{"ok", false}, {"error", errorText}}));
    } else {
        MessageBoxW(mainWindow, message, L"Holdfast", MB_OK | MB_ICONERROR);
    }
    PostQuitMessage(1);
}

void ParseCommandLine() {
    int argc = 0;
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (!argv) return;
    for (int i = 1; i < argc; ++i) {
        const std::wstring arg(argv[i]);
        if (arg == L"--smoke-test") {
            smokeTest = true;
            if (i + 1 < argc && argv[i + 1][0] != L'-') {
                smokeOutputPath = fs::path(argv[++i]);
                explicitSmokePath = true;
            }
        } else if (arg.starts_with(L"--smoke-test=")) {
            smokeTest = true;
            smokeOutputPath = fs::path(arg.substr(13));
            explicitSmokePath = !smokeOutputPath.empty();
        }
    }
    LocalFree(argv);
}

void Attach(ICoreWebView2Controller* created) {
    controller = created;
    if (FAILED(controller->get_CoreWebView2(&webview)) || !webview) {
        Fail(L"Holdfast could not initialize its shared interface view.");
        return;
    }
    RECT bounds{}; GetClientRect(mainWindow, &bounds); controller->put_Bounds(bounds);
    ComPtr<ICoreWebView2Settings> settings;
    if (SUCCEEDED(webview->get_Settings(&settings)) && settings) {
        settings->put_AreDevToolsEnabled(FALSE); settings->put_AreDefaultContextMenusEnabled(FALSE);
        settings->put_AreHostObjectsAllowed(FALSE); settings->put_IsStatusBarEnabled(FALSE);
    }
    ComPtr<ICoreWebView2_3> mapping;
    if (FAILED(webview.As(&mapping)) || FAILED(mapping->SetVirtualHostNameToFolderMapping(
        L"holdfast.invalid", (executableDirectory / L"SharedUI").c_str(), COREWEBVIEW2_HOST_RESOURCE_ACCESS_KIND_DENY))) {
        Fail(L"The installed WebView2 runtime cannot load Holdfast's local interface."); return;
    }
    EventRegistrationToken token{};
    webview->add_NavigationStarting(Callback<ICoreWebView2NavigationStartingEventHandler>([](auto*, auto* args) -> HRESULT {
        LPWSTR uri = nullptr; args->get_Uri(&uri);
        if (!uri || std::wstring(uri) != origin) args->put_Cancel(TRUE);
        CoTaskMemFree(uri); return S_OK;
    }).Get(), &token);
    webview->add_FrameNavigationStarting(Callback<ICoreWebView2NavigationStartingEventHandler>([](auto*, auto* args) -> HRESULT {
        args->put_Cancel(TRUE); return S_OK;
    }).Get(), &token);
    webview->add_NewWindowRequested(Callback<ICoreWebView2NewWindowRequestedEventHandler>([](auto*, auto* args) -> HRESULT {
        args->put_Handled(TRUE); return S_OK;
    }).Get(), &token);
    webview->add_PermissionRequested(Callback<ICoreWebView2PermissionRequestedEventHandler>([](auto*, auto* args) -> HRESULT {
        args->put_State(COREWEBVIEW2_PERMISSION_STATE_DENY); return S_OK;
    }).Get(), &token);
    webview->add_WebMessageReceived(Callback<ICoreWebView2WebMessageReceivedEventHandler>([](auto*, auto* args) -> HRESULT {
        LPWSTR source = nullptr, text = nullptr; args->get_Source(&source);
        const bool trusted = source && std::wstring(source) == origin; CoTaskMemFree(source);
        if (!trusted) return S_OK;
        if (FAILED(args->get_WebMessageAsJson(&text)) || !text) return S_OK;
        const std::wstring input(text); CoTaskMemFree(text);
        if (input.size() > 512 * 1024) return S_OK;
        try {
            const auto request = Json::parse(Utf8(input));
            if (request.at("version") != 1 || !request.at("id").is_string()) return S_OK;
            const auto id = request.at("id").get<std::string>();
            if (id.size() != 36) return S_OK;
            if (request.at("command").at("type") == "pickApplications") {
                // Defer modal file dialog out of WebMessageReceived to obey WebView2 re-entrancy rules.
                auto* requestId = new std::string(id);
                if (!PostMessageW(mainWindow, pickApplicationsMessage, 0, reinterpret_cast<LPARAM>(requestId))) delete requestId;
                return S_OK;
            }
            ReapFinishedWorkers();
            const HWND target = mainWindow;
            auto entry = std::make_unique<WorkerEntry>();
            WorkerEntry* rawEntry = entry.get();
            entry->thread = std::thread([request, target, id, rawEntry] {
                Json reply;
                try {
                    reply = CallWorkspace(request);
                    reply["workspaceConnected"] = true;
                    if (reply.value("ok", false) && reply.contains("result") && reply["result"].contains("snapshot")) {
                        std::lock_guard lock(snapshotMutex);
                        lastKnownSnapshot = reply["result"]["snapshot"];
                    }
                } catch (const std::exception& error) {
                    if (request.at("command").at("type") == "snapshot") {
                        auto snapshot = DisconnectedSnapshot(error.what());
                        reply = {{"version", 1}, {"id", id}, {"ok", true}, {"result", {{"snapshot", std::move(snapshot)}}}};
                    } else {
                        reply = {{"version", 1}, {"id", id}, {"ok", false}, {"error", error.what()}};
                    }
                }
                auto* result = new Json(std::move(reply));
                if (!PostMessageW(target, replyMessage, 0, reinterpret_cast<LPARAM>(result))) delete result;
                rawEntry->done.store(true);
            });
            workers.push_back(std::move(entry));
        } catch (...) { /* Malformed requests have no native side effects. */ }
        return S_OK;
    }).Get(), &token);
    webview->Navigate(origin);
}
#ifdef HOLDFAST_AUTO_UPDATE
// WinSparkle (Docs/AutoUpdates.md). This process holds no enforcement state:
// the service enforces whether or not the UI runs, so the UI may always close
// for an update. The update itself is applied by the installed, admin-owned
// scripts\Install-Update.ps1, elevated through UAC; a standard user cannot
// run it without an administrator's credentials.
constexpr UINT checkForUpdatesCommand = 0x1F10; // system-menu IDs: below 0xF000, low 4 bits clear
bool updaterStarted = false;
int __cdecl UpdaterCanShutdown() { return 1; }
void __cdecl UpdaterShutdownRequest() { if (mainWindow) PostMessageW(mainWindow, WM_CLOSE, 0, 0); }
// Called by WinSparkle after it verified the download's EdDSA signature. That
// check ran in the user's temp folder, so Install-Update.ps1 verifies again,
// elevated, with the installed HoldfastUpdateVerify.exe.
int __cdecl UpdaterRunInstaller(const wchar_t* downloaded) {
    try {
        if (!downloaded || !*downloaded) return WINSPARKLE_RETURN_ERROR;
        const fs::path archive(downloaded);
        const auto script = executableDirectory / L"scripts" / L"Install-Update.ps1";
        if (!fs::is_regular_file(script)) return WINSPARKLE_RETURN_ERROR;
        wchar_t system[MAX_PATH]{};
        if (!GetSystemDirectoryW(system, MAX_PATH)) return WINSPARKLE_RETURN_ERROR;
        const auto powershell = fs::path(system) / L"WindowsPowerShell" / L"v1.0" / L"powershell.exe";
        const std::wstring parameters = L"-NoProfile -ExecutionPolicy Bypass -File \"" + script.wstring()
            + L"\" -Archive \"" + archive.wstring() + L"\"";
        SHELLEXECUTEINFOW launch{};
        launch.cbSize = sizeof(launch);
        launch.fMask = SEE_MASK_NOASYNC;
        launch.lpVerb = L"runas";
        launch.lpFile = powershell.c_str();
        launch.lpParameters = parameters.c_str();
        launch.nShow = SW_SHOWNORMAL;
        return ShellExecuteExW(&launch) ? 1 : WINSPARKLE_RETURN_ERROR;
    } catch (...) { return WINSPARKLE_RETURN_ERROR; }
}
void StartUpdater() {
    // Without a configured public key the build never checks: unsigned updates are never accepted.
    if (smokeTest || HOLDFAST_UPDATE_PUBLIC_KEY[0] == '\0') return;
    win_sparkle_set_appcast_url(HOLDFAST_UPDATE_FEED_URL);
    if (!win_sparkle_set_eddsa_public_key(HOLDFAST_UPDATE_PUBLIC_KEY)) return;
    win_sparkle_set_app_details(L"Holdfast", L"Holdfast", HOLDFAST_VERSION_W);
    win_sparkle_set_app_build_version(HOLDFAST_BUILD_W);
    win_sparkle_set_automatic_check_for_updates(1);
    win_sparkle_set_update_check_interval(86400);
    win_sparkle_set_can_shutdown_callback(UpdaterCanShutdown);
    win_sparkle_set_shutdown_request_callback(UpdaterShutdownRequest);
    win_sparkle_set_user_run_installer_callback(UpdaterRunInstaller);
    win_sparkle_init();
    updaterStarted = true;
    if (HMENU menu = GetSystemMenu(mainWindow, FALSE)) {
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, checkForUpdatesCommand, L"Check for updates\u2026");
    }
}
#endif

LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
#ifdef HOLDFAST_AUTO_UPDATE
    if (message == WM_SYSCOMMAND && (wparam & 0xFFF0) == checkForUpdatesCommand) {
        if (updaterStarted) win_sparkle_check_update_with_ui();
        return 0;
    }
#endif
    if (message == pickApplicationsMessage) {
        std::unique_ptr<std::string> id(reinterpret_cast<std::string*>(lparam));
        if (webview && !windowClosing) {
            Json reply{{"version", 1}, {"id", *id}, {"ok", true}};
            try { reply["result"] = PickApplications(); }
            catch (const std::exception& error) { reply["ok"] = false; reply["error"] = error.what(); }
            if (webview && !windowClosing) {
                try { webview->PostWebMessageAsJson(Wide(reply.dump()).c_str()); } catch (...) {}
            }
        }
        return 0;
    }
    if (message == replyMessage) {
        std::unique_ptr<Json> reply(reinterpret_cast<Json*>(lparam));
        ReapFinishedWorkers();
        if (webview && !windowClosing) {
            if (reply->value("ok", false) && reply->contains("result") && (*reply)["result"].contains("snapshot")) {
                gotSnapshot = true; workspaceConnected = reply->value("workspaceConnected", false);
            }
            reply->erase("workspaceConnected");
            try { webview->PostWebMessageAsJson(Wide(reply->dump()).c_str()); } catch (...) {}
        }
        return 0;
    }
    if (message == WM_SIZE && controller) { RECT bounds{}; GetClientRect(window, &bounds); controller->put_Bounds(bounds); return 0; }
    if (message == WM_TIMER && smokeTest) {
        if (++smokeTicks > 20) { KillTimer(window, 1); Fail(L"The shared UI did not render and acknowledge its host within 20 seconds."); }
        else if (gotSnapshot && webview) {
            webview->ExecuteScript(L"Boolean(document.querySelector('[data-holdfast-ready=\"1\"]')) && !document.querySelector('[role=alert]')",
                Callback<ICoreWebView2ExecuteScriptCompletedHandler>([window](HRESULT result, LPCWSTR json) -> HRESULT {
                    if (SUCCEEDED(result) && json && std::wstring(json) == L"true") {
                        KillTimer(window, 1);
                        WriteSmokeReport(Json({{"ok", true}, {"sharedUIRendered", true}, {"nativeSnapshotAcknowledged", true}, {"workspaceConnected", workspaceConnected}, {"noMutationsPerformed", true}}));
                        PostMessageW(window, WM_CLOSE, 0, 0);
                    } return S_OK;
                }).Get());
        } return 0;
    }
    if (message == WM_DESTROY) {
        windowClosing = true;
        if (smokeTest) KillTimer(window, 1);
        if (controller) controller->Close();
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(window, message, wparam, lparam);
}
}
int WINAPI wWinMain(HINSTANCE instance, HINSTANCE, PWSTR, int show) {
    ParseCommandLine();
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    if (FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) return 1;
    wchar_t module[32768]{}; GetModuleFileNameW(nullptr, module, 32768); executableDirectory = fs::path(module).parent_path();
    if (!fs::exists(executableDirectory / L"SharedUI" / L"index.html")) {
        Fail(L"The shared interface assets are missing. Rebuild or reinstall the complete UI package.");
        CoUninitialize();
        return 1;
    }
    WNDCLASSW windowClass{}; windowClass.lpfnWndProc = WindowProc; windowClass.hInstance = instance;
    windowClass.lpszClassName = L"HoldfastSharedUI"; windowClass.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    windowClass.hIcon = LoadIconW(instance, MAKEINTRESOURCEW(101)); RegisterClassW(&windowClass);
    mainWindow = CreateWindowExW(0, windowClass.lpszClassName, L"Holdfast", WS_OVERLAPPEDWINDOW,
        CW_USEDEFAULT, CW_USEDEFAULT, 1280, 900, nullptr, nullptr, instance, nullptr);
    if (!mainWindow) { CoUninitialize(); return 1; }
    ShowWindow(mainWindow, show);
    try {
        auto profile = KnownFolder(FOLDERID_LocalAppData) / L"Holdfast" / L"SharedUI-WebView2";
        const auto result = CreateCoreWebView2EnvironmentWithOptions(nullptr, profile.c_str(), nullptr,
            Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>([](HRESULT hr, ICoreWebView2Environment* environment) -> HRESULT {
                if (FAILED(hr) || !environment) { Fail(L"WebView2 could not start. Install or repair Microsoft's Evergreen WebView2 Runtime."); return S_OK; }
                if (windowClosing || !mainWindow) return S_OK;
                environment->CreateCoreWebView2Controller(mainWindow,
                    Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>([](HRESULT result, ICoreWebView2Controller* created) -> HRESULT {
                        if (windowClosing) { if (created) created->Close(); return S_OK; }
                        if (FAILED(result) || !created) Fail(L"Holdfast could not create its shared interface window."); else Attach(created);
                        return S_OK;
                    }).Get());
                return S_OK;
            }).Get());
        if (FAILED(result)) { Fail(L"WebView2 is unavailable. Install Microsoft's Evergreen WebView2 Runtime."); CoUninitialize(); return 1; }
    } catch (...) { Fail(L"Holdfast's local interface profile could not be opened."); CoUninitialize(); return 1; }
    if (smokeTest) SetTimer(mainWindow, 1, 1000, nullptr);
#ifdef HOLDFAST_AUTO_UPDATE
    StartUpdater();
#endif
    MSG message{}; while (GetMessageW(&message, nullptr, 0, 0) > 0) { TranslateMessage(&message); DispatchMessageW(&message); }
    DrainPendingMessages();
    JoinAllWorkers();
    DrainPendingMessages();
#ifdef HOLDFAST_AUTO_UPDATE
    if (updaterStarted) win_sparkle_cleanup();
#endif
    webview.Reset(); controller.Reset(); CoUninitialize(); return static_cast<int>(message.wParam);
}
