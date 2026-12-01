# JawnOS firewall rules - the one place that names them.
#
# Two program-scoped rules, both added and removed here:
#
#   JawnOS               the bundled perl.exe on the private profile. Not a
#                        port rule: the manager and every worker run from that
#                        one image, so LAN discovery and peer traffic are
#                        allowed for this install only.
#   JawnOS Remote Agent  remote-agent.exe, inbound UDP on every profile. The
#                        agent dials out, but its WebRTC ICE socket receives
#                        the viewer's packets, so Windows drops them without an
#                        inbound allowance. The agent runs unprivileged and
#                        cannot add the rule itself.
#
# install.ps1 calls this during a first run, uninstall.ps1 calls it with
# -Remove, and the Inno Setup wrapper calls it with -Elevate because a per-user
# install has no administrator rights. The self-elevation is deliberate: a
# cancelled UAC prompt leaves the install working locally instead of failing it.
#
# The remote agent is optional in the bundle. The script looks for it at
# runtime\tools\remote-agent.exe (the bundle's PATH tool directory) and at the
# install root, or at -AgentExe when the caller names it. When it is absent the
# rule is left alone and the install still succeeds.

[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'JawnOS'),
    [string]$AgentExe,
    [switch]$Remove,
    [switch]$Elevate,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

function Note {
    param([string]$Message)
    if (-not $Quiet) { Write-Host $Message }
}

function Test-Elevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# --- optional self-elevation ------------------------------------------------

# The Setup.exe is a per-user install (PrivilegesRequired=lowest), so the rules
# are the only machine-wide step. -Elevate re-runs this script through UAC and
# forwards the verdict. A refusal is a warning, never a failed install.

if ($Elevate -and -not (Test-Elevated)) {
    $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -InstallDir "' + $InstallDir + '"'
    if ($AgentExe) { $argLine += ' -AgentExe "' + $AgentExe + '"' }
    if ($Remove) { $argLine += ' -Remove' }
    if ($Quiet) { $argLine += ' -Quiet' }
    try {
        $child = Start-Process -FilePath $powershell -ArgumentList $argLine -Verb RunAs -Wait -PassThru -ErrorAction Stop
        exit $child.ExitCode
    } catch {
        if (-not $Quiet) {
            Write-Warning 'Administrator rights were not granted; the JawnOS firewall rules were not changed. JawnOS still works on this machine.'
        }
        exit 1
    }
}

# --- the rules --------------------------------------------------------------

function Invoke-Netsh {
    param([string[]]$NetshArgs)
    try {
        $proc = Start-Process -FilePath 'netsh.exe' -ArgumentList $NetshArgs -Wait -NoNewWindow -PassThru -ErrorAction Stop
        return $proc.ExitCode
    } catch {
        return 1
    }
}

$ruleName = 'JawnOS'
$agentRuleName = 'JawnOS Remote Agent'

# Start-Process joins -ArgumentList with spaces and adds no quotes of its own,
# so a rule name with a space in it must carry its quotes here. Without them
# netsh reads `name=JawnOS` plus two stray words: it adds the rule under the
# truncated name and the delete below fails with a usage error.
$ruleArg = 'name="' + $ruleName + '"'
$agentRuleArg = 'name="' + $agentRuleName + '"'

# Delete first so a reinstall or upgrade replaces the program path instead of
# accumulating a second rule. On -Remove this is the removal.
$deleteCode = Invoke-Netsh @('advfirewall', 'firewall', 'delete', 'rule', $ruleArg)
$agentDeleteCode = Invoke-Netsh @('advfirewall', 'firewall', 'delete', 'rule', $agentRuleArg)

if ($Remove) {
    if ($deleteCode -eq 0) {
        Note 'Removed the JawnOS firewall rule.'
    } else {
        Note 'No JawnOS firewall rule was removed (it may already be gone, or an elevated prompt is needed).'
    }
    if ($agentDeleteCode -eq 0) {
        Note 'Removed the JawnOS Remote Agent firewall rule.'
    } else {
        Note 'No JawnOS Remote Agent firewall rule was removed.'
    }
    exit 0
}

$perl = Join-Path $InstallDir 'runtime\perl\bin\perl.exe'
if (-not (Test-Path -LiteralPath $perl)) {
    throw "The firewall rule needs the bundled perl.exe, and it is missing: $perl"
}

$programArg = 'program="' + $perl + '"'
$code = Invoke-Netsh @(
    'advfirewall', 'firewall', 'add', 'rule', $ruleArg, 'dir=in',
    'action=allow', $programArg, 'enable=yes', 'profile=private'
)
if ($code -ne 0) {
    throw "Could not add the JawnOS firewall rule (exit $code). Run from an elevated prompt, or allow perl.exe when Windows asks."
}

Note 'Firewall rule added for the private profile.'

# The agent is a separate optional program. Its ICE socket is UDP, so the rule
# is narrower than the perl rule and covers every profile: a laptop may be on a
# public network when the House reaches it.
$agentCandidates = @()
if ($AgentExe) { $agentCandidates += $AgentExe }
$agentCandidates += (Join-Path $InstallDir 'runtime\tools\remote-agent.exe')
$agentCandidates += (Join-Path $InstallDir 'remote-agent.exe')
$agent = $agentCandidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1

if ($agent) {
    $agentProgramArg = 'program="' + $agent + '"'
    $agentCode = Invoke-Netsh @(
        'advfirewall', 'firewall', 'add', 'rule', $agentRuleArg, 'dir=in',
        'action=allow', $agentProgramArg, 'enable=yes', 'profile=any', 'protocol=udp'
    )
    if ($agentCode -eq 0) {
        Note 'Firewall rule added for remote-agent.exe (inbound UDP, all profiles).'
    } else {
        Write-Warning "Could not add the JawnOS Remote Agent firewall rule (exit $agentCode). Run from an elevated prompt; until then the remote screen connects only if Windows already allows this program."
    }
} else {
    Note 'The remote agent is not installed here; its inbound rule was not changed.'
}

exit 0
