# Opt-in smoke test for the arm64 HAP just built on the OHOS release runner.
# Never uninstall the existing app or clear its data.
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$HapPath,
  [Parameter(Mandatory)][string]$Version,
  [string]$DeviceId = $env:MGREAD_OHOS_TEST_DEVICE,
  [string]$Hdc = 'D:/DevEco Studio/sdk/default/openharmony/toolchains/hdc.exe'
)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $HapPath -PathType Leaf)) { throw 'Signed arm64 HAP is missing.' }
if (-not (Test-Path -LiteralPath $Hdc -PathType Leaf)) {
  Write-Warning 'Install test unavailable. The pinned HDC executable was not found.'
  return
}

$devices = @(& $Hdc list targets | ForEach-Object { $_.Trim() } |
  Where-Object { $_ -match '^[a-zA-Z0-9][a-zA-Z0-9._:-]*$' })
if ($LASTEXITCODE -ne 0) { throw 'HDC could not list devices.' }
if ([string]::IsNullOrWhiteSpace($DeviceId) -and $devices.Count -eq 1) { $DeviceId = $devices[0] }
if ([string]::IsNullOrWhiteSpace($DeviceId) -or $DeviceId -notin $devices) {
  Write-Warning "Install test unavailable. Found $($devices.Count) targets and no unambiguous test device."
  return
}
function Invoke-MgReadDeviceCommand {
  param([string[]]$Arguments)
  $output = (& $Hdc -t $DeviceId @Arguments | Out-String)
  if ($LASTEXITCODE -ne 0) { throw "HDC $($Arguments[0]) failed with exit code $LASTEXITCODE." }
  return $output
}

$bundle = 'com.mgread.reader'
$abi = Invoke-MgReadDeviceCommand @('shell', 'param', 'get', 'const.product.cpu.abilist')
if ($abi -notmatch 'arm64') {
  Write-Warning 'Install test unavailable. The connected target did not report arm64 support.'
  return
}
Write-Host "Testing signed HAP $Version SHA256 $((Get-FileHash -LiteralPath $HapPath).Hash)"
$installed = Invoke-MgReadDeviceCommand @('install', '-r', $HapPath)
if ($installed -notmatch 'install bundle successfully') {
  throw "HDC installation failed. $($installed.Substring(0, [Math]::Min($installed.Length, 500)))"
}
$package = Invoke-MgReadDeviceCommand @('shell', 'bm', 'dump', '-n', $bundle)
$versionParts = $Version.Split('+')
if ($versionParts.Count -ne 2 -or
    $package -notmatch ('"versionName"\s*:\s*"' + [regex]::Escape($versionParts[0]) + '"') -or
    $package -notmatch ('"versionCode"\s*:\s*' + [regex]::Escape($versionParts[1]) + '\b')) {
  throw 'Installed package version does not match the current build.'
}
Write-Host "Confirmed installed $bundle $Version"
$started = Invoke-MgReadDeviceCommand @('shell', 'aa', 'start', '-a', 'EntryAbility', '-b', $bundle)
if ($started -notmatch 'start ability successfully') { throw 'EntryAbility failed to start.' }
Start-Sleep -Seconds 10
$processId = Invoke-MgReadDeviceCommand @('shell', 'pidof', $bundle)
if ($processId.Trim() -notmatch '^\d+(\s+\d+)*$') { throw 'The installed app did not remain running for 10 seconds.' }
Write-Host "OHOS_INSTALL_SMOKE_PASSED version=$Version"
