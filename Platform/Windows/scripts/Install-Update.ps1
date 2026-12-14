#Requires -RunAsAdministrator
# Applies an update that WinSparkle downloaded and EdDSA-verified.
#
# WinSparkle's check happens in the user's writable temp folder, so it is not
# trusted here. The download is copied into admin-only staging and verified
# again by the installed HoldfastUpdateVerify.exe (public key compiled in)
# before anything is extracted or run. Every failure stops the update.
#
# HoldfastUI starts the *installed* copy of this script (Program Files, owned by
# SYSTEM/Administrators) through UAC, so a standard user cannot run it without
# an administrator's credentials. It never uninstalls anything: it hands the
# verified package to that package's own Install.ps1, which preserves saved
# policy and intent exactly as a manual upgrade does. See Docs/AutoUpdates.md.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$Archive)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$destination = Join-Path $env:ProgramFiles 'Holdfast'
$data = Join-Path $env:ProgramData 'Holdfast'
$staging = Join-Path $data 'update-staging'
$failure = $null
if (!(Test-Path $data -PathType Container)) { throw 'Holdfast is not installed; run Install.ps1 first.' }
Start-Transcript -Path (Join-Path $data 'update.log') -Append | Out-Null
try {
    if ((Get-Item $data).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Refusing reparse-point data directory: $data" }
    $source = (Resolve-Path -LiteralPath $Archive).Path
    # The trust root: the installed verifier, never one from the package.
    $verifier = Join-Path $destination 'HoldfastUpdateVerify.exe'
    foreach ($trusted in @($destination, $verifier)) {
        if (!(Test-Path $trusted)) { throw "Missing $trusted; reinstall Holdfast with Install.ps1." }
        if ((Get-Item $trusted -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Refusing reparse point: $trusted" }
    }

    # Copy the download out of the user's writable temp folder into a fresh
    # directory only SYSTEM and Administrators can write, then verify that copy.
    if (Test-Path $staging) {
        $items = @((Get-Item $staging -Force)) + @(Get-ChildItem $staging -Recurse -Force)
        if ($items | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }) { throw "Refusing redirected staging directory: $staging" }
        Remove-Item $staging -Recurse -Force
    }
    New-Item -ItemType Directory -Path $staging | Out-Null
    & icacls.exe $staging /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot protect the update staging directory' }
    $signed = Join-Path $staging 'update.hfupdate'
    Copy-Item -LiteralPath $source -Destination $signed
    $zip = Join-Path $staging 'update.zip'
    & $verifier $signed $zip
    if ($LASTEXITCODE -ne 0 -or !(Test-Path $zip -PathType Leaf)) { throw "The update failed signature verification (exit $LASTEXITCODE); nothing was installed." }
    $package = Join-Path $staging 'package'
    Expand-Archive -LiteralPath $zip -DestinationPath $package
    if (Get-ChildItem $package -Recurse -Force | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }) {
        throw 'Refusing an update package that contains reparse points'
    }
    foreach ($required in @('HoldfastService.exe', 'HoldfastCtl.exe', 'HoldfastUI.exe', 'HoldfastUpdateVerify.exe', 'version.json', 'scripts\Install.ps1')) {
        if (!(Test-Path (Join-Path $package $required) -PathType Leaf)) { throw "Update package is missing $required" }
    }

    # WinSparkle compares the feed's version text, not the package. Compare the
    # package's own build (inside the signed archive) with the installed build,
    # so a replayed older package cannot be installed as an "update".
    $incoming = Get-Content (Join-Path $package 'version.json') -Raw | ConvertFrom-Json
    $installedVersion = Join-Path $destination 'version.json'
    if (Test-Path $installedVersion -PathType Leaf) {
        $installed = Get-Content $installedVersion -Raw | ConvertFrom-Json
        if ([long]$incoming.build -le [long]$installed.build) {
            throw "Refusing build $($incoming.build): build $($installed.build) is already installed."
        }
    }

    # WinSparkle asked the UI to close after launching this script.
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while ((Get-Process HoldfastUI -ErrorAction SilentlyContinue) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 250 }
    Get-Process HoldfastUI -ErrorAction SilentlyContinue | Stop-Process -Force

    Write-Host "Installing Holdfast $($incoming.version) (build $($incoming.build))."
    & (Join-Path $package 'scripts\Install.ps1') -PackageDirectory $package
} catch {
    $failure = $_
} finally {
    # Install.ps1 stops the service while it swaps binaries. Never leave
    # enforcement stopped because an update failed part way.
    $service = Get-Service HoldfastEnforcement -ErrorAction SilentlyContinue
    if ($service -and $service.Status -ne 'Running') {
        try { Start-Service HoldfastEnforcement } catch { Write-Warning "Could not restart HoldfastEnforcement: $_" }
    }
    Stop-Transcript | Out-Null
}
if ($failure) {
    Write-Host "The update was not installed: $failure" -ForegroundColor Red
    Write-Host "Details: $(Join-Path $data 'update.log')"
    Read-Host 'Press Enter to close' | Out-Null
    exit 1
}
# Reopen the UI unelevated, as the signed-in user, through the shell.
Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList ('"' + (Join-Path $destination 'HoldfastUI.exe') + '"')
