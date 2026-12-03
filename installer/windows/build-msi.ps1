<#
  Build the per-user JawnOS MSI from a payload staged by build-portable.ps1.

    powershell -ExecutionPolicy Bypass -File installer\windows\build-msi.ps1
    powershell -ExecutionPolicy Bypass -File installer\windows\build-msi.ps1 `
        -PayloadDir C:\winxfer\inno\dist -WixDir C:\winxfer\wix314b -OutDir releases

  The payload is the same tree the Inno Setup wrapper installs:
  dist\JawnOS-<version>\{app,runtime,webview,install.ps1,...}. WiX 3.14's
  portable binaries are enough; no .NET SDK, Visual Studio or Inno Setup is
  needed. The MSI owns the files and shortcuts; install.ps1/uninstall.ps1 are
  the same scripts the Setup.exe uses.
#>
[CmdletBinding()]
param(
    [string]$PayloadDir,
    [string]$OutDir,
    [string]$WixDir = $env:WIX_DIR,
    [string]$AppVersion
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$repo = Split-Path -Parent (Split-Path -Parent $here)

if (-not $PayloadDir) { $PayloadDir = Join-Path $repo 'dist' }
if (-not $OutDir) { $OutDir = Join-Path $repo 'releases' }
if (-not $AppVersion) {
    $versionFile = Join-Path $repo 'VERSION'
    if (Test-Path -LiteralPath $versionFile) {
        $AppVersion = (Get-Content -LiteralPath $versionFile -Raw).Trim()
    }
    else {
        throw 'VERSION not found; pass -AppVersion'
    }
}

$payload = Join-Path $PayloadDir "JawnOS-$AppVersion"
if (-not (Test-Path -LiteralPath $payload)) { throw "payload not found: $payload" }

if (-not $WixDir) {
    foreach ($candidate in @(
        'C:\winxfer\wix314b',
        'C:\winxfer\wix314',
        (Join-Path $env:ProgramFiles 'WiX Toolset v3.14\bin')
    )) {
        if (Test-Path -LiteralPath (Join-Path $candidate 'candle.exe')) { $WixDir = $candidate; break }
    }
}
if (-not $WixDir) { throw 'WiX not found; pass -WixDir or set WIX_DIR' }

$heat = Join-Path $WixDir 'heat.exe'
$candle = Join-Path $WixDir 'candle.exe'
$light = Join-Path $WixDir 'light.exe'
foreach ($tool in @($heat, $candle, $light)) {
    if (-not (Test-Path -LiteralPath $tool)) { throw "missing $tool" }
}

$work = Join-Path ([IO.Path]::GetTempPath()) "jawnos-msi-$AppVersion"
New-Item -ItemType Directory -Force -Path $work | Out-Null
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$mainWxs = Join-Path $here 'jawnos.wxs'
$payloadWxs = Join-Path $work 'payload.wxs'
$mainObj = Join-Path $work 'jawnos.wixobj'
$payloadObj = Join-Path $work 'payload.wixobj'
$msi = Join-Path $OutDir "JawnOS-$AppVersion.msi"

Write-Host "Harvesting $payload ..."
& $heat dir $payload -cg Payload -dr INSTALLDIR -gg -g1 -sfrag -sreg -scom -srd -var var.PayloadDir -out $payloadWxs
if ($LASTEXITCODE -ne 0) { throw "heat failed ($LASTEXITCODE)" }

Write-Host 'Compiling the package ...'
& $candle -dAppVersion=$AppVersion -dPayloadDir=$payload -out $mainObj $mainWxs
if ($LASTEXITCODE -ne 0) { throw "candle (main) failed ($LASTEXITCODE)" }
& $candle -dPayloadDir=$payload -out $payloadObj $payloadWxs
if ($LASTEXITCODE -ne 0) { throw "candle (payload) failed ($LASTEXITCODE)" }

Write-Host 'Linking ...'
& $light -out $msi $mainObj $payloadObj
if ($LASTEXITCODE -ne 0) { throw "light failed ($LASTEXITCODE)" }

$size = (Get-Item -LiteralPath $msi).Length
Write-Host ("MSI: {0} ({1:N0} bytes)" -f $msi, $size)
