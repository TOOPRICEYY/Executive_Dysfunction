#Requires -RunAsAdministrator
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$destination = Join-Path $env:ProgramFiles 'Holdfast'
$service = Get-Service HoldfastEnforcement -ErrorAction SilentlyContinue
if ($service -and $service.Status -ne 'Stopped') {
    $service.Stop()
    $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(20))
}
$helper = Join-Path $destination 'HoldfastService.exe'
if (Test-Path $helper) {
    & $helper --recover
    if ($LASTEXITCODE -ne 0) { throw 'Owned filter cleanup failed; files retained for recovery.' }
}
if ($service) {
    $service.Dispose() # Do not hold the registration open after sc.exe delete.
    & sc.exe delete HoldfastEnforcement
    if ($LASTEXITCODE -ne 0) { throw 'Service registration removal failed' }
}
# Installed only with the shared interface; its target no longer works without the service.
$shortcutPath = Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'Holdfast.lnk'
if (Test-Path -LiteralPath $shortcutPath) { Remove-Item -LiteralPath $shortcutPath -Force }
Write-Host 'Service removed and owned network filters cleared. Start menu shortcut removed. Binaries, policy and diagnostics retained for recovery.'
