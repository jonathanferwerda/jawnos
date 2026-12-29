# tests-for: engine/crates/jawn-web-shims/src/webgl.rs engine/crates/jawn-web-leaf/src/audio.rs engine/crates/jawn-web-dom/src/image_decode.rs engine/crates/jawn-web-leaf/src/media.rs engine/crates/jawn-web-leaf/src/rtc.rs engine/crates/jawn-web-host/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A7 jawn-web slices: WebGL depth/blend/cull state, WebAudio
#            analyser and wave shaper, baseline JPEG decode, the
#            MediaSource/SourceBuffer shim, and RTC binary data channels.
#            Crate tests (run by t/2105) cover behavior; this pins the
#            modules, entry points and docs.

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

# Slice 1: A7 WebGL depth, blend and cull state.
my $webgl = read_file("$shims/src/webgl.rs");
like($webgl, qr/pub fn set_depth_function\b/, 'depth comparison is settable');
like($webgl, qr/pub fn set_depth_mask\b/, 'depth writes are maskable');
like($webgl, qr/pub fn set_clear_depth\b/, 'clear depth is settable');
like($webgl, qr/pub fn set_blend_function\b/, 'blend factors are settable');
like($webgl, qr/pub fn set_cull_face_mode\b/, 'cull side is settable');
like($webgl, qr/pub fn set_front_face\b/, 'front face winding is settable');
like($webgl, qr/__jawn_webgl_depth_function/, 'the depth function host call is present');
like($webgl, qr/__jawn_webgl_blend_func/, 'the blend function host call is present');
like($webgl, qr/__jawn_webgl_cull_face_mode/, 'the cull mode host call is present');
like($webgl, qr/blendFunc: function/, 'and the shim exposes blendFunc');
like($webgl, qr/fn webgl_depth_blend_and_cull_state_shape_drawing\b/,
	'with a depth/blend/cull test');
like($lib, qr/GL_SRC_ALPHA/, 'the WebGL state constants are re-exported');
like($design, qr/A7 WebGL depth blend and cull state landed 2026-12-24/,
	'the design note records WebGL state');
like($acceptance, qr/A7 WebGL depth blend and cull state landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A7 WebAudio analyser and wave shaper.
my $audio = read_file("$leaf/src/audio.rs");
like($audio, qr/struct AnalyserState\b/, 'analyser state is modelled');
like($audio, qr/pub fn create_analyser\b/, 'analysers can be created');
like($audio, qr/pub fn analyser_frequency_data\b/, 'frequency bins are exposed');
like($audio, qr/pub fn create_wave_shaper\b/, 'wave shapers can be created');
like($audio, qr/pub fn set_wave_shaper_curve\b/, 'curves are settable');
like($audio, qr/__jawn_audio_create_analyser/, 'the analyser host call is present');
like($audio, qr/__jawn_audio_wave_shaper_set_curve/, 'the wave shaper host call is present');
like($audio, qr/createAnalyser: function/, 'and the shim creates analysers');
like($audio, qr/createWaveShaper: function/, 'and the shim creates wave shapers');
like($audio, qr/fn audio_analyser_measures_time_and_frequency_and_passes_through\b/,
	'with an analyser test');
like($audio, qr/fn audio_wave_shaper_curve_identity_interpolates_and_host_seam\b/,
	'and a wave shaper test');
like($design, qr/A7 WebAudio analyser and wave shaper landed 2026-12-24/,
	'the design note records analyser/wave shaper');
like($acceptance, qr/A7 WebAudio analyser and wave shaper landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A7 baseline JPEG decode.
my $image = read_file("$domdir/src/image_decode.rs");
like($image, qr/ImageFormat::Jpeg/, 'JPEG is an image format');
like($image, qr/fn decode_jpeg\b/, 'JPEG baseline scans decode');
like($image, qr/fn jpeg_idct\b/, 'with an 8x8 IDCT');
like($image, qr/struct JpegHuffman\b/, 'and Huffman tables');
like($image, qr/fn jpeg_baseline_decodes_gray_blocks_and_rejects_progressive\b/,
	'with a baseline/progressive test');
like($design, qr/A7 JPEG baseline decode landed 2026-12-24/,
	'the design note records JPEG decode');
like($acceptance, qr/A7 JPEG baseline decode landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A7 MediaSource and SourceBuffer shim.
my $media = read_file("$leaf/src/media.rs");
like($media, qr/pub struct MediaSource\b/, 'MediaSource is modelled');
like($media, qr/pub struct SourceBuffer\b/, 'SourceBuffer is modelled');
like($media, qr/pub struct MediaSourceHub\b/, 'the source hub is modelled');
like($media, qr/pub fn append_buffer\b/, 'buffers append');
like($media, qr/pub fn remove_buffer_range\b/, 'and remove ranges');
like($media, qr/pub fn end_of_stream\b/, 'endOfStream closes a source');
like($media, qr/__jawn_media_source_add_buffer/, 'the addSourceBuffer host call is present');
like($media, qr/__jawn_media_source_buffered/, 'the buffered host call is present');
like($media, qr/jawnosMediaSource/, 'the shim exposes jawnosMediaSource');
like($media, qr/appendBuffer: function/, 'and appendBuffer');
like($media, qr/fn media_source_shim_appends_removes_and_ends\b/,
	'with a MediaSource test');
like($lib, qr/MediaSourceHub/, 'the source hub is re-exported');
like($design, qr/A7 MediaSource and SourceBuffer shim landed 2026-12-24/,
	'the design note records the MediaSource shim');
like($acceptance, qr/A7 MediaSource and SourceBuffer shim landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A7 RTC binary data channels.
my $rtc = read_file("$leaf/src/rtc.rs");
like($rtc, qr/pub fn send_data_channel_binary\b/, 'binary sends queue payloads');
like($rtc, qr/pub fn receive_data_channel_binary\b/, 'binary receives queue payloads');
like($rtc, qr/pub fn take_data_channel_binary_messages\b/, 'and drain binary queues');
like($rtc, qr/__jawn_rtc_send_binary/, 'the binary send host call is present');
like($rtc, qr/__jawn_rtc_take_binary_messages/, 'and the binary take host call');
like($rtc, qr/binaryType/, 'the shim tracks binaryType');
like($rtc, qr/fn rtc_binary_data_channels_queue_cap_and_host_seam\b/,
	'with a binary data channel test');
like($lib, qr/MAX_DATA_CHANNEL_MESSAGE_BYTES/, 'the message cap is re-exported');
like($design, qr/A7 RTC binary data channels landed 2026-12-24/,
	'the design note records binary data channels');
like($acceptance, qr/A7 RTC binary data channels landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
