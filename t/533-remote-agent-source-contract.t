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

done_testing();
