# tests-for: remote/agent/
# covers:    docs/remote-desktop-protocol.md — the agent's pure half (hello/welcome,
#            the 16-byte Motion JPEG header, clamps, key specs and the injection plan)
#            must pass on the build host, and --check must print the conformance vector.

use strict;
use warnings;

use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root     = "$FindBin::Bin/..";
my $manifest = "$root/remote/agent/Cargo.toml";

sub cargo_available {
	my $pid = open( my $fh, '-|', 'cargo', '--version' );
	return 0 unless $pid;
	<$fh>;
	close $fh;
	return $? == 0 ? 1 : 0;
}

# Drain both pipes together: cargo puts progress on stderr and test output on
# stdout, and a chatty child must not fill one while the other is read.
sub capture {
	my @cmd = @_;
	my $err = gensym;
	my $pid = open3( my $in, my $out, $err, @cmd );
	close $in;
	my $select = IO::Select->new( $out, $err );
	my ( $stdout, $stderr ) = ( '', '' );
	while ( $select->count ) {
		my @ready = $select->can_read(300);
		last unless @ready;
		for my $handle (@ready) {
			my $read = sysread( $handle, my $chunk, 65536 );
			if ( !defined $read || $read == 0 ) { $select->remove($handle); next }
			if ( fileno($handle) == fileno($out) ) { $stdout .= $chunk }
			else { $stderr .= $chunk }
		}
	}
	close $out;
	close $err;
	waitpid( $pid, 0 );
	return ( $? >> 8, $stdout . $stderr );
}

sub tail_of {
	my ($text) = @_;
	my @lines = split /\n/, $text;
	my @tail = @lines > 40 ? @lines[ -40 .. -1 ] : @lines;
	return join "\n", @tail;
}

plan skip_all => 'cargo is not installed' unless cargo_available();

my ( $status, $output ) =
	capture( 'cargo', 'test', '-j', '4', '--manifest-path', $manifest );
if ( $status != 0 ) {
	diag( tail_of($output) );
}
is( $status, 0, 'cargo test passes for remote/agent' );
like( $output, qr/^test result: ok/m, 'and every unit test reports ok' );

my ( $check_status, $check_output ) =
	capture( 'cargo', 'run', '--quiet', '--manifest-path', $manifest, '--', '--check' );
if ( $check_status != 0 ) {
	diag( tail_of($check_output) );
}
is( $check_status, 0, '--check runs without a network or a Windows host' );
like(
	$check_output,
	qr/^header 44 49 56 4D 00 00 00 00 00 00 29 40 02 00 00 00$/m,
	'--check prints the contract frame vector for media 12.5 and seq 2'
);
like( $check_output, qr/^hello \{"type":"hello"/m, '--check prints the hello' );
like( $check_output, qr/^input 5 events ok /m, '--check parses and validates the sample batch' );
my $expected_caps = qr/"caps":\["jpeg","input","clipboard"\]/;
like(
	$check_output,
	$expected_caps,
	'--check prints the full contract hello, text clipboard included'
);

# §9/§10.4 --selftest: the pure conformance checks run on any host; only the
# capture timing half needs Windows.
my ( $selftest_status, $selftest_output ) =
	capture( 'cargo', 'run', '--quiet', '--manifest-path', $manifest, '--', '--selftest', '--frames', '1' );
if ( $selftest_status != 0 ) {
	diag( tail_of($selftest_output) );
}
is( $selftest_status, 0, '--selftest runs the pure conformance checks without a Windows host' );
like( $selftest_output, qr/^selftest: [1-9]\d* checks ok$/m, '--selftest prints its summary' );
like( $selftest_output, qr/^ok frame-header$/m, 'the frame header vector is checked' );
like( $selftest_output, qr/^ok input-batch$/m, 'the input batch vector is checked' );
like( $selftest_output, qr/^ok chunk-json$/m, 'the JSON chunk vector is checked' );
like( $selftest_output, qr/^ok chunk-picture$/m, 'the picture chunk vector is checked' );
like( $selftest_output, qr/44 49 56 4D 00 00 00 00 00 00 29 40 02 00 00 00/,
	'--selftest prints the §9 header' );
like( $selftest_output, qr/4A 52 43 31 00 07 00 00 00 00 00 01 00/,
	'--selftest prints the §10.4 JSON header' );
like( $selftest_output, qr/4A 52 43 31 01 08 00 00 00 00 00 02 00/,
	'--selftest prints the §10.4 picture header' );

SKIP: {
	skip q{the non-Windows refusal does not apply on Windows}, 1 if $^O eq q{MSWin32};
	my ( $serve_status, $serve_output ) = capture( q{cargo}, q{run}, q{--quiet}, q{--manifest-path}, $manifest, q{--}, q{--serve} );
	isnt( $serve_status, 0, q{--serve without --jpeg exits non-zero off Windows} );
	like( $serve_output, qr/live screen capture needs a Windows host/, q{and says why} );
}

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

# An explicit prompt on a host with no desktop is refused before dialing, so a
# Linux run is deterministic and names the flag that makes it headless.
SKIP: {
	skip q{the Windows prompt is real on Windows}, 1 if $^O eq q{MSWin32};
	my ( $prompt_status, $prompt_output ) = capture(
		q{cargo}, q{run}, q{--quiet}, q{--manifest-path}, $manifest, q{--},
		q{--consent=prompt},
		q{--room}, q{wss://house.example/v1/rooms/house/lobby/ws},
		q{--pass}, q{test-pass},
	);
	isnt( $prompt_status, 0, '--consent=prompt off Windows exits non-zero' );
	like( $prompt_output, qr/consent prompt needs a Windows desktop/,
		'and says why' );
	unlike( $prompt_output, qr/test-pass/, 'without ever printing the pass' );
}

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

my ( $bogus_status, $bogus_output ) = capture(
	q{cargo}, q{run}, q{--quiet}, q{--manifest-path}, $manifest, q{--},
	q{--consent=maybe}, q{--check},
);
isnt( $bogus_status, 0, 'an unknown --consent value is refused' );
like( $bogus_output, qr/unknown --consent value/,
	'and the value is named as the mistake' );

done_testing();
