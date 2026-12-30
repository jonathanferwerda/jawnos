# tests-for: engine/crates/jawn-web-net/src/net.rs engine/crates/jawn-web-net/src/net/content_encoding.rs engine/crates/jawn-web-net/src/cache_storage.rs engine/crates/jawn-web-text/src/encoding.rs engine/crates/jawn-web/tests/a5_five_slices.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md engine/crates/jawn-web-text/src/lib.rs
# covers:    five A5 slices: gzip/deflate Content-Encoding decoding, fetch
#            binary response bodies (arrayBuffer/blob), fetch request options
#            with AbortController and navigator.sendBeacon, Cache Storage
#            persistence, and windows-1252/UTF-16 TextDecoder. The crate tests
#            cover behaviour; this pins the modules, entry points, integration
#            tests and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $netdir = "$root/engine/crates/jawn-web-net";
my $jtext = "$root/engine/crates/jawn-web-text";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $integration = read_file("$crate/tests/a5_five_slices.rs");

# Slice 1: HTTP content-encoding decoding.
my $net = read_file("$netdir/src/net.rs");
my $encoding_body = read_file("$netdir/src/net/content_encoding.rs");
like($encoding_body, qr/pub fn decode_gzip\b/, 'gzip decoding is present');
like($encoding_body, qr/pub fn decode_deflate\b/, 'deflate decoding is present');
like($encoding_body, qr/pub fn inflate_raw\b/, 'the dependency-free inflater exists');
like($encoding_body, qr/fn crc32\b/, 'gzip CRC-32 is checked');
like($encoding_body, qr/decodes_gzip_zlib_and_raw_deflate_bodies/,
	'with a decompression test');
like($net, qr/mod content_encoding;/, 'the content-encoding module is wired in');
like($net, qr/pub const ACCEPT_ENCODING: &str = "gzip, deflate"/,
	'fetch advertises gzip and deflate');
like($net, qr/fn decode_content_encoding\b/, 'fetch decodes the response body');
like($net, qr/NetError::ContentEncoding/, 'with a typed encoding error');
like($integration, qr/fn gzip_responses_are_decoded_and_headers_dropped_before_the_page/,
	'and an integration test decodes a gzip response');
like($design, qr/A5 HTTP content-encoding decoding landed 2026-12-24/,
	'the design note records content-encoding decoding');
like($acceptance, qr/A5 HTTP content-encoding decoding landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: fetch binary response bodies.
like($net, qr/arrayBuffer: function/, 'the fetch shim exposes arrayBuffer()');
like($net, qr/blob: function/, 'and blob()');
like($net, qr/__jawn_fetch_body_b64/, 'over a base64 body host function');
like($integration, qr/fn fetch_binary_body_and_send_beacon_cross_the_seam/,
	'and an integration test reads the binary body');
like($design, qr/A5 fetch binary response bodies landed 2026-12-24/,
	'the design note records binary fetch bodies');
like($acceptance, qr/A5 fetch binary response bodies landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: fetch request options and AbortController.
like($net, qr/function AbortController\b/, 'AbortController is installed');
like($net, qr/function AbortSignal\b/, 'AbortSignal is installed');
like($net, qr/throwIfAborted = function/, 'an aborted signal throws');
like($net, qr/function fetchOptions\b/, 'the shim validates credentials/mode/redirect');
like($net, qr/Some\("no-cors"\) => RequestMode::NoCors/,
	'and maps mode onto RequestMode');
like($integration, qr/fn fetch_host_function_maps_credentials_mode_and_redirect_options/,
	'and an integration test drives the options');
like($design, qr/A5 fetch request options and AbortController landed 2026-12-24/,
	'the design note records the fetch options');
like($acceptance, qr/A5 fetch request options and AbortController landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: navigator.sendBeacon and Cache Storage persistence.
like($net, qr/nav\.sendBeacon = sendBeaconFn/, 'the shim installs sendBeacon');
like($net, qr/__jawn_send_beacon/, 'over the send-beacon host function');
my $storage = read_file("$netdir/src/cache_storage.rs");
like($storage, qr/pub fn save_to_path\b/, 'Cache Storage saves to disk');
like($storage, qr/pub fn load_from_path\b/, 'and loads back');
like($storage, qr/CACHE_STORAGE_MAGIC: &\[u8\] = b"JWCS1"/, 'in a versioned format');
like($storage, qr/fn cache_storage_persists_to_disk_and_refuses_corrupt_files/,
	'with a persistence test');
like($integration, qr/fn cache_storage_survives_a_save_and_load_round_trip/,
	'and an integration round trip');
like($design, qr/A5 Cache Storage persistence landed 2026-12-24/,
	'the design note records Cache Storage persistence');
like($acceptance, qr/A5 Cache Storage persistence landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: windows-1252 and UTF-16 TextDecoder.
my $enc = read_file("$jtext/src/encoding.rs");
like($enc, qr/const WINDOWS_1252_C1: \[char; 32\]/, 'the windows-1252 C1 table exists');
like($enc, qr/fn decode_windows_1252\b/, 'windows-1252 decoding is present');
like($enc, qr/fn decode_utf16\b/, 'UTF-16 decoding is present');
like($enc, qr/"utf-16le" \| "utf-16"/, 'utf-16 labels are recognized');
like($enc, qr/windows_1252_decodes_the_c1_range_and_utf16_both_orders/,
	'with a decoding test');
like($integration, qr/fn text_decoder_covers_windows_1252_and_utf16/,
	'and an integration test');
like($design, qr/A5 windows-1252 and UTF-16 `TextDecoder` landed 2026-12-24/,
	'the design note records the extra decoders');
like($acceptance, qr/A5 windows-1252 and UTF-16 `TextDecoder` landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
