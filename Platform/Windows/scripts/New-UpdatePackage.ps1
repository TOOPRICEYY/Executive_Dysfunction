# Zips a built package for the WinSparkle update feed. Run after
#   scripts\Build.ps1 -SharedUI -BuildNumber <n> -ReleaseUpdates
# then sign and publish the zip on the Mac with Scripts/publish-windows-update.zsh
# (the EdDSA private key never needs to be on Windows). See Docs/AutoUpdates.md.
[CmdletBinding()]
param([ValidateSet('ARM64','x64')][string]$Architecture = 'ARM64')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path $PSScriptRoot -Parent
$package = Join-Path $root "package-$Architecture"
foreach ($required in @('HoldfastService.exe', 'HoldfastCtl.exe', 'HoldfastUI.exe', 'HoldfastUpdateVerify.exe', 'WinSparkle.dll', 'version.json',
        'scripts\Install.ps1', 'scripts\Install-Update.ps1', 'SharedUI\index.html')) {
    if (!(Test-Path (Join-Path $package $required) -PathType Leaf)) { throw "Package is missing $required; build with -SharedUI first." }
}
$version = Get-Content (Join-Path $package 'version.json') -Raw | ConvertFrom-Json
if ([long]$version.build -le 0) { throw 'Build with -BuildNumber set to the next release number (WinSparkle compares it).' }
$output = Join-Path $root 'updates'
New-Item -ItemType Directory -Path $output -Force | Out-Null
$zip = Join-Path $output "Holdfast-Windows-$Architecture-$($version.version)-$($version.build).zip"
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path (Join-Path $package '*') -DestinationPath $zip
Write-Host "Update package: $zip"
Write-Host 'Copy it to the Mac and run Scripts/publish-windows-update.zsh on it; that wraps it in the signed .hfupdate file the updater accepts.'
