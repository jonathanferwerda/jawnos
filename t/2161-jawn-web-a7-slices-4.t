# tests-for: engine/crates/jawn-web-dom/src/canvas.rs engine/crates/jawn-web-leaf/src/audio.rs engine/crates/jawn-web-leaf/src/media.rs engine/crates/jawn-web-leaf/src/rtc.rs engine/crates/jawn-web-shims/src/webgl.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A7 jawn-web slices (fourth dedicated batch): Canvas2D line
#            dash/offset state, WebAudio StereoPannerNode, media loop + default
#            playback rate, RTCDataChannel reliability configuration, and
#            WebGL scissor/color-mask state. Crate tests (run by t/2105 and
#            cargo test) cover behavior; this pins the modules, entry points,
#            host/shim seams and the two landed-doc notes.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $leaf = "$root/engine/crates/jawn-web-leaf";
my $shims = "$root/engine/crates/jawn-web-shims";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: A7 Canvas2D line dash pattern and offset.
my $canvas = read_file("$domdir/src/canvas.rs");
like($canvas, qr/pub fn set_line_dash/, 'line dash segments are settable');
like($canvas, qr/pub fn line_dash_offset/, 'line dash offset is settable/readable');
like($canvas, qr/__jawn_canvas_set_line_dash/, 'the setLineDash host call is present');
like($canvas, qr/__jawn_canvas_set_line_dash_offset/, 'the lineDashOffset host call is present');
like($canvas, qr/setLineDash/, 'the shim exposes setLineDash');
like($canvas, qr/getLineDash/, 'the shim exposes getLineDash');
like($canvas, qr/lineDashOffset/, 'the shim exposes lineDashOffset');
like($canvas, qr/fn canvas_line_dash_validates_odd_repeats_clears_and_offset/, 'with a line dash validation/round-trip test');
like($design, qr/A7 Canvas line dash pattern and offset state landed 2026-12-24/, 'the design note records canvas line dash');
like($acceptance, qr/A7 Canvas line dash pattern and offset state landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 2: A7 WebAudio StereoPannerNode.
my $audio = read_file("$leaf/src/audio.rs");
like($audio, qr/pub fn stereo_pan_gains/, 'equal-power stereo pan gains helper exists');
like($audio, qr/pub fn create_stereo_panner/, 'stereo panner nodes can be created');
like($audio, qr/pub fn set_pan/, 'the pan parameter is settable');
like($audio, qr/__jawn_audio_create_stereo_panner/, 'the createStereoPanner host call is present');
like($audio, qr/__jawn_audio_set_pan/, 'the stereo panner setPan host call is present');
like($audio, qr/createStereoPanner/, 'the shim exposes createStereoPanner');
like($audio, qr/fn audio_stereo_panner_gains_clamp_and_node_round_trip/, 'with a stereo panner gains/node test');
like($design, qr/A7 WebAudio stereo panner node landed 2026-12-24/, 'the design note records the stereo panner');
like($acceptance, qr/A7 WebAudio stereo panner node landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 3: A7 media loop and default playback rate.
my $media = read_file("$leaf/src/media.rs");
like($media, qr/pub fn set_loop/, 'loop flag is settable');
like($media, qr/pub fn is_looping/, 'loop flag is readable');
like($media, qr/pub fn set_default_playback_rate/, 'default playback rate is settable');
like($media, qr/pub fn default_playback_rate/, 'default playback rate is readable');
like($media, qr/__jawn_media_set_loop/, 'the loop host call is present');
like($media, qr/__jawn_media_set_default_rate/, 'the default-rate host call is present');
like($media, qr/defaultPlaybackRate/, 'the shim exposes defaultPlaybackRate');
like($media, qr/fn media_loop_wraps_at_end_and_default_rate_is_stored/, 'with a loop/end and default-rate test');
like($design, qr/A7 media loop and default playback rate landed 2026-12-24/, 'the design note records media loop/default rate');
like($acceptance, qr/A7 media loop and default playback rate landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 4: A7 RTC data channel reliability configuration.
my $rtc = read_file("$leaf/src/rtc.rs");
like($rtc, qr/pub struct DataChannelReliability/, 'data channel reliability config is modelled');
like($rtc, qr/pub fn from_ordered/, 'reliability defaults from the ordered flag');
like($rtc, qr/pub fn validate/, 'reliability configuration is validated');
like($rtc, qr/InvalidConfiguration/, 'forbidden configurations are an RTC error');
like($rtc, qr/max_retransmits/, 'retransmit init field is carried');
like($rtc, qr/fn rtc_data_channel_reliability_validates_and_defaults/, 'with a reliability validation test');
like($design, qr/A7 RTC data channel reliability configuration landed 2026-12-24/, 'the design note records RTC reliability config');
like($acceptance, qr/A7 RTC data channel reliability configuration landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 5: A7 WebGL scissor box and color write mask state.
my $webgl = read_file("$shims/src/webgl.rs");
like($webgl, qr/pub fn set_scissor/, 'the scissor box is settable');
like($webgl, qr/pub fn set_scissor_test/, 'the scissor test toggle is settable');
like($webgl, qr/pub fn set_color_mask/, 'the color write mask is settable');
like($webgl, qr/__jawn_webgl_scissor/, 'the scissor host call is present');
like($webgl, qr/__jawn_webgl_color_mask/, 'the colorMask host call is present');
like($webgl, qr/scissor: function/, 'the shim exposes scissor');
like($webgl, qr/colorMask: function/, 'the shim exposes colorMask');
like($webgl, qr/fn webgl_scissor_and_color_mask_state_validate_and_round_trip/, 'with a scissor/color-mask state test');
like($design, qr/A7 WebGL scissor box and color mask state landed 2026-12-24/, 'the design note records scissor/color-mask state');
like($acceptance, qr/A7 WebGL scissor box and color mask state landed 2026-12-24/, 'and the acceptance plan records it');

done_testing();
