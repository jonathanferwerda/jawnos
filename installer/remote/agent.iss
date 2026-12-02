; JawnOS Remote Agent - Inno Setup 6 script.
;
; An agent-only installer for a customer who has no JawnOS of their own. It
; installs exactly two programs - the remote agent and its launcher - adds the
; one inbound UDP firewall rule the agent's ICE socket needs, and a Start-menu
; shortcut to the launcher. It does NOT install JawnOS: no Perl runtime, no
; database, no 1.19 GB tree. The customer only ever runs remote-agent.exe, which
; the launcher starts with a switch room and a one-use pass redeemed from an
; invite code.
;
; Build the two executables first (see build.ps1), then compile:
;   iscc /DAgentPayloadDir=<staged> installer\remote\agent.iss
; For a signed build, add the test (or CA) certificate:
;   iscc /DAgentPayloadDir=<staged> /DUseSign /Sjawnos=<signtool command> installer\remote\agent.iss
;
; PrivilegesRequired=admin because the firewall rule is machine-wide and the
; install is per-machine under Program Files. A remote-access agent that a
; customer grants once may ask for one UAC prompt; a per-user install could not
; add the rule at all. The uninstall removes the rule and every file it added.

#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif

#ifndef AgentPayloadDir
  #define AgentPayloadDir "payload"
#endif

[Setup]
AppId={{B1F2C3D4-5E6F-4A7B-8C9D-0E1F2A3B4C5D}
AppName=JawnOS Remote Agent
AppVersion={#AppVersion}
AppVerName=JawnOS Remote Agent {#AppVersion}
AppPublisher=JawnOS
DefaultDirName={autopf}\JawnOS Remote Agent
DefaultGroupName=JawnOS Remote Agent
DisableProgramGroupPage=yes
DisableDirPage=yes
; One machine-wide install so the firewall rule and the Program Files tree are
; consistent for every user who may need to reach this machine.
PrivilegesRequired=admin
ArchitecturesAllowed=x64
ArchitecturesInstallIn64BitMode=x64
OutputDir={#AgentPayloadDir}\..\dist
OutputBaseFilename=JawnOS-Remote-Agent-{#AppVersion}-Setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
; The agent is a background/console program; Restart Manager cannot close it
; mid-session, so the uninstall is the only thing that stops it.
CloseApplications=no
RestartApplications=no
UninstallDisplayName=JawnOS Remote Agent
UninstallDisplayIcon={app}\remote-agent.exe

; Sign the setup and the uninstaller when a certificate is supplied. The
; SignTool command itself is defined on the iscc command line
; (/Sjawnos=...), so the script carries no secret and a certificate swap is a
; build-script change, not an .iss edit. Without /DUseSign the build is unsigned
; (the SmartScreen warning is expected; see docs/remote-agent-installer.md).
#ifdef UseSign
SignTool=jawnos
SignedUninstaller=yes
#endif

[Files]
; The agent and the launcher only. Everything else in the payload folder is
; ignored: this installer must never carry the JawnOS tree.
Source: "{#AgentPayloadDir}\remote-agent.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#AgentPayloadDir}\jawnos-remote-launcher.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#AgentPayloadDir}\README.txt"; DestDir: "{app}"; Flags: ignoreversion isreadme

[Icons]
; Two Start-menu entries. "JawnOS Remote Help" is the customer-initiated
; flow: it mints a one-use code at the public switch and shows it, and the
; customer reads it to the person helping them. "JawnOS Remote Agent" is the
; older launcher/invite path, kept for the one-off website build and the
; per-token download. Neither has a desktop icon or autostart.
Name: "{group}\JawnOS Remote Help"; Filename: "{app}\remote-agent.exe"; Parameters: "--help"; WorkingDir: "{app}"; Comment: "Get remote help: show a one-use code to the person helping you"
Name: "{group}\JawnOS Remote Agent"; Filename: "{app}\jawnos-remote-launcher.exe"; WorkingDir: "{app}"; Comment: "Connect to a remote House with an invite code"

[Run]
; The one machine-wide step: an inbound UDP allow rule for the agent program on
; every profile, because a laptop may be on a public network when the House
; reaches its ICE socket. `netsh` is used (not New-NetFirewallRule) so it works
; on every Windows edition without the NetSecurity module. The name is quoted
; because it has spaces. A failure is reported, not fatal: the agent still runs
; if Windows already allows it.
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""JawnOS Remote Agent"""; Flags: runhidden; StatusMsg: "Preparing the firewall rule ..."
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall add rule name=""JawnOS Remote Agent"" dir=in action=allow program=""{app}\remote-agent.exe"" enable=yes profile=any protocol=udp"; Flags: runhidden; StatusMsg: "Allowing the remote agent through the firewall ..."

[UninstallRun]
; Remove the rule by name before the files go. RunOnceId keeps a resumed
; uninstall from repeating either step.
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""JawnOS Remote Agent"""; Flags: runhidden; RunOnceId: "RemoveAgentFirewall"

[UninstallDelete]
; Inno removes the files it installed; these clean the folder it created.
Type: filesandordirs; Name: "{app}"

[Code]
// A short, honest confirmation: the installer adds exactly the rule it names.
procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssDone then
    MsgBox('JawnOS Remote Agent is installed.' + #13#10#13#10 +
           'For remote help, open "JawnOS Remote Help" from the Start menu and read ' +
           'the code to the person helping you. They enter it in JawnOS, and you ' +
           'approve "Allow remote control" before anything is shared.' + #13#10#13#10 +
           'The "JawnOS Remote Agent" entry connects with an invite code from a House. ' +
           #13#10#13#10 +
           'Uninstalling removes the program and its "JawnOS Remote Agent" firewall rule.',
           mbInformation, MB_OK);
end;
