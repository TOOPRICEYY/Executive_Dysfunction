#Requires -RunAsAdministrator
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$PackageDirectory)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'Get-NativeArchitecture.ps1')
function New-HoldfastProtectedDirectory([string]$Path, [bool]$AllowUsersRead = $false) {
    # Created with its protected ACL in one step, so no other user can plant files
    # in it between creation and the ownership/ACL calls below.
    $security = New-Object Security.AccessControl.DirectorySecurity
    $security.SetAccessRuleProtection($true, $false)
    $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propagation = [Security.AccessControl.PropagationFlags]::None
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $entries = @(@('S-1-5-18', 'FullControl'), @('S-1-5-32-544', 'FullControl'))
    if ($AllowUsersRead) { $entries += ,@('S-1-5-32-545', 'ReadAndExecute') }
    foreach ($entry in $entries) {
        $sid = New-Object Security.Principal.SecurityIdentifier($entry[0])
        $rights = [Security.AccessControl.FileSystemRights]$entry[1]
        $security.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid, $rights, $inherit, $propagation, $allow)))
    }
    if ($PSVersionTable.PSEdition -eq 'Core') { [void][IO.FileSystemAclExtensions]::CreateDirectory($security, $Path) }
    else { [void][IO.Directory]::CreateDirectory($Path, $security) }
}
$source = (Resolve-Path $PackageDirectory).Path
$destination = Join-Path $env:ProgramFiles 'Holdfast'
$data = Join-Path $env:ProgramData 'Holdfast'
$binaries = @('HoldfastService.exe', 'HoldfastCtl.exe')
$hasUI = Test-Path (Join-Path $source 'HoldfastUI.exe') -PathType Leaf
if ($hasUI) {
    $binaries += 'HoldfastUI.exe'
    # WinSparkle auto-updates (Docs/AutoUpdates.md); absent from older packages.
    if (Test-Path (Join-Path $source 'WinSparkle.dll') -PathType Leaf) { $binaries += 'WinSparkle.dll' }
    if (Test-Path (Join-Path $source 'HoldfastUpdateVerify.exe') -PathType Leaf) { $binaries += 'HoldfastUpdateVerify.exe' }
    foreach ($asset in @('index.html', 'app.js', 'app.css')) {
        if (!(Test-Path (Join-Path $source "SharedUI\$asset") -PathType Leaf)) { throw "Missing shared interface asset: $asset" }
    }
}
foreach ($binary in $binaries) {
    if (!(Test-Path (Join-Path $source $binary) -PathType Leaf)) { throw "Missing $binary" }
    $bytes = [IO.File]::ReadAllBytes((Join-Path $source $binary))
    if ($bytes.Length -lt 64 -or $bytes[0] -ne 0x4d -or $bytes[1] -ne 0x5a) { throw "Invalid PE image: $binary" }
    $offset = [BitConverter]::ToInt32($bytes, 0x3c)
    if ($offset -lt 64 -or $offset + 6 -gt $bytes.Length -or [BitConverter]::ToUInt32($bytes, $offset) -ne 0x4550) { throw 'Invalid PE header' }
    $machine = [BitConverter]::ToUInt16($bytes, $offset + 4)
    $native = Get-HoldfastNativeArchitecture
    if (($native -ieq 'Arm64' -and $machine -ne 0xaa64) -or ($native -ieq 'X64' -and $machine -ne 0x8664) -or $native -notin @('Arm64','X64')) {
        throw "Package architecture does not match $native Windows; use its separate native package."
    }
}
if (Get-Service HoldfastGuard -ErrorAction SilentlyContinue) {
    throw 'Legacy kernel guard is installed. Remove it through its administrator recovery path before this user-mode test deployment.'
}
# Program Files needs Users ReadAndExecute so interactive users can launch HoldfastUI.
# ProgramData holds workspace.json (including private reflections) and is restricted to SYSTEM and Administrators.
foreach ($dirSpec in @(@{ Path = $destination; AllowUsersRead = $true }, @{ Path = $data; AllowUsersRead = $false })) {
    $directory = $dirSpec.Path
    $allowUsersRead = $dirSpec.AllowUsersRead
    if ((Test-Path $directory) -and ((Get-Item $directory).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing reparse-point installation directory: $directory"
    }
    if (Test-Path $directory) {
        $owner = (Get-Acl $directory).GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($owner -notin @('S-1-5-18', 'S-1-5-32-544')) {
            throw "Refusing an existing directory not owned by SYSTEM or Administrators: $directory"
        }
    }
    if (!(Test-Path -LiteralPath $directory)) { New-HoldfastProtectedDirectory $directory $allowUsersRead }
    & icacls.exe $directory /setowner '*S-1-5-18' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot set trusted directory ownership' }
    if ($allowUsersRead) {
        & icacls.exe $directory /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    } else {
        & icacls.exe $directory /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    }
    if ($LASTEXITCODE -ne 0) { throw 'Cannot protect installation directory' }
}
$service = Get-Service HoldfastEnforcement -ErrorAction SilentlyContinue
if ($service -and $service.Status -ne 'Stopped') { $service.Stop(); $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(20)) }
# Stop any running HoldfastUI instance from the install directory so upgrades can replace HoldfastUI.exe cleanly.
$installedUI = Join-Path $destination 'HoldfastUI.exe'
Get-Process -Name 'HoldfastUI' -ErrorAction SilentlyContinue | Where-Object {
    try { $_.Path -ieq $installedUI } catch { $true }
} | ForEach-Object {
    try {
        [void]$_.CloseMainWindow()
        if (!$_.WaitForExit(5000)) { $_.Kill(); [void]$_.WaitForExit(5000) }
    } catch { }
}
foreach ($binary in $binaries) {
    $target = Join-Path $destination $binary
    if ((Test-Path $target) -and ((Get-Item $target).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Refusing reparse-point binary' }
    Copy-Item (Join-Path $source $binary) $target -Force
}
if ($hasUI) {
    # Only package-owned assets are copied. Refuse redirected descendants too,
    # not just the top-level Program Files directory.
    foreach ($folder in @('SharedUI', 'licenses', 'scripts')) {
        $from = Join-Path $source $folder
        $to = Join-Path $destination $folder
        if (!(Test-Path $from)) { continue }
        if (Test-Path $to) {
            $items = @((Get-Item $to)) + @(Get-ChildItem $to -Recurse -Force)
            if ($items | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }) { throw "Refusing redirected asset directory: $to" }
            Remove-Item $to -Recurse -Force
        }
        Copy-Item $from $destination -Recurse -Force
    }
    # Build identity used by scripts\Install-Update.ps1 to refuse downgrades.
    $versionFile = Join-Path $source 'version.json'
    if (Test-Path $versionFile -PathType Leaf) {
        $versionTarget = Join-Path $destination 'version.json'
        if ((Test-Path $versionTarget) -and ((Get-Item $versionTarget).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Refusing reparse-point version file' }
        Copy-Item $versionFile $versionTarget -Force
    }
    $shortcutPath = Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'Holdfast.lnk'
    if ((Test-Path $shortcutPath) -and ((Get-Item $shortcutPath).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Refusing redirected Start menu shortcut' }
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($shortcutPath)
    $shortcut.TargetPath = Join-Path $destination 'HoldfastUI.exe'
    $shortcut.WorkingDirectory = $destination
    $shortcut.Save()
}
& (Join-Path $destination 'HoldfastService.exe') --recover
if ($LASTEXITCODE -ne 0) { throw 'Could not remove legacy Holdfast-owned WFP filters; installation not started' }
if (!$service) {
    New-Service -Name HoldfastEnforcement -BinaryPathName ('"' + (Join-Path $destination 'HoldfastService.exe') + '"') `
        -DisplayName 'Holdfast application network enforcement' -StartupType Automatic | Out-Null
}
Set-Service HoldfastEnforcement -StartupType Automatic
# A dead service holds no filters, so the service manager restarts it after a
# crash, or after it stops with an error (failureflag), instead of leaving the
# machine unblocked until the next boot.
& sc.exe failure HoldfastEnforcement reset= 86400 actions= restart/1000/restart/5000/restart/30000 | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Cannot set the service recovery actions' }
& sc.exe failureflag HoldfastEnforcement 1 | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Cannot enable service recovery after error exits' }
# Upgrades preserve saved intent. Only a first installation needs a disabled
# legacy policy; never clear an existing user's blocks merely by updating.
if (!(Test-Path (Join-Path $data 'policy.bin'))) {
    & (Join-Path $destination 'HoldfastCtl.exe') --clear
    if ($LASTEXITCODE -ne 0) { throw 'Cannot publish initial disabled policy' }
}
Start-Service HoldfastEnforcement
$acknowledged = $false
$deadline = [DateTime]::UtcNow.AddSeconds(10)
do {
    Start-Sleep -Milliseconds 250
    $snapshot = $null
    if (Test-Path (Join-Path $data 'status.json')) {
        try { $snapshot = & (Join-Path $destination 'HoldfastCtl.exe') --status | ConvertFrom-Json } catch { $snapshot = $null }
    }
    if ($snapshot -and $snapshot.phase -in @('idle', 'enforcing') -and
        $snapshot.updatedAtUnixSeconds -ge [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 3) {
        $acknowledged = $true
        break
    }
} while ([DateTime]::UtcNow -lt $deadline)
if (!$acknowledged) { throw 'Service did not acknowledge its policy; inspect status.json and enforcement.log.' }
Write-Host "Installed; service phase: $($snapshot.phase). Existing saved groups and enforcement intent were preserved."
if ($hasUI) { Write-Host 'Open Holdfast from the Start menu. The shared interface is connected to the local service.' }
Write-Host 'The service starts with Windows and honors saved intent. A new workspace starts disabled.'
Write-Host 'No kernel driver, website filtering, or iCloud sync was enabled.'
