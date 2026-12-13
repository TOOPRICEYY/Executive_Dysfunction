#include <ntddk.h>
#include <wdmsec.h>
#include <ntstrsafe.h>
#include "../include/guard_protocol.h"

// Only SYSTEM and local Administrators can open this device to replace policy.
// (The user-mode service's workspace pipe is a different boundary: it also
// grants interactive users read/write, and the service authorizes each request.)
static const WCHAR kDeviceSddl[] = L"D:P(A;;GA;;;SY)(A;;GA;;;BA)";
static const GUID kDeviceClass =
    {0x22db7253, 0x66bb, 0x4cb1, {0x93, 0x4f, 0x2e, 0xa5, 0x1f, 0x55, 0x83, 0x61}};

static EX_PUSH_LOCK gPolicyLock;
static ED_GUARD_POLICY gPolicy;
static PDEVICE_OBJECT gDeviceObject;
static UNICODE_STRING gSymbolicLink;

#define ED_GUARD_WINDOWS_EPOCH_DIFF 116444736000000000LL

static WCHAR AsciiLower(WCHAR c)
{
    return (c >= L'A' && c <= L'Z') ? (WCHAR)(c + (L'a' - L'A')) : c;
}

static BOOLEAN WideEndsWithInsensitive(const WCHAR *text, SIZE_T length, const WCHAR *suffix, SIZE_T suffixLength)
{
    if (length < suffixLength) return FALSE;
    for (SIZE_T i = 0; i < suffixLength; ++i) {
        if (AsciiLower(text[length - suffixLength + i]) != AsciiLower(suffix[i])) return FALSE;
    }
    return TRUE;
}

static BOOLEAN WideContainsInsensitive(const WCHAR *text, SIZE_T length, const WCHAR *needle, SIZE_T needleLength)
{
    if (needleLength == 0 || length < needleLength) return FALSE;
    for (SIZE_T i = 0; i + needleLength <= length; ++i) {
        BOOLEAN match = TRUE;
        for (SIZE_T j = 0; j < needleLength; ++j) {
            if (AsciiLower(text[i + j]) != AsciiLower(needle[j])) { match = FALSE; break; }
        }
        if (match) return TRUE;
    }
    return FALSE;
}

static BOOLEAN WideEqualsInsensitive(const WCHAR *a, const WCHAR *b)
{
    while (*a && *b) {
        if (AsciiLower(*a) != AsciiLower(*b)) return FALSE;
        ++a;
        ++b;
    }
    return *a == L'\0' && *b == L'\0';
}

static BOOLEAN WideStartsWithInsensitive(const WCHAR *text, const WCHAR *prefix)
{
    while (*prefix) {
        if (*text == L'\0' || AsciiLower(*text) != AsciiLower(*prefix)) return FALSE;
        ++text;
        ++prefix;
    }
    return TRUE;
}

static BOOLEAN IsValidAndUnprotectedRulePath(const WCHAR *path)
{
    static const WCHAR *const kProtectedNames[] = {
        L"svchost.exe", L"system", L"lsass.exe", L"services.exe", L"wininit.exe",
        L"winlogon.exe", L"csrss.exe", L"smss.exe", L"dns.exe", L"qemu-ga.exe",
        L"spice-webdavd.exe", L"vdservice.exe", L"vdagent.exe", L"msmpeng.exe",
        L"mpcmdrun.exe", L"sshd.exe", L"tailscaled.exe", L"wireguard.exe",
        L"openvpn.exe", L"forticlient.exe", L"fortiproxy.exe", L"vpnagent.exe"
    };
    SIZE_T length = 0;
    while (length < ED_GUARD_MAX_PATH_CHARS && path[length] != L'\0') ++length;
    if (length < 8 || length >= ED_GUARD_MAX_PATH_CHARS) return FALSE;
    for (SIZE_T i = length; i < ED_GUARD_MAX_PATH_CHARS; ++i) {
        if (path[i] != L'\0') return FALSE;
    }
    if (AsciiLower(path[0]) < L'a' || AsciiLower(path[0]) > L'z' || path[1] != L':' || path[2] != L'\\') return FALSE;
    if (!WideEndsWithInsensitive(path, length, L".exe", 4)) return FALSE;
    if (WideContainsInsensitive(path, length, L"\\windows\\", 9)) return FALSE;

    const WCHAR *filename = path;
    for (SIZE_T i = 0; i < length; ++i) {
        if (path[i] == L'\\') filename = &path[i + 1];
    }
    if (WideStartsWithInsensitive(filename, L"holdfast")) return FALSE;
    for (SIZE_T i = 0; i < RTL_NUMBER_OF(kProtectedNames); ++i) {
        if (WideEqualsInsensitive(filename, kProtectedNames[i])) return FALSE;
    }
    return TRUE;
}

// TODO (unbuilt prototype): CreateInfo->ImageFileName is an NT path such as
// "\??\C:\Apps\app.exe", while policy rules hold DOS paths ("C:\Apps\app.exe"),
// so as written this comparison never matches. Normalize one side (for example
// strip the "\??\" prefix, or convert rules to NT form) before using the driver.
static BOOLEAN PathEqualsInsensitive(PCUNICODE_STRING image, const WCHAR *configured)
{
    UNICODE_STRING expected;
    RtlInitUnicodeString(&expected, configured);
    return image && image->Buffer && RtlEqualUnicodeString(image, &expected, TRUE);
}

static VOID ProcessNotify(
    PEPROCESS Process,
    HANDLE ProcessId,
    PPS_CREATE_NOTIFY_INFO CreateInfo)
{
    UNREFERENCED_PARAMETER(Process);
    UNREFERENCED_PARAMETER(ProcessId);
    if (!CreateInfo || !CreateInfo->ImageFileName) return;

    KeEnterCriticalRegion();
    ExAcquirePushLockShared(&gPolicyLock);
    LARGE_INTEGER systemTime;
    KeQuerySystemTimePrecise(&systemTime);
    if (systemTime.QuadPart < ED_GUARD_WINDOWS_EPOCH_DIFF) {
        ExReleasePushLockShared(&gPolicyLock);
        KeLeaveCriticalRegion();
        return;
    }
    ULONGLONG now = (ULONGLONG)(systemTime.QuadPart - ED_GUARD_WINDOWS_EPOCH_DIFF) / 10000000ULL;
    if (gPolicy.issuedAtUnixSeconds == 0 || now < gPolicy.issuedAtUnixSeconds || now >= gPolicy.validUntilUnixSeconds) {
        ExReleasePushLockShared(&gPolicyLock);
        KeLeaveCriticalRegion();
        return;
    }
    ULONG count = min(gPolicy.ruleCount, ED_GUARD_MAX_RULES);
    for (ULONG index = 0; index < count; ++index) {
        if (PathEqualsInsensitive(CreateInfo->ImageFileName, gPolicy.rules[index].path)) {
            CreateInfo->CreationStatus = STATUS_ACCESS_DISABLED_BY_POLICY_OTHER;
            break;
        }
    }
    ExReleasePushLockShared(&gPolicyLock);
    KeLeaveCriticalRegion();
}

static NTSTATUS CompleteIrp(PIRP irp, NTSTATUS status, ULONG_PTR information)
{
    irp->IoStatus.Status = status;
    irp->IoStatus.Information = information;
    IoCompleteRequest(irp, IO_NO_INCREMENT);
    return status;
}

static NTSTATUS DispatchCreateClose(PDEVICE_OBJECT device, PIRP irp)
{
    UNREFERENCED_PARAMETER(device);
    return CompleteIrp(irp, STATUS_SUCCESS, 0);
}

static NTSTATUS DispatchDeviceControl(PDEVICE_OBJECT device, PIRP irp)
{
    UNREFERENCED_PARAMETER(device);
    PIO_STACK_LOCATION stack = IoGetCurrentIrpStackLocation(irp);
    if (stack->Parameters.DeviceIoControl.IoControlCode != IOCTL_ED_GUARD_REPLACE_POLICY) {
        return CompleteIrp(irp, STATUS_INVALID_DEVICE_REQUEST, 0);
    }
    if (stack->Parameters.DeviceIoControl.InputBufferLength != sizeof(ED_GUARD_POLICY)) {
        return CompleteIrp(irp, STATUS_INFO_LENGTH_MISMATCH, 0);
    }

    const ED_GUARD_POLICY *candidate = (const ED_GUARD_POLICY *)irp->AssociatedIrp.SystemBuffer;
    if (!candidate || candidate->version != ED_GUARD_POLICY_VERSION || candidate->revision == 0
        || candidate->issuedAtUnixSeconds == 0
        || candidate->validUntilUnixSeconds <= candidate->issuedAtUnixSeconds
        || candidate->validUntilUnixSeconds - candidate->issuedAtUnixSeconds > ED_GUARD_MAX_LEASE_SECONDS
        || candidate->ruleCount > ED_GUARD_MAX_RULES) {
        return CompleteIrp(irp, STATUS_INVALID_PARAMETER, 0);
    }
    for (ULONG index = 0; index < candidate->ruleCount; ++index) {
        if (!IsValidAndUnprotectedRulePath(candidate->rules[index].path)) {
            return CompleteIrp(irp, STATUS_INVALID_PARAMETER, 0);
        }
    }

    // IOCTL dispatch does not inherit the process-notify callback's critical
    // region. Push locks require normal kernel APCs to be disabled here.
    KeEnterCriticalRegion();
    ExAcquirePushLockExclusive(&gPolicyLock);
    // Reject replay/rollback. A deliberate recovery uninstall unloads the
    // driver; ordinary policy updates can only move monotonically forward.
    // Equal revisions remain writable so the service can retry after a crash
    // and publish a new active-rule snapshot at a schedule boundary without
    // changing the authenticated policy revision. Older revisions fail.
    if (candidate->revision < gPolicy.revision) {
        ExReleasePushLockExclusive(&gPolicyLock);
        KeLeaveCriticalRegion();
        return CompleteIrp(irp, STATUS_REVISION_MISMATCH, 0);
    }
    RtlCopyMemory(&gPolicy, candidate, sizeof(gPolicy));
    for (ULONG i = 0; i < gPolicy.ruleCount; ++i) {
        gPolicy.rules[i].path[ED_GUARD_MAX_PATH_CHARS - 1] = L'\0';
    }
    ExReleasePushLockExclusive(&gPolicyLock);
    KeLeaveCriticalRegion();
    return CompleteIrp(irp, STATUS_SUCCESS, 0);
}

static VOID DriverUnload(PDRIVER_OBJECT driver)
{
    UNREFERENCED_PARAMETER(driver);
    PsSetCreateProcessNotifyRoutineEx(ProcessNotify, TRUE);
    IoDeleteSymbolicLink(&gSymbolicLink);
    if (gDeviceObject) IoDeleteDevice(gDeviceObject);
}

NTSTATUS DriverEntry(PDRIVER_OBJECT driver, PUNICODE_STRING registryPath)
{
    UNREFERENCED_PARAMETER(registryPath);
    UNICODE_STRING deviceName;
    UNICODE_STRING sddl;
    RtlInitUnicodeString(&deviceName, L"\\Device\\HoldfastGuard");
    RtlInitUnicodeString(&gSymbolicLink, L"\\DosDevices\\HoldfastGuard");
    RtlInitUnicodeString(&sddl, kDeviceSddl);
    ExInitializePushLock(&gPolicyLock);
    RtlZeroMemory(&gPolicy, sizeof(gPolicy));

    NTSTATUS status = IoCreateDeviceSecure(
        driver, 0, &deviceName, FILE_DEVICE_UNKNOWN, FILE_DEVICE_SECURE_OPEN,
        FALSE, &sddl, &kDeviceClass, &gDeviceObject);
    if (!NT_SUCCESS(status)) return status;

    status = IoCreateSymbolicLink(&gSymbolicLink, &deviceName);
    if (!NT_SUCCESS(status)) {
        IoDeleteDevice(gDeviceObject);
        return status;
    }

    driver->MajorFunction[IRP_MJ_CREATE] = DispatchCreateClose;
    driver->MajorFunction[IRP_MJ_CLOSE] = DispatchCreateClose;
    driver->MajorFunction[IRP_MJ_DEVICE_CONTROL] = DispatchDeviceControl;
    driver->DriverUnload = DriverUnload;

    status = PsSetCreateProcessNotifyRoutineEx(ProcessNotify, FALSE);
    if (!NT_SUCCESS(status)) {
        IoDeleteSymbolicLink(&gSymbolicLink);
        IoDeleteDevice(gDeviceObject);
    }
    return status;
}
