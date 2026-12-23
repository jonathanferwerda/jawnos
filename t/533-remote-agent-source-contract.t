# tests-for: remote/agent/
# covers:    docs/remote-desktop-protocol.md — the agent's pure half (hello/welcome,
#            the 16-byte Motion JPEG header, clamps, key specs and the injection plan)
#            must pass on the build host, and --check must print the conformance vector.

use strict;
use warnings;

use FindBin;
use Test::More;

my $root = "$FindBin::Bin/..";

# The Windows endpoint cannot add its own inbound rule from an unprivileged
# session, so it must at least name the rule and the command when it is missing.
my $agent_main = do {
	open my $fh, '<', "$root/remote/agent/src/main.rs" or die "read agent main: $!\n";
	local $/;
	<$fh>;
};
like( $agent_main, qr/JawnOS Remote Agent/, 'the agent names the firewall rule it needs' );
like( $agent_main, qr/protocol=udp/, 'and prints the inbound UDP rule' );

# str0m 0.26 is sans-I/O and does no TURN allocation, so the agent runs its own
# client (`src/turn.rs`): it allocates the room's `turn:` relay, adds a relayed
# candidate, and still names a URL it could not allocate.
my $agent_webrtc = do {
	open my $fh, '<', "$root/remote/agent/src/webrtc.rs" or die "read agent webrtc: $!\n";
	local $/;
	<$fh>;
};
like( $agent_webrtc, qr/Candidate::relayed/,
	'the agent adds a relayed candidate to str0m' );
like( $agent_webrtc, qr/no TURN relay allocated/,
	'an unallocated relay URL is still named instead of failing silently' );
like( $agent_webrtc, qr/fn turn_urls/, 'the TURN URLs are collected, not dropped silently' );
like( $agent_webrtc, qr/fn is_turn_url/, 'a turn:/turns: URL is recognised' );
like( $agent_webrtc, qr/fn find_turn_configs/,
	'the agent tries every relay transport, UDP then TCP then TLS' );
like( $agent_webrtc, qr/fn is_mdns_candidate/,
	'an mDNS/non-literal ICE candidate is recognised' );
like( $agent_webrtc, qr/ignoring remote candidate/,
	'a candidate str0m cannot parse is ignored, not fatal' );
like( $agent_webrtc, qr/FLUSH_CHUNKS_PER_TURN/,
	'picture chunks are flushed in bounded turns' );
like( $agent_webrtc, qr/flush_wait/,
	'a picture backlog wakes the loop so input is polled between turns' );

# The TURN client itself: one relay allocation and the long-term-credential
# handshake, without a credential ever reaching a log line. The relay can ride
# UDP, TCP or TLS to the server; the relay to peers stays UDP.
my $agent_turn = do {
	open my $fh, '<', "$root/remote/agent/src/turn.rs" or die "read agent turn: $!\n";
	local $/;
	<$fh>;
};
like( $agent_turn, qr/REQUESTED_TRANSPORT/, 'the client asks for a UDP relay' );
like( $agent_turn, qr/enum TurnTransport/, 'UDP, TCP and TLS are distinct client-server transports' );
like( $agent_turn, qr/TurnUrl::parse|fn parse/, 'turn:/turns: and ?transport= are parsed' );
like( $agent_turn, qr/fn frame_length/,
	'a stream frame is delimited by the STUN/ChannelData length' );
like( $agent_turn, qr/fn tls_connector/, 'turns: verifies the server certificate by default' );
like( $agent_turn, qr/danger_accept_invalid_certs/,
	'and an explicit insecure switch is the only way around it' );
like( $agent_turn, qr/fn long_term_key/, 'long-term credentials are keyed, not replayed' );
like( $agent_turn, qr/METHOD_CHANNEL_BIND/, 'channels are bound for peer traffic' );
unlike( $agent_turn, qr/eprintln!.*credential/, 'a credential is never logged' );

# §10.1 certificate pinning: --turn-pin is the SHA-256 of the leaf DER, checked
# after the handshake. A mismatch is named and carries no credential.
like( $agent_turn, qr/fn parse_pin_hex/, 'a --turn-pin value is parsed as hex' );
like( $agent_turn, qr/sha2/, 'the certificate pin is SHA-256' );
like( $agent_turn, qr/Sha256/, 'the leaf certificate DER is hashed with Sha256' );
like( $agent_turn, qr/fn check_pin/, 'a pin is compared with the leaf certificate' );
like( $agent_turn, qr/TURN TLS certificate pin mismatch/, 'a pin mismatch is named' );
like( $agent_turn, qr/peer_certificate/, 'the leaf comes from the completed handshake' );
like( $agent_turn, qr/to_der/, 'and is hashed in its DER form' );

# §7 of the contract — the customer side: consent before joining, a visible
# indicator, and a local Stop that works without the viewer. The wording and
# the name resolution are pure (`src/consent.rs`); the window is `src/ui.rs`.
my $agent_consent = do {
	open my $fh, '<', "$root/remote/agent/src/consent.rs" or die "read agent consent: $!\n";
	local $/;
	<$fh>;
};
like( $agent_consent, qr/fn prompt_text/, 'the agent asks for consent' );
like( $agent_consent, qr/view and control this screen/,
	'and the question is about viewing and controlling the screen' );
like( $agent_consent, qr/fn session_name/,
	'the house and room come from the room URL and the hello subject' );
like( $agent_consent, qr/fn percent_decode/,
	'a percent-encoded handle or room is shown decoded' );
like( $agent_consent, qr/LOCAL_STOP_REASON/, 'the local Stop has its own stop reason' );
like( $agent_consent, qr/consent skipped \(--consent=none\)/,
	'--consent=none joins without asking, and says so' );
like( $agent_consent, qr/fn ask\(/, 'consent is asked before dialing' );
like( $agent_consent, qr/fn indicator\(/, 'the indicator is opened after joining' );
like( $agent_consent, qr/consent prompt needs a Windows desktop/,
	'an explicit prompt off Windows is refused, not silently skipped' );
like( $agent_consent, qr/fn wait_stop/, 'the loop can await the local Stop without blocking' );

my $agent_ui = do {
	open my $fh, '<', "$root/remote/agent/src/ui.rs" or die "read agent ui: $!\n";
	local $/;
	<$fh>;
};
like( $agent_ui, qr/MessageBoxW/, 'consent is a native Windows message box' );
like( $agent_ui, qr/MB_DEFBUTTON2/, 'and the default button is Deny' );
like( $agent_ui, qr/w!\("Stop"\)/, 'the indicator has a Stop button' );
like( $agent_ui, qr/WS_EX_TOPMOST/, 'the indicator stays on top of other windows' );
like( $agent_ui, qr/WM_COMMAND/, 'the button press is handled' );
like( $agent_ui, qr/fn press_stop/, 'and becomes the local stop' );

my $agent_room2 = do {
	open my $fh, '<', "$root/remote/agent/src/room.rs" or die "read agent room: $!\n";
	local $/;
	<$fh>;
};
like( $agent_room2, qr/LocalSession::ask/,
	'consent is asked before the room is dialled' );
like( $agent_room2, qr/LocalSession::indicator/,
	'the indicator is opened once the room is joined' );
like( $agent_room2, qr/Incoming::LocalStop/,
	'the room loop wakes on the local Stop' );
like( $agent_room2, qr/LOCAL_STOP_REASON/,
	'and leaves through the ordinary cleanup with its own reason' );
like( $agent_room2, qr/\{"type": "bye"\}/, 'leaving the room sends bye' );
like( $agent_room2, qr/CloseCode::Normal/, 'and closes the room normally' );
like( $agent_room2, qr/local\.close\(\)/, 'the indicator is removed when the session ends' );

# The flags that keep automation headless are parsed and documented.
my $agent_main2 = do {
	open my $fh, '<', "$root/remote/agent/src/main.rs" or die "read agent main: $!\n";
	local $/;
	<$fh>;
};
like( $agent_main2, qr/"--consent"/, '--consent is a flag' );
like( $agent_main2, qr/"--headless"/, '--headless is the same as --consent=none' );
like( $agent_main2, qr/"--selftest"/, '--selftest is a flag' );
like( $agent_main2, qr/"--turn-pin"/, '--turn-pin is a flag' );
like( $agent_main2, qr/tls_pin/, 'the pin is passed into the TURN options' );
like( $agent_main2, qr/--turn-insecure given; ignoring --turn-pin/,
	'--turn-insecure wins over a pin and says so once' );
like( $agent_webrtc, qr/tls_pin/, 'TurnOptions carries the certificate pin' );

# §5 clipboard — text implemented end to end; images are named as absent.
my $agent_protocol = do {
	open my $fh, '<', "$root/remote/agent/src/protocol.rs" or die "read agent protocol: $!\n";
	local $/;
	<$fh>;
};
like( $agent_protocol, qr/"clipboard"/, 'the hello caps include a clipboard cap' );
like( $agent_protocol, qr/fn caps\(/, 'caps are computed from what the build can service' );

my $agent_clipboard = do {
	open my $fh, '<', "$root/remote/agent/src/clipboard.rs" or die "read agent clipboard: $!\n";
	local $/;
	<$fh>;
};
like( $agent_clipboard, qr/pub trait ClipboardBackend/, 'the clipboard has a testable backend trait' );
like( $agent_clipboard, qr/MAX_CLIPBOARD_TEXT_BYTES/, 'the text cap is named' );
like( $agent_clipboard, qr/1024 \* 1024/, 'the text cap is one MiB' );
like( $agent_clipboard, qr/fn dispatch_batch/, 'one shared dispatch answers both input paths' );
like(
	$agent_clipboard,
	qr/image clipboard is not available in this build/,
	'an image clipboard is named as not carried, not silently ignored'
);
unlike(
	$agent_clipboard,
	qr/"clipboard is not available in this build"/,
	'the old text-not-available path is gone'
);
unlike( $agent_main, qr/clipboard is not available in this build/,
	'--serve no longer answers every clipboard event as unavailable' );
unlike( $agent_room2, qr/clipboard is not available in this build/,
	'the room loop no longer answers every clipboard event as unavailable' );
like( $agent_main, qr/clipboard::dispatch_batch/, '--serve routes input through the shared clipboard dispatch' );
like( $agent_room2, qr/clipboard::dispatch_batch/, 'the room loop routes input through it too' );

# §7 local-input yield — a real policy and both run loops use it.
my $agent_lib = do {
	open my $fh, '<', "$root/remote/agent/src/lib.rs" or die "read agent lib: $!\n";
	local $/;
	<$fh>;
};
like( $agent_lib, qr/pub mod clipboard/, 'the clipboard is a testable module' );
like( $agent_lib, qr/pub mod local_input/, 'the local-input yield is a testable module' );
like( $agent_lib, qr/pub mod selftest/, 'the selftest checks are a testable module' );

my $agent_selftest = do {
	open my $fh, '<', "$root/remote/agent/src/selftest.rs" or die "read agent selftest: $!\n";
	local $/;
	<$fh>;
};
like( $agent_selftest, qr/fn check_frame_header/, 'the §9 frame header is a pure check' );
like( $agent_selftest, qr/fn check_input_batch/, 'the §9 input batch is a pure check' );
like( $agent_selftest, qr/fn check_chunk_json/, 'the §10.4 JSON vector is a pure check' );
like( $agent_selftest, qr/fn check_chunk_picture/, 'the §10.4 picture vector is a pure check' );
like( $agent_selftest, qr/fn pure_checks/, 'the pure checks are collected for --selftest' );

my $agent_local_input = do {
	open my $fh, '<', "$root/remote/agent/src/local_input.rs" or die "read agent local_input: $!\n";
	local $/;
	<$fh>;
};
like( $agent_local_input, qr/GetLastInputInfo/, 'Windows local input comes from GetLastInputInfo' );
like( $agent_local_input, qr/YIELD_THRESHOLD/, 'the yield threshold is named' );
like( $agent_local_input, qr/500/, 'and is 500 ms' );
like( $agent_local_input, qr/fn should_yield/, 'the policy and its boundary cases are testable' );
like( $agent_local_input, qr/LocalActivity/, 'the last-local-input timestamp is a pure type' );
like( $agent_main, qr/local_input\.should_yield/, '--serve checks the yield policy before injecting' );
like( $agent_room2, qr/room_closed/, 'the room loop remembers a closed signaling socket' );
like( $agent_room2, qr/if !room_closed/, 'a closed room socket is not polled again' );
like($agent_room2, qr/Incoming::Idle/, 'the data channel still has an idle deadline');
like($agent_room2, qr/data channel carries the session/, 'the close is named as non-fatal');
like( $agent_room2, qr/local_input\s*\.\s*should_yield/s, 'the room loop checks it too' );
like(
	$agent_clipboard,
	qr/if yield_local \{\s*injector\.release\(\);/s,
	'local activity lifts held input before the dropped events, so nothing stays pressed'
);

# Customer-initiated remote help. The app mints one anonymous code at the
# public switch, shows it, and holds capture and input until the customer
# answers Allow. Nothing here may print the code, the pass or the grant.
my $agent_help = do {
	open my $fh, '<', "$root/remote/agent/src/help.rs" or die "read agent help: $!\n";
	local $/;
	<$fh>;
};
like( $agent_help, qr{/v1/remote/help}, 'the help mint is the public switch path' );
like( $agent_help, qr/DEFAULT_SWITCH.*thejunderground\.com/s,
	'the default switch is thejunderground.com, overridable for tests' );
like( $agent_help, qr/fn parse_help_mint/,
	'the mint reply names the code, room and one-use pass' );
like( $agent_help, qr/fn fetch_help_mint/,
	'the mint reuses the session transport before the runtime' );
like( $agent_help, qr/Read this code to the person helping you/,
	'the code window tells the customer to read the code to the helper' );
like( $agent_help, qr/Only give it to someone you called/,
	'and only to someone the customer called' );
like( $agent_help, qr/Allow remote control/,
	'the Allow window uses the literal Allow remote control button' );
like( $agent_help, qr/fn house_name/,
	"the House's name comes from the switch's join/hello frame" );
like( $agent_help, qr/open the app again/i,
	'a one-use failure sends the customer back to the app for a new code' );
like( $agent_help, qr/struct CodeWindowHandle/,
	'the code window is a custom Windows window' );
like( $agent_help, qr/struct AllowWindowHandle/,
	'the Allow decision is its own custom window' );
unlike( $agent_help, qr/eprintln!.*agent_pass/, 'the help pass is never printed' );

my $agent_ui2 = $agent_ui;
like( $agent_ui2, qr/fn show_error/, 'a help failure has an error window' );
like( $agent_ui2, qr/CreateFontW/, 'the code is drawn large' );
like( $agent_ui2, qr/w!\("Cancel"\)/, 'the code window has Cancel' );
like( $agent_ui2, qr/crate::help::ALLOW_BUTTON/,
	'the Allow window uses the shared literal button' );
like( $agent_ui2, qr/BS_DEFPUSHBUTTON/, 'and Deny is the default button' );
like( $agent_ui2, qr/crate::help::DENY_BUTTON/, 'Deny is present' );

like( $agent_main2, qr/"--help" => args\.help = true/,
	'--help is customer help, not the usage text' );
like( $agent_main2, qr/"--usage"/, '--usage prints the usage text' );
like( $agent_main2, qr/fn run_help/, '--help runs the help flow' );
like( $agent_main2, qr/fetch_help_mint/, 'the help flow mints one code' );
like( $agent_main2, qr/argv\.is_empty\(\)[\s\S]{0,120}?token_from_exe/,
	'a no-argument Windows launch without a session token is help mode' );
like( $agent_main2, qr/code: mint\.code/,
	'the minted code rides into the room loop' );
like( $agent_main2, qr/expires: mint\.expires/,
	'and the mint expiry bounds the join retry' );

like( $agent_room2, qr/pub struct HelpSession/, 'the room loop carries the help code' );
like( $agent_room2, qr/let mut allowed = !help_mode/,
	'nothing is allowed before the Allow window in help mode' );
like( $agent_room2, qr/Incoming::HelpDecision/, 'the loop wakes on the Allow decision' );
like( $agent_room2, qr/help_denied/,
	'Deny sends stop and ends the session without sharing' );
like( $agent_room2, qr/denied by the customer/, 'and its stop reason names the customer' );
like( $agent_room2, qr/help_cancelled/,
	'Cancel on the code window ends the request without sharing' );
like( $agent_room2, qr/pending_capture/, 'a welcome before Allow waits, and starts nothing' );
like( $agent_room2, qr/pending_picture/, 'a picture before Allow waits too' );
like(
	$agent_room2,
	qr/if !allowed \{[\s\S]{0,900}?pending_capture = Some\(config\)/,
	'the welcome path remembers capture instead of starting it before Allow'
);
like( $agent_room2, qr/if !welcomed \|\| !allowed \{\s*continue;/,
	'no input is applied before Allow'
);
like( $agent_room2, qr/if !allowed \{\s*continue;/,
	'the older data-relay input path is gated the same way'
);
like( $agent_room2, qr/LocalSession::indicator\(ConsentMode::Prompt/,
	'the Stop indicator opens only after Allow' );
like( $agent_room2, qr/ONE_USE_MESSAGE/,
	'a socket lost before the data channel reports the one-use code' );

# The House viewer goes Live on the contract `hello`. In a help session that
# `hello` is held until the customer answers Allow, so Live and the `test`
# desktop row cannot start before consent.
like( $agent_room2, qr/fn contract_hello_ready/,
	'the contract hello gate is a named, testable rule' );
like( $agent_room2, qr/!already_sent && \(!help_mode \|\| allowed\)/,
	'an ordinary room sends hello at once; a help room only after Allow' );
like(
	$agent_room2,
	qr/WebRtcEvent::ChannelOpen[\s\S]{0,900}?contract_hello_ready/,
	'opening the data channel does not send hello before Allow'
);
like( $agent_room2, qr/holding the contract hello until the customer allows/,
	'the hold is named in the log rather than silent' );
like(
	$agent_room2,
	qr/allowed = true;[\s\S]{0,900}?send_channel_hello/,
	'Allow sends the held contract hello over the data channel'
);
like(
	$agent_room2,
	qr/AllowWindowHandle::open\(house\.as_deref\(\)\)/,
	'the Allow window is asked with the House name from the room frame'
);

# Before Allow the help session is not silent on the new channel: it sends a
# pre-hello consent notice so the House viewer can wait rather than guess. The
# notice itself must never be read as the hello that starts Live.
like( $agent_room2, qr/pub const CONSENT_PENDING/,
	'the pre-hello consent notice is a named constant' );
like( $agent_room2, qr/\{"type":"consent","state":"pending"\}/,
	'it is exactly the frame the House viewer accepts' );
like( $agent_room2, qr/fn help_consent_due/,
	'whether the notice is owed is a named rule' );
like( $agent_room2, qr/fn help_consent_due\(help_mode: bool, already_sent: bool\)[\s\S]{0,80}?help_mode && !already_sent/,
	'only a help session sends it, and only once' );
like(
	$agent_room2,
	qr/WebRtcEvent::ChannelOpen[\s\S]{0,400}?help_consent_due[\s\S]{0,400}?contract_hello_ready/,
	'channel open sends consent before the held hello gate'
);
like( $agent_room2, qr/fn send_consent_pending/,
	'the notice has its own data-channel sender' );
like(
	$agent_room2,
	qr/if hello\.data \{[\s\S]{0,500}?help_consent_due[\s\S]{0,500}?contract_hello_ready/,
	'the older data relay sends consent before its hello gate too'
);
like(
	$agent_room2,
	qr/help_denied = true;[\s\S]{0,700}?\{"type":"stop"\}/,
	'Deny still sends stop before leaving'
);
like( $agent_room2, qr/help_cancelled = true;[\s\S]{0,700}?\{"type":"stop"\}/,
	'Cancel/Stop still sends stop on a live data path' );
like( $agent_room2, qr/send_data_text\(&mut socket, None, r#"\{"type":"stop"\}"#\)/,
	'Deny on the data relay sends stop even without WebRTC' );

my $agent_session2 = do {
	open my $fh, '<', "$root/remote/agent/src/session.rs" or die "read agent session: $!\n";
	local $/;
	<$fh>;
};
like( $agent_session2, qr/pub fn post_json/,
	'the session transport carries the help POST' );
like( $agent_session2, qr/Content-Length/, 'a POST carries its JSON body length' );

# The installed app opens the help mode from the Start menu; the launcher and
# the per-token website build stay available.
my $agent_iss = do {
	open my $fh, '<', "$root/installer/remote/agent.iss" or die "read agent iss: $!\n";
	local $/;
	<$fh>;
};
like( $agent_iss, qr/JawnOS Remote Help/, 'the installer adds the Start-menu help shortcut' );
like( $agent_iss, qr/remote-agent\.exe"; Parameters: "--help"/,
	'and it runs the agent in help mode' );
like( $agent_iss, qr/jawnos-remote-launcher\.exe/,
	'the launcher stays installed for the per-token and invite paths' );

my $agent_build = do {
	open my $fh, '<', "$root/installer/remote/build.ps1" or die "read agent build: $!\n";
	local $/;
	<$fh>;
};
like( $agent_build, qr/JawnOS Remote Help/,
	'the build README names the help shortcut' );
like( $agent_build, qr/if \(-not \$AgentExe\)/,
	'the agent installer build compiles the agent when not prebuilt' );
like( $agent_build, qr/if \(-not \$LauncherExe\)/,
	'and the launcher' );

my $installer_doc = do {
	open my $fh, '<', "$root/docs/remote-agent-installer.md" or die "read installer doc: $!\n";
	local $/;
	<$fh>;
};
like( $installer_doc, qr{POST /v1/remote/help}, 'the runbook names the anonymous mint' );
like( $installer_doc, qr/JawnOS Remote Help/, 'the runbook names the Start-menu shortcut' );
like( $installer_doc, qr{/downloads/JawnOS-Remote-Agent-Installer\.exe},
	'the runbook states the public installer path' );

my $protocol_doc = do {
	open my $fh, '<', "$root/docs/remote-desktop-protocol.md" or die "read protocol doc: $!\n";
	local $/;
	<$fh>;
};
like( $protocol_doc, qr{POST /v1/remote/help}, 'the wire doc names the help mint' );
like( $protocol_doc, qr/Allow remote control/, 'and the Allow gate before capture' );
like( $protocol_doc, qr/\{"type":"consent","state":"pending"\}/,
	'the wire doc states the pre-hello consent notice' );
like( $protocol_doc, qr/Waiting for the customer to allow/,
	'and the words the House viewer shows while it waits' );
like( $protocol_doc, qr/hello.*only after Allow|after Allow/is,
	'the wire doc keeps the hello after Allow' );
like( $installer_doc, qr/\{"type":"consent","state":"pending"\}/,
	'the runbook says the app sends the consent notice when the channel opens' );
like( $installer_doc, qr/Waiting for the customer to allow/,
	'and names the waiting window the customer\'s helper sees' );

# The waiting room is created when the House redeems the code, so the first
# dial can answer 404. The app keeps the code window up and retries while the
# code lives; a 410 is final and a Cancel is always responsive.
like( $agent_room2, qr/pub struct HelpSession/, 'the room loop carries the help code' );
like( $agent_room2, qr/expires: Option<i64>/, 'and the code expiry bounds the wait' );
like( $agent_room2, qr/help::connect_deadline/, 'the join retry stops at the code expiry' );
like( $agent_room2, qr/help::retryable_connect_error/,
	'a not-ready room is retried instead of ending the help session' );
like( $agent_room2, qr/help::expired_connect_error/,
	'a gone code is not retried' );
like( $agent_room2, qr/help::RETRY_INTERVAL/, 'the retry interval is named' );
like(
	$agent_room2,
	qr/CodeWindowHandle::open[\s\S]*?connect_async/,
	'the code window opens before the room is dialled'
);
like(
	$agent_room2,
	qr/tokio::select! \{[\s\S]{0,500}?recv_cancel[\s\S]{0,500}?connect_async/,
	'Cancel stays responsive while the room is dialled'
);
like( $agent_room2, qr/the customer cancelled; nothing was shared/,
	'Cancel before the room shares nothing and says so' );
like( $agent_help, qr/pub const RETRY_INTERVAL/, 'the help module owns the retry interval' );
like( $agent_help, qr/pub fn connect_deadline/, 'and the code-bounded deadline' );
like( $agent_help, qr/pub fn retryable_status/, 'a 404/503 is classified as not ready' );
like( $agent_help, qr/pub fn expired_status/, 'a 410 is classified as gone' );

my $agent_transport2 = do {
	open my $fh, '<', "$root/remote/agent/src/transport.rs" or die "read agent transport: $!\n";
	local $/;
	<$fh>;
};
like( $agent_transport2, qr{if url\.contains\("grant="\)},
	'a minted room URL keeps its own grant and query' );
like( $agent_main2, qr{mint\.agent_ws\.contains\("/v1/rooms/"\)},
	'the help flow dials the exact room URL from the switch' );

# --- v1 additions: a hideable branded panel, two-way audio, and webcams ---
#
# The customer's panel must be hideable (minimize, not Stop) and wear the House
# mark and Manager theme the viewer sends in `welcome.brand`.
like( $agent_ui, qr/w!\("Hide"\)/, 'the customer panel has a Hide button' );
like( $agent_ui, qr/SW_MINIMIZE/, 'Hide minimizes the panel without ending the session' );
like( $agent_ui, qr/fn set_camera_frame/, 'the panel shows the House viewer\'s camera' );
like( $agent_ui, qr/fn clear_camera_frame/, 'and can drop that preview' );
like( $agent_ui, qr/StretchDIBits/, 'the House logo is drawn into the panel' );
like( $agent_ui, qr/parse_colour/, 'the Manager theme colours are parsed' );

# The injected-input fix: the agent's own SendInput must not look like the local
# person typing, or a fast word loses characters to the 500 ms yield.
my $agent_local = do {
	open my $fh, '<', "$root/remote/agent/src/local_input.rs" or die "read agent local_input: $!\n";
	local $/;
	<$fh>;
};
like( $agent_local, qr/fn note_injection/, 'an injected batch is noted' );
like( $agent_local, qr/INJECTION_TOLERANCE/, 'own injection is filtered from local activity' );
like( $agent_local, qr/fn is_own_injection/, 'the filter is a named, testable rule' );
like( $agent_room2, qr/note_injection\(\)/, 'the room loop notes what it injected' );
like( $agent_main, qr/note_injection\(\)/, 'the --serve loop notes it too' );

# Media modules: audio and camera are real platform backends with a Linux stub.
my $agent_audio = do {
	open my $fh, '<', "$root/remote/agent/src/audio.rs" or die "read agent audio: $!\n";
	local $/;
	<$fh>;
};
like( $agent_audio, qr/pub const SAMPLE_RATE: u32 = 16_000/, 'audio is 16 kHz' );
like( $agent_audio, qr/pub struct Player/, 'the agent can play viewer audio' );
like( $agent_audio, qr/pub struct Recorder/, 'and capture its own microphone' );
like( $agent_audio, qr/waveOutOpen/, 'Windows playback uses waveOut' );
like( $agent_audio, qr/waveInOpen/, 'Windows capture uses waveIn' );
like( $agent_audio, qr/audio needs Windows/, 'another host says so rather than pretending' );

my $agent_camera = do {
	open my $fh, '<', "$root/remote/agent/src/camera.rs" or die "read agent camera: $!\n";
	local $/;
	<$fh>;
};
like( $agent_camera, qr/pub struct CameraHandle/, 'the agent can run its webcam' );
like( $agent_camera, qr/MFStartup|MFCreateSourceReaderFromMediaSource/, 'Windows capture uses Media Foundation' );
like( $agent_camera, qr/MFVideoFormat_MJPG/, 'a camera JPEG is taken directly when offered' );
like( $agent_camera, qr/camera capture needs Windows/, 'another host says so rather than pretending' );

like( $agent_lib, qr/pub mod audio/, 'audio is a testable module' );
like( $agent_lib, qr/pub mod camera/, 'camera is a testable module' );
like( $agent_lib, qr/pub mod media/, 'and the session policy is one too' );

my $agent_media = do {
	open my $fh, '<', "$root/remote/agent/src/media.rs" or die "read agent media: $!\n";
	local $/;
	<$fh>;
};
like( $agent_media, qr/fn audio_message/, 'audio chunks are contract JSON' );
like( $agent_media, qr/fn audio_pcm/, 'an incoming chunk is validated before playback' );
like( $agent_media, qr/fn camera_preview/, 'the viewer\'s camera is decoded for the panel' );
like( $agent_media, qr/MediaOut::Camera/, 'camera pictures are a distinct outgoing message' );
like( $agent_room2, qr/Media::new\(\)/, 'the room loop owns a media session' );
like( $agent_main2, qr/Media::new\(\)/, 'and --serve owns one too' );

# Wire additions: branding in welcome, JCAM camera kind 2, and audio JSON.
like( $agent_protocol, qr/pub struct Brand/, 'welcome can carry House branding' );
like( $agent_protocol, qr/pub struct BrandLogo/, 'the mark arrives as raw RGBA' );
like( $agent_protocol, qr/pub struct BrandTheme/, 'and the theme as plain colours' );
like( $agent_protocol, qr/pub brand: Option<Brand>/, 'welcome parses it' );
like( $agent_protocol, qr/pub audio: bool/, 'welcome says the viewer plays audio' );
like( $agent_protocol, qr/pub camera: bool/, 'and shows camera pictures' );
like( $agent_protocol, qr/CAMERA_MAGIC/, 'the webcam message has its own JCAM magic' );
like( $agent_protocol, qr/fn build_camera/, 'with a builder' );
like( $agent_protocol, qr/fn decode_camera/, 'and a parser' );
like( $agent_protocol, qr/fn add_cap/, 'the hello adds the caps this host services' );
like( $agent_protocol, qr/"audio".to_string\(\)/, 'including audio' );
like( $agent_protocol, qr/"camera".to_string\(\)/, 'and camera' );

my $agent_chunk = do {
	open my $fh, '<', "$root/remote/agent/src/chunk.rs" or die "read agent chunk: $!\n";
	local $/;
	<$fh>;
};
like( $agent_chunk, qr/Camera = 2/, 'JRC1 kind 2 carries a webcam frame' );
like( $agent_chunk, qr/2 => Some\(Self::Camera\)/, 'and is reassembled' );
like( $agent_webrtc, qr/Command::SendCamera/, 'the WebRTC task sends camera pictures' );
like( $agent_webrtc, qr/SessionEvent::Camera/, 'and delivers the viewer\'s' );

# The viewer: full-screen/maximize with no crop, the media controls, and the
# House branding it hands to the panel.
my $viewer = do {
	open my $fh, '<', "$root/public/js/manager/remote/01_viewer_iife.js" or die "read viewer: $!\n";
	local $/;
	<$fh>;
};
like( $viewer, qr/function fitCanvas/, 'the screen is fitted, not clipped' );
like( $viewer, qr/function toggleFullscreen/, 'the viewer can go full screen' );
like( $viewer, qr/function toggleMaximize/, 'and maximize inside the window' );
like( $viewer, qr/requestFullscreen/, 'using the browser full-screen API' );
like( $viewer, qr/loadBranding/, 'the House mark and Manager theme are read' );
like( $viewer, qr/audio: true/, 'welcome says the viewer can play audio' );
like( $viewer, qr/camera: true/, 'and show camera pictures' );
like( $viewer, qr/function playPcm/, 'agent audio is played here' );
like( $viewer, qr/createScriptProcessor|onaudioprocess/, 'this microphone is captured' );
like( $viewer, qr/function sendCameraFrame/, 'this camera is sent as JCAM' );
like( $viewer, qr/function drawCamera/, 'the agent camera is drawn' );

my $web = do {
	open my $fh, '<', "$root/public/js/manager/remote/02_webrtc.js" or die "read webrtc part: $!\n";
	local $/;
	<$fh>;
};
like( $web, qr/KIND_CAMERA = 2/, 'the chunk kind 2 is named' );
like( $web, qr/bad kind/, 'and accepted by the codec' );
like( $web, qr/function sendCamera/, 'the viewer can send a camera message' );
like( $web, qr/done\.kind === KIND_CAMERA/, 'and routes an incoming one' );

my $remote_template = do {
	open my $fh, '<', "$root/templates/apps/remote.html.ep" or die "read remote template: $!\n";
	local $/;
	<$fh>;
};
like( $remote_template, qr/id="remote_fullscreen"/, 'the page has a Full screen button' );
like( $remote_template, qr/id="remote_maximize"/, 'and a Maximize button' );
like( $remote_template, qr/id="remote_mic"/, 'and microphone, speaker' );
like( $remote_template, qr/id="remote_agent_cam"/, 'and both camera toggles' );
like( $remote_template, qr/id="remote_agent_cam_view"/, 'with a place to show each camera' );
unlike( $remote_template, qr/max-height:70vh/, 'the old 70vh crop is gone' );

# The protocol document must describe the additions it now promises.
like( $protocol_doc, qr/\.brand|brand/, 'the wire doc names the branding field' );
like( $protocol_doc, qr/JCAM/, 'and the camera envelope' );
like( $protocol_doc, qr/16 kHz|16_000/, 'and the audio format' );


done_testing();
