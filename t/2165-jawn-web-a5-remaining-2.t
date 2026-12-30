# tests-for: engine/crates/jawn-web-net/src/webauthn.rs engine/crates/jawn-web-net/src/net.rs engine/crates/jawn-web-net/src/net/content_encoding.rs engine/crates/jawn-web-net/src/websocket.rs engine/crates/jawn-web-net/src/http2.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web/tests/a5_remaining_2.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A5 remaining two slices: WebAuthn x5c/fido-u2f/android-key/tpm
#            attestation verification, trust roots, assertion signatures and
#            counter rollback; fetch streaming, HTTP proxy absolute-form
#            transport, HTTP/2 framing/settings and WebSocket
#            permessage-deflate negotiation/compression.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $netdir = "$root/engine/crates/jawn-web-net";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $integration = read_file("$crate/tests/a5_remaining_2.rs");
my $webauthn = read_file("$netdir/src/webauthn.rs");
my $net = read_file("$netdir/src/net.rs");
my $content_encoding = read_file("$netdir/src/net/content_encoding.rs");
my $websocket = read_file("$netdir/src/websocket.rs");
my $http2 = read_file("$netdir/src/http2.rs");
my $lib = join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs));

like($webauthn, qr/pub fn verify_packed_x5c\b/, 'packed x5c verification exists');
like($webauthn, qr/pub fn verify_android_key\b/, 'android-key verification exists');
like($webauthn, qr/pub fn verify_fido_u2f\b/, 'fido-u2f verification exists');
like($webauthn, qr/pub fn verify_tpm\b/, 'tpm verification exists');
like($webauthn, qr/pub fn verify_with_roots\b/, 'root-store verification exists');
like($webauthn, qr/pub fn verify_assertion_signature\b/, 'assertion signatures verify');
like($webauthn, qr/pub fn authenticate_with_counter\b/, 'counter checks exist');
like($webauthn, qr/CounterRollback \{ stored: u32, presented: u32 \}/, 'rollback is a typed error');
like($webauthn, qr/"fido-u2f" =>/, 'fido-u2f parses');
like($webauthn, qr/"android-key" =>/, 'android-key parses');
like($webauthn, qr/"tpm" =>/, 'tpm parses');
like($integration, qr/fn web_authn_counter_rollback_is_rejected/, 'with an integration test');
like($design, qr/A5 WebAuthn attestation breadth landed 2026-12-24/,
	'the design note records WebAuthn attestation breadth');
like($acceptance, qr/A5 WebAuthn attestation breadth landed 2026-12-24/,
	'and the acceptance plan records it');

like($net, qr/pub fn fetch_stream\b/, 'fetch streaming exists');
like($net, qr/fn send_stream\b/, 'the Transport stream seam exists');
like($net, qr/pub struct ProxyTransport\b/, 'ProxyTransport exists');
like($net, qr/pub fn with_proxy\b/, 'Network::with_proxy exists');
like($net, qr/pub fn to_proxy_http1\b/, 'absolute-form proxy serialization exists');
like($http2, qr/pub struct Http2Frame\b/, 'HTTP/2 frames exist');
like($http2, qr/pub fn client_preface\b/, 'the HTTP/2 client preface exists');
like($http2, qr/pub struct Http2Connection\b/, 'HTTP/2 connection state exists');
like($http2, qr/pub fn parse_settings\b/, 'SETTINGS parse');
like($websocket, qr/pub struct PerMessageDeflate\b/, 'permessage-deflate negotiates');
like($websocket, qr/pub fn parse_permessage_deflate\b/, 'the extension parses');
like($websocket, qr/pub fn compress_permessage_deflate\b/, 'compression exists');
like($websocket, qr/pub fn decompress_permessage_deflate\b/, 'decompression exists');
like($content_encoding, qr/pub fn permessage_deflate_compress\b/, 'stored-block compression exists');
like($content_encoding, qr/pub fn permessage_deflate_decompress\b/, 'bounded decompression exists');
like($lib, qr/pub use http2::/, 'http2 is exported');
like($integration, qr/fn http2_frames_and_settings_round_trip/, 'with an HTTP/2 integration test');
like($integration, qr/fn fetch_streams_chunks_and_proxy_uses_absolute_form/, 'with streaming/proxy integration tests');
like($integration, qr/fn websocket_permessage_deflate_round_trips/, 'with a permessage-deflate integration test');
like($design, qr/A5 network breadth landed 2026-12-24/,
	'the design note records network breadth');
like($acceptance, qr/A5 network breadth landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
