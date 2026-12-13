#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <fwpmu.h>
#include <rpc.h>
#include <string>
#include "WfpNetworkEnforcer.h"

namespace {
// Stable identities let an administrator audit ownership in Windows Firewall
// tooling and let upgrades replace only this product's filters.
const GUID kProviderKey =
    {0x2b50ee9d, 0x4d57, 0x4875, {0xb0, 0xf7, 0x34, 0xec, 0xa2, 0x79, 0x51, 0x06}};
const GUID kSubLayerKey =
    {0xc12a67c4, 0x7ed0, 0x4d5e, {0x95, 0x64, 0x4e, 0x47, 0xe2, 0xe8, 0x54, 0x11}};

bool IsSuccessOrExists(DWORD result) {
    return result == ERROR_SUCCESS || result == FWP_E_ALREADY_EXISTS;
}

DWORD EnsureProviderAndSubLayer(HANDLE engine) {
    FWPM_PROVIDER0 provider{};
    provider.providerKey = kProviderKey;
    provider.displayData.name = const_cast<wchar_t*>(L"Holdfast Enforcement");
    provider.displayData.description = const_cast<wchar_t*>(
        L"Administrator-authorized application network enforcement");
    provider.flags = FWPM_PROVIDER_FLAG_PERSISTENT;
    const DWORD providerResult = ::FwpmProviderAdd0(engine, &provider, nullptr);
    if (!IsSuccessOrExists(providerResult)) return providerResult;

    FWPM_SUBLAYER0 subLayer{};
    subLayer.subLayerKey = kSubLayerKey;
    subLayer.displayData.name = const_cast<wchar_t*>(L"Holdfast ALE blocks");
    subLayer.providerKey = const_cast<GUID*>(&kProviderKey);
    subLayer.flags = FWPM_SUBLAYER_FLAG_PERSISTENT;
    subLayer.weight = 0x7000;
    const DWORD subLayerResult = ::FwpmSubLayerAdd0(engine, &subLayer, nullptr);
    return IsSuccessOrExists(subLayerResult) ? ERROR_SUCCESS : subLayerResult;
}

DWORD DeleteOwnedFilters(HANDLE engine) {
    HANDLE enumeration = nullptr;
    // A zero-initialized template has actionMask=0, which Windows rejects
    // with FWP_E_NEVER_MATCH. Enumerate all layers and check ownership before
    // every deletion; never remove another provider's filters.
    DWORD result = ::FwpmFilterCreateEnumHandle0(engine, nullptr, &enumeration);
    if (result != ERROR_SUCCESS) return result;

    DWORD failure = ERROR_SUCCESS;
    for (;;) {
        FWPM_FILTER0** filters = nullptr;
        UINT32 count = 0;
        result = ::FwpmFilterEnum0(engine, enumeration, 64, &filters, &count);
        if (result != ERROR_SUCCESS) { failure = result; break; }
        if (count == 0) { ::FwpmFreeMemory0(reinterpret_cast<void**>(&filters)); break; }
        for (UINT32 index = 0; index < count; ++index) {
            if (!filters[index]->providerKey || !IsEqualGUID(*filters[index]->providerKey, kProviderKey)) continue;
            result = ::FwpmFilterDeleteById0(engine, filters[index]->filterId);
            if (result != ERROR_SUCCESS && failure == ERROR_SUCCESS) failure = result;
        }
        ::FwpmFreeMemory0(reinterpret_cast<void**>(&filters));
        if (failure != ERROR_SUCCESS) break;
    }
    ::FwpmFilterDestroyEnumHandle0(engine, enumeration);
    return failure;
}

struct ScopedAppId {
    FWP_BYTE_BLOB* blob = nullptr;
    ScopedAppId() = default;
    explicit ScopedAppId(FWP_BYTE_BLOB* value) : blob(value) {}
    ScopedAppId(const ScopedAppId&) = delete;
    ScopedAppId& operator=(const ScopedAppId&) = delete;
    ScopedAppId(ScopedAppId&& other) noexcept : blob(other.blob) { other.blob = nullptr; }
    ScopedAppId& operator=(ScopedAppId&& other) noexcept {
        if (this != &other) {
            if (blob) ::FwpmFreeMemory0(reinterpret_cast<void**>(&blob));
            blob = other.blob;
            other.blob = nullptr;
        }
        return *this;
    }
    ~ScopedAppId() {
        if (blob) ::FwpmFreeMemory0(reinterpret_cast<void**>(&blob));
    }
};

DWORD AddApplicationBlock(HANDLE engine, FWP_BYTE_BLOB* appIdentifier, const GUID& layer, UINT64& id) {
    FWPM_FILTER_CONDITION0 condition{};
    condition.fieldKey = FWPM_CONDITION_ALE_APP_ID;
    condition.matchType = FWP_MATCH_EQUAL;
    condition.conditionValue.type = FWP_BYTE_BLOB_TYPE;
    condition.conditionValue.byteBlob = appIdentifier;

    FWPM_FILTER0 filter{};
    filter.displayData.name = const_cast<wchar_t*>(L"Holdfast application network block");
    filter.providerKey = const_cast<GUID*>(&kProviderKey);
    filter.layerKey = layer;
    filter.subLayerKey = kSubLayerKey;
    filter.flags = FWPM_FILTER_FLAG_CLEAR_ACTION_RIGHT;
    filter.numFilterConditions = 1;
    filter.filterCondition = &condition;
    filter.action.type = FWP_ACTION_BLOCK;
    filter.weight.type = FWP_EMPTY;

    return ::FwpmFilterAdd0(engine, &filter, nullptr, &id);
}
} // namespace

WfpReplaceResult RemoveAllOwnedWfpFilters() {
    HANDLE engine = nullptr;
    DWORD result = ::FwpmEngineOpen0(nullptr, RPC_C_AUTHN_WINNT, nullptr, nullptr, &engine);
    if (result != ERROR_SUCCESS) return {false, result, L"engine-open", 0, {}};
    result = ::FwpmTransactionBegin0(engine, 0);
    if (result == ERROR_SUCCESS) result = DeleteOwnedFilters(engine);
    if (result == ERROR_SUCCESS) result = ::FwpmTransactionCommit0(engine);
    else ::FwpmTransactionAbort0(engine);
    ::FwpmEngineClose0(engine);
    return {result == ERROR_SUCCESS, result, L"recover-owned-filters", 0, {}};
}

WfpNetworkEnforcer::~WfpNetworkEnforcer() {
    if (engine_) ::FwpmEngineClose0(engine_);
}

bool WfpNetworkEnforcer::Healthy() const {
    if (!engine_) return false;
    for (UINT64 id : filters_) {
        FWPM_FILTER0* filter = nullptr;
        const DWORD result = ::FwpmFilterGetById0(engine_, id, &filter);
        if (filter) ::FwpmFreeMemory0(reinterpret_cast<void**>(&filter));
        if (result != ERROR_SUCCESS) return false;
    }
    return true;
}

WfpReplaceResult WfpNetworkEnforcer::Replace(const std::vector<std::u16string>& paths) {
    // Resolve every executable's WFP application ID before starting a transaction.
    // A single missing or unresolvable path is reported and skipped without
    // aborting or tearing down active filters for any other application.
    struct ResolvedApplication {
        std::u16string path;
        ScopedAppId appId;
    };
    std::vector<ResolvedApplication> resolved;
    std::vector<std::u16string> failedPaths;
    resolved.reserve(paths.size());
    for (const auto& path : paths) {
        const std::wstring native(path.begin(), path.end());
        FWP_BYTE_BLOB* blob = nullptr;
        const DWORD appIdResult = ::FwpmGetAppIdFromFileName0(native.c_str(), &blob);
        if (appIdResult == ERROR_SUCCESS && blob) {
            resolved.push_back({path, ScopedAppId(blob)});
        } else {
            if (blob) ::FwpmFreeMemory0(reinterpret_cast<void**>(&blob));
            failedPaths.push_back(path);
        }
    }

    DWORD result = ERROR_SUCCESS;
    if (!engine_) {
        // Register stable audit ownership using a non-dynamic administrative
        // session; only filters belong to the crash-cleaned dynamic session.
        HANDLE setup = nullptr;
        result = ::FwpmEngineOpen0(nullptr, RPC_C_AUTHN_WINNT, nullptr, nullptr, &setup);
        if (result == ERROR_SUCCESS) {
            result = EnsureProviderAndSubLayer(setup);
            ::FwpmEngineClose0(setup);
        }
        if (result != ERROR_SUCCESS) return {false, result, L"provider-sublayer", 0, std::move(failedPaths)};
        FWPM_SESSION0 session{};
        session.flags = FWPM_SESSION_FLAG_DYNAMIC;
        session.displayData.name = const_cast<wchar_t*>(L"Holdfast recoverable application blocks");
        result = ::FwpmEngineOpen0(nullptr, RPC_C_AUTHN_WINNT, nullptr, &session, &engine_);
        if (result != ERROR_SUCCESS) return {false, result, L"dynamic-engine-open", 0, std::move(failedPaths)};
    }
    const wchar_t* stage = L"transaction-begin";
    result = ::FwpmTransactionBegin0(engine_, 0);
    if (result != ERROR_SUCCESS) {
        // Expiry/clear must not retain stale blocks when a session can no longer
        // start transactions. When non-empty blocks remain desired, only close the
        // session if it is actually broken; otherwise keep active filters intact.
        if (paths.empty() || !Healthy()) {
            ::FwpmEngineClose0(engine_); engine_ = nullptr; filters_.clear();
        }
        return {false, result, stage, static_cast<unsigned long>(filters_.size()), std::move(failedPaths)};
    }
    stage = L"delete-previous-dynamic-filters";
    for (UINT64 id : filters_) {
        result = ::FwpmFilterDeleteById0(engine_, id);
        if (result != ERROR_SUCCESS && result != FWP_E_FILTER_NOT_FOUND) break;
        result = ERROR_SUCCESS;
    }
    std::vector<UINT64> added;
    if (result == ERROR_SUCCESS) {
        stage = L"add-application-filters";
        for (const auto& entry : resolved) {
            UINT64 v4Id = 0;
            const DWORD v4Result = AddApplicationBlock(engine_, entry.appId.blob, FWPM_LAYER_ALE_AUTH_CONNECT_V4, v4Id);
            if (v4Result != ERROR_SUCCESS) {
                failedPaths.push_back(entry.path);
                continue;
            }
            UINT64 v6Id = 0;
            const DWORD v6Result = AddApplicationBlock(engine_, entry.appId.blob, FWPM_LAYER_ALE_AUTH_CONNECT_V6, v6Id);
            if (v6Result != ERROR_SUCCESS) {
                ::FwpmFilterDeleteById0(engine_, v4Id);
                failedPaths.push_back(entry.path);
                continue;
            }
            added.push_back(v4Id);
            added.push_back(v6Id);
        }
        stage = failedPaths.empty() ? L"transaction-commit" : L"transaction-commit-partial";
        result = ::FwpmTransactionCommit0(engine_);
    }
    if (result != ERROR_SUCCESS) {
        const DWORD abortResult = ::FwpmTransactionAbort0(engine_);
        // Never drop already-active filters when a transaction aborts cleanly and
        // the dynamic session is still healthy (unless clearing all blocks).
        if (paths.empty() || abortResult != ERROR_SUCCESS || !Healthy()) {
            ::FwpmEngineClose0(engine_); engine_ = nullptr; filters_.clear();
        }
        return {false, result, stage, static_cast<unsigned long>(filters_.size()), std::move(failedPaths)};
    }
    filters_ = std::move(added);
    return {true, ERROR_SUCCESS, stage, static_cast<unsigned long>(filters_.size()), std::move(failedPaths)};
}
