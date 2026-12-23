<#
.SYNOPSIS
  Build and optionally sign the agent-only JawnOS Remote Agent installer.

.DESCRIPTION
  Stages remote-agent.exe and jawnos-remote-launcher.exe into a payload folder,
  writes the short README the customer sees, and runs Inno Setup (iscc) to
  produce JawnOS-Remote-Agent-<version>-Setup.exe.

  This installer is deliberately small: it carries the agent and its launcher
  only. It must never bundle the 1.19 GB JawnOS tree.

  The launcher is a Rust crate (../remote/launcher). The agent is the Rust crate
  in ../remote/agent. Both are built here with cargo unless prebuilt files are
  passed; pass -AgentExe and -LauncherExe to stage existing binaries.

.PARAMETER AgentExe
  Path to a prebuilt remote-agent.exe for Windows x64. If omitted, the agent
  is built from ../remote/agent with cargo.

.PARAMETER LauncherExe
  Path to a prebuilt jawnos-remote-launcher.exe. If omitted, the launcher is
  built from ../remote/launcher with cargo.

.PARAMETER Version
  The installer's version (default: the repo VERSION file, else 0.1.0).

.PARAMETER Sign
  Sign the setup and the uninstaller. Supply -CertThumbprint (a certificate in
  the machine or user "My" store, with its private key) or -PfxPath/-PfxPassword.

.EXAMPLE
  # test-signed build with the JawnOS Test Signing cert already in the store
  powershell -ExecutionPolicy Bypass -File installer\remote\build.ps1 `
      -AgentExe dist\remote-agent.exe -Sign `
      -CertThumbprint '<thumbprint of CN=JawnOS Test Signing>'

.NOTES
  The test certificate (CN=JawnOS Test Signing) proves the signing path, not
  who built the file: Windows still reports an untrusted publisher because the
  chain ends at a certificate nobody trusts. The customer's warning is expected.
  Real trust needs a CA-issued OV/EV certificate (or Azure Trusted Signing /
  SignPath); once it is in the store, the same -CertThumbprint command signs
  with it and nothing in the .iss changes.
#>
[CmdletBinding()]
param(
    [string]$AgentExe,
    [string]$LauncherExe,
    [string]$Version,
    [string]$PayloadDir,
    [string]$OutDir,
    [switch]$Sign,
    [string]$CertThumbprint,
    [string]$PfxPath,
    [string]$PfxPassword,
    [string]$TimestampUrl = 'http://timestamp.digicert.com',
    [string]$Iscc = 'iscc'
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $PSCommandPath
$repoRoot = Resolve-Path (Join-Path $scriptDir '..\..')
$remoteDir = Join-Path $repoRoot 'remote'

if (-not $Version) {
    $versionFile = Join-Path $repoRoot 'VERSION'
    if (Test-Path -LiteralPath $versionFile) {
        $Version = (Get-Content -Raw $versionFile).Trim()
    } else {
        $Version = '0.1.0'
    }
}
if (-not $PayloadDir) { $PayloadDir = Join-Path $env:TEMP ('jawnos-agent-payload-' + $Version) }
if (-not $OutDir) { $OutDir = Join-Path $repoRoot 'dist' }

if ($AgentExe -and -not (Test-Path -LiteralPath $AgentExe)) {
    throw "Agent executable not found: $AgentExe"
}
if ($LauncherExe -and -not (Test-Path -LiteralPath $LauncherExe)) {
    throw "Launcher executable not found: $LauncherExe"
}

# --- build the two executables when not given prebuilt copies -----------------

if (-not $AgentExe) {
    Write-Host 'Building the agent (cargo build --release) ...'
    Push-Location (Join-Path $remoteDir 'agent')
    try {
        cargo build --release
        if ($LASTEXITCODE -ne 0) { throw 'cargo build for the agent failed.' }
    } finally {
        Pop-Location
    }
    $AgentExe = Join-Path $remoteDir 'agent\target\release\remote-agent.exe'
    if (-not (Test-Path -LiteralPath $AgentExe)) { throw "The agent did not build: $AgentExe" }
}

if (-not $LauncherExe) {
    Write-Host 'Building the launcher (cargo build --release) ...'
    Push-Location (Join-Path $remoteDir 'launcher')
    try {
        cargo build --release
        if ($LASTEXITCODE -ne 0) { throw 'cargo build for the launcher failed.' }
    } finally {
        Pop-Location
    }
    $LauncherExe = Join-Path $remoteDir 'launcher\target\release\jawnos-remote-launcher.exe'
    if (-not (Test-Path -LiteralPath $LauncherExe)) { throw "The launcher did not build: $LauncherExe" }
}

# --- stage the two executables ---------------------------------------------

New-Item -ItemType Directory -Force -Path $PayloadDir | Out-Null
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

Copy-Item -LiteralPath $AgentExe -Destination (Join-Path $PayloadDir 'remote-agent.exe') -Force
Copy-Item -LiteralPath $LauncherExe -Destination (Join-Path $PayloadDir 'jawnos-remote-launcher.exe') -Force

# --- the README the customer sees ------------------------------------------

$readme = @"
JawnOS Remote Agent $Version

This installs two programs: the remote agent (remote-agent.exe) and its
launcher (jawnos-remote-launcher.exe). It does not install JawnOS.

Remote help (customer-initiated):
  1. Open "JawnOS Remote Help" from the Start menu. The app asks the public
     switch for a one-time code and shows it.
  2. Read the code to the person helping you. Only give it to someone you
     called. They enter it in JawnOS.
  3. When they join, a window asks "Allow remote control from <House>?".
     Nothing is shared until you press "Allow remote control".
  4. Press Stop (or close the window) at any time to end the session.

  Each launch makes a new code. If the app says the code can only be used
  once, open the app again for a new one.

Connecting with an invite code from a House (the older path):
  1. Open "JawnOS Remote Agent" from the Start menu.
  2. Type the eight-character invite code the operator gave you, and the
     House address it came from, then press Enter.
  3. Approve the agent's consent window.

The installer added one inbound UDP firewall rule named "JawnOS Remote Agent"
so a House can reach this machine's session. Uninstalling removes the rule
and these files.

Windows may warn that the publisher is unknown. That is expected until the
installer is signed by a certificate authority; it is not a sign of a bad
download. Verify the file's SHA-256 against the value the operator published.
"@
Set-Content -LiteralPath (Join-Path $PayloadDir 'README.txt') -Value $readme -Encoding UTF8

# --- compile ----------------------------------------------------------------

$iss = Join-Path $scriptDir 'agent.iss'
$isccArgs = @(
    "/DAgentPayloadDir=$PayloadDir",
    "/DAppVersion=$Version",
    "/O$OutDir"
)

if ($Sign) {
    if (-not $CertThumbprint -and -not $PfxPath) {
        throw 'Signing needs -CertThumbprint (a store certificate with its private key) or -PfxPath (and -PfxPassword).'
    }
    # The SignTool command Inno runs. $f is Inno's placeholder for the file to
    # sign, so the command signs whatever Inno hands it (the setup, then the
    # uninstaller). signtool with /a picks the matching certificate.
    if ($PfxPath) {
        if (-not (Test-Path -LiteralPath $PfxPath)) { throw "PFX not found: $PfxPath" }
        $signCmd = "signtool sign /fd sha256 /tr $TimestampUrl /td sha256 /f ""$PfxPath"" /p ""$PfxPassword"" `$f"
    } else {
        $signCmd = "signtool sign /fd sha256 /tr $TimestampUrl /td sha256 /sha1 $CertThumbprint `$f"
    }
    $isccArgs += '/DUseSign'
    $isccArgs += "/Sjawnos=$signCmd"
}

$isccArgs += $iss

Write-Host "Compiling $iss ..."
& $Iscc @isccArgs
if ($LASTEXITCODE -ne 0) { throw "iscc failed with exit $LASTEXITCODE" }

$setup = Join-Path $OutDir ("JawnOS-Remote-Agent-$Version-Setup.exe")
if (Test-Path -LiteralPath $setup) {
    $hash = (Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash.ToLower()
    Write-Host "Built $setup"
    Write-Host "SHA-256 $hash"
    if ($Sign) {
        $sig = Get-AuthenticodeSignature -LiteralPath $setup
        Write-Host "Signature status: $($sig.Status)"
        if ($sig.Status -ne 'Valid') {
            Write-Warning "The signature is not trusted (a test certificate always shows this): $($sig.StatusMessage)"
        }
    }
} else {
    throw "iscc reported success but $setup is missing."
}
