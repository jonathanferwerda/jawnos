# tests-for: engine/crates/jawn-web-shims/src/webgl.rs engine/crates/jawn-web-dom/src/image_decode.rs engine/crates/jawn-web-leaf/src/audio.rs engine/crates/jawn-web-leaf/src/rtc.rs engine/crates/jawn-web-leaf/src/media.rs engine/crates/jawn-web-host/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A7 jawn-web slices: WebGL textures and sampling, GIF
#            first-frame decode, WebAudio AudioBufferSource, RTC ICE
#            candidate pairing/stats, and the media decode probe/video frame
#            seam. Crate tests (run by t/2105) cover behavior; this pins the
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

# Slice 1: A7 WebGL textures.
my $webgl = read_file("$shims/src/webgl.rs");
like($webgl, qr/struct Texture\b/, 'texture objects are modelled');
like($webgl, qr/pub fn create_texture\b/, 'textures can be created');
like($webgl, qr/pub fn tex_image_2d\b/, 'RGBA texture data uploads');
like($webgl, qr/pub fn tex_image_data_url\b/, 'and data URLs decode into textures');
like($webgl, qr/pub fn tex_parameteri\b/, 'filters and wrap modes are settable');
like($webgl, qr/pub fn uniform1i\b/, 'sampler units bind through uniform1i');
like($webgl, qr/__jawn_webgl_tex_image_2d/, 'the texture host function is present');
like($webgl, qr/texImage2D: function/, 'and the shim uploads textures');
like($webgl, qr/fn webgl_textures_upload_sample_filter_wrap_and_tint\b/,
	'with a texture sampling test');
like($lib, qr/GL_TEXTURE_2D/, 'the texture constants are re-exported');
like($design, qr/A7 WebGL textures landed 2026-12-24/,
	'the design note records WebGL textures');
like($acceptance, qr/A7 WebGL textures landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A7 GIF first-frame decode.
my $image = read_file("$domdir/src/image_decode.rs");
like($image, qr/ImageFormat::Gif/, 'GIF is an image format');
like($image, qr/fn decode_gif\b/, 'GIF frames decode');
like($image, qr/fn gif_lzw_decode\b/, 'with an LZW decoder');
like($image, qr/fn gif_decodes_palette_transparency_and_interlace\b/,
	'and a palette/transparency/interlace test');
like($design, qr/A7 GIF first-frame decode landed 2026-12-24/,
	'the design note records GIF decode');
like($acceptance, qr/A7 GIF first-frame decode landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A7 WebAudio buffer source.
my $audio = read_file("$leaf/src/audio.rs");
like($audio, qr/pub struct AudioBuffer\b/, 'audio buffers are modelled');
like($audio, qr/pub fn create_buffer\b/, 'buffers can be created');
like($audio, qr/pub fn create_buffer_source\b/, 'buffer sources can be created');
like($audio, qr/pub fn start_buffer_source\b/, 'and started at an offset');
like($audio, qr/pub fn write_buffer_channel\b/, 'channel data is writable');
like($audio, qr/__jawn_audio_create_buffer/, 'the buffer host function is present');
like($audio, qr/createBufferSource: function/, 'and the shim creates buffer sources');
like($audio, qr/fn audio_buffer_source_plays_offset_loop_and_rate\b/,
	'with a playback test');
like($design, qr/A7 WebAudio buffer source landed 2026-12-24/,
	'the design note records audio buffer playback');
like($acceptance, qr/A7 WebAudio buffer source landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A7 RTC ICE pairing and stats.
my $rtc = read_file("$leaf/src/rtc.rs");
like($rtc, qr/pub struct IceCandidatePair\b/, 'candidate pairs are modelled');
like($rtc, qr/pub struct RtcStats\b/, 'transport stats are modelled');
like($rtc, qr/pub fn candidate_pairs\b/, 'candidates pair by protocol/component');
like($rtc, qr/pub fn select_candidate_pair\b/, 'a pair can be nominated');
like($rtc, qr/pub fn restart_ice\b/, 'ICE can restart');
like($rtc, qr/pub fn record_round_trip\b/, 'round-trip time is recorded');
like($rtc, qr/__jawn_rtc_select_pair/, 'the pair host function is present');
like($rtc, qr/getStats: function/, 'and the shim exposes getStats');
like($rtc, qr/fn rtc_ice_candidates_pair_by_protocol_and_component\b/,
	'with a pairing test');
like($design, qr/A7 RTC ICE pairing and stats landed 2026-12-24/,
	'the design note records RTC pairing/stats');
like($acceptance, qr/A7 RTC ICE pairing and stats landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A7 media decode probe and video frames.
my $media = read_file("$leaf/src/media.rs");
like($media, qr/pub trait MediaDecoder\b/, 'the decoder seam is defined');
like($media, qr/pub struct SeamMediaDecoder\b/, 'with the built-in seam decoder');
like($media, qr/pub struct MediaProbe\b/, 'probes report container/tracks');
like($media, qr/pub struct MediaFrame\b/, 'frames carry RGBA pixels');
like($media, qr/pub fn probe\b/, 'elements probe their source');
like($media, qr/pub fn video_frame\b/, 'and decode video frames');
like($media, qr/__jawn_media_probe/, 'the probe host function is present');
like($media, qr/getVideoFrame\s*=\s*function/, 'and the shim decodes frames');
like($media, qr/fn media_probe_and_video_frame_seam\b/,
	'with a probe/frame test');
like($lib, qr/MediaDecoder/, 'the media decoder seam is re-exported');
like($design, qr/A7 media decode probe and video frames landed 2026-12-24/,
	'the design note records the media seam');
like($acceptance, qr/A7 media decode probe and video frames landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
