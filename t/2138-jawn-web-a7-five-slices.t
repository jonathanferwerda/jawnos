# tests-for: engine/crates/jawn-web-dom/src/image_decode.rs engine/crates/jawn-web-shims/src/webgl.rs engine/crates/jawn-web-leaf/src/audio.rs engine/crates/jawn-web-leaf/src/media.rs engine/crates/jawn-web-leaf/src/rtc.rs engine/crates/jawn-web-host/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A7 jawn-web slices: dependency-free image decoding (PNG/BMP
#            and data URLs), the non-DOS WebGL core shim, WebAudio biquad
#            filter and delay nodes, media text tracks/cues, and RTC
#            data-channel receive queues with capture frames. Crate tests
#            (run by t/2105) cover behavior; this pins the modules, entry
#            points, wiring and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $leaf = "$root/engine/crates/jawn-web-leaf";
my $shims = "$root/engine/crates/jawn-web-shims";
my $lib = join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs));
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: A7 image decode.
my $image = read_file("$domdir/src/image_decode.rs");
like($image, qr/pub enum ImageFormat\b/, 'image formats are modelled');
like($image, qr/pub fn decode_image\b/, 'images decode from bytes');
like($image, qr/pub fn decode_data_url\b/, 'data URLs decode to ImageData');
like($image, qr/fn inflate_zlib\b/, 'PNG carries a zlib inflater');
like($image, qr/fn png_decodes_fixed_huffman_deflate_stream\b/,
	'and a fixed-Huffman PNG test');
like($image, qr/fn bmp_decodes_bottom_up_and_top_down_24_bit\b/,
	'and a BMP test');
like($lib, qr/jawn_web_dom::\{[^}]*\bimage_decode\b/, 'jawn-web re-exports the image decode module from jawn-web-dom');
like($design, qr/A7 image decode landed 2026-12-24/,
	'the design note records image decode');
like($acceptance, qr/A7 image decode landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A7 non-DOS WebGL core shim.
my $webgl = read_file("$shims/src/webgl.rs");
like($webgl, qr/pub struct WebGlContext\b/, 'the WebGL context is modelled');
like($webgl, qr/pub struct WebGlHub\b/, 'and the per-page hub');
like($webgl, qr/pub fn draw_arrays\b/, 'drawArrays rasterizes triangles');
like($webgl, qr/pub fn get_attrib_location\b/, 'attributes resolve by name');
like($webgl, qr/pub fn get_uniform_location\b/, 'uniforms resolve by name');
like($webgl, qr/WebGLRenderingContext/, 'the shim installs WebGLRenderingContext');
like($webgl, qr/__jawn_webgl_draw_arrays/, 'and the draw host function');
like($lib, qr/jawn_web_shims::\{[^}]*\bwebgl\b/s, 'lib.rs re-exports the WebGL module');
like($lib, qr/pub webgl: WebGlHub/, 'the page owns a WebGL hub');
like($lib, qr/pub fn install_webgl_host_functions\b/,
	'and installs its host functions');
like($design, qr/A7 WebGL shim core landed 2026-12-24/,
	'the design note records the WebGL shim');
like($acceptance, qr/A7 WebGL shim core landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A7 WebAudio filter and delay nodes.
my $audio = read_file("$leaf/src/audio.rs");
like($audio, qr/pub enum FilterKind\b/, 'biquad filter kinds are exposed');
like($audio, qr/pub fn create_biquad_filter\b/, 'filters can be created');
like($audio, qr/pub fn create_delay\b/, 'delay nodes can be created');
like($audio, qr/pub fn set_filter_frequency\b/, 'filter frequency is settable');
like($audio, qr/pub fn set_delay_time\b/, 'delay time is settable');
like($audio, qr/__jawn_audio_create_filter/, 'the filter host function is present');
like($audio, qr/createBiquadFilter: function/, 'the shim creates filters');
like($audio, qr/createDelay: function/, 'and delay nodes');
like($design, qr/A7 WebAudio filter and delay nodes landed 2026-12-24/,
	'the design note records audio filter/delay');
like($acceptance, qr/A7 WebAudio filter and delay nodes landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A7 media text tracks and cues.
my $media = read_file("$leaf/src/media.rs");
like($media, qr/pub enum TextTrackKind\b/, 'text track kinds are modelled');
like($media, qr/pub struct TextTrackCue\b/, 'timed cues are modelled');
like($media, qr/pub fn add_text_track\b/, 'tracks can be added');
like($media, qr/pub fn add_cue\b/, 'cues can be added');
like($media, qr/pub fn active_cues\b/, 'active cues resolve by time');
like($media, qr/__jawn_media_add_track/, 'the track host function is present');
like($media, qr/addTextTrack\s*=\s*function/, 'the shim adds text tracks');
like($design, qr/A7 media text tracks landed 2026-12-24/,
	'the design note records media text tracks');
like($acceptance, qr/A7 media text tracks landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A7 RTC data-channel inbox and capture frames.
my $rtc = read_file("$leaf/src/rtc.rs");
like($rtc, qr/pub struct CaptureFrame\b/, 'capture frames are modelled');
like($rtc, qr/pub fn capture_frame\b/, 'video tracks yield fake frames');
like($rtc, qr/pub fn receive_data_channel\b/, 'data channels receive messages');
like($rtc, qr/pub fn take_data_channel_messages\b/, 'and drain the inbox');
like($rtc, qr/pub fn buffered_amount\b/, 'buffered bytes are reported');
like($rtc, qr/__jawn_rtc_capture_frame/, 'the capture frame host function is present');
like($rtc, qr/dispatchMessages: function/, 'the shim dispatches messages');
like($design, qr/A7 RTC data-channel inbox and capture frames landed 2026-12-24/,
	'the design note records RTC data/capture');
like($acceptance, qr/A7 RTC data-channel inbox and capture frames landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
