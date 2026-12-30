# tests-for: engine/crates/jawn-web-leaf/src/audio.rs engine/crates/jawn-web-leaf/src/media.rs engine/crates/jawn-web-leaf/src/rtc.rs engine/crates/jawn-web-shims/src/webgl.rs engine/crates/jawn-web/tests/a7_compat_harness.rs engine/crates/jawn-web/tests/a7_get_user_media_grant.rs engine/crates/jawn-web-host/src/permissions.rs engine/crates/jawn-web-host/src/page.rs scripts/jawn_web_harness.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A7 jawn-web slices toward testing: WebAudio compressor /
#            convolver / channel merge-split / spatial panner with a
#            stereo-aware render, media default-rate JSON + cue rendering +
#            remaining events, RTC reliability wiring + DTMF sender + transport
#            seam, WebGL stencil / polygon offset / line width, and the A7
#            compatibility harness pages (one runtime page per matrix row).
#            Crate tests cover behavior; this pins the modules, public APIs,
#            host/shim seams, the harness rows and the two landed-doc notes.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $leaf = "$root/engine/crates/jawn-web-leaf";
my $shims = "$root/engine/crates/jawn-web-shims";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $harness = read_file("$root/scripts/jawn_web_harness.pl");

# Slice 1: A7 WebAudio breadth.
my $audio = read_file("$leaf/src/audio.rs");
like($audio, qr/pub fn create_dynamics_compressor/, 'dynamics compressor nodes can be created');
like($audio, qr/pub fn set_compressor_threshold/, 'compressor threshold is settable');
like($audio, qr/pub fn create_convolver/, 'convolver nodes can be created');
like($audio, qr/pub fn set_convolver_buffer/, 'convolver impulse buffer is settable');
like($audio, qr/pub fn create_channel_merger/, 'channel merger nodes can be created');
like($audio, qr/pub fn create_channel_splitter/, 'channel splitter nodes can be created');
like($audio, qr/pub fn create_panner/, 'spatial panner nodes can be created');
like($audio, qr/fn sample_node_stereo/, 'the stereo render carries left/right through the graph');
like($audio, qr/__jawn_audio_create_compressor/, 'the compressor host call is present');
like($audio, qr/__jawn_audio_create_convolver/, 'the convolver host call is present');
like($audio, qr/__jawn_audio_create_channel_merger/, 'the merger host call is present');
like($audio, qr/__jawn_audio_create_panner/, 'the panner host call is present');
like($audio, qr/createDynamicsCompressor: function/, 'the shim exposes createDynamicsCompressor');
like($audio, qr/createConvolver: function/, 'the shim exposes createConvolver');
like($audio, qr/createChannelMerger: function/, 'the shim exposes createChannelMerger');
like($audio, qr/createPanner: function/, 'the shim exposes createPanner');
like($audio, qr/OfflineAudioContext/, 'OfflineAudioContext is tracked');
like($audio, qr/fn audio_dynamics_compressor_attenuates_and_round_trips/, 'with a compressor test');
like($audio, qr/fn audio_convolver_impulse_and_host_seam/, 'with a convolver test');
like($audio, qr/fn audio_channel_merger_splitter_and_panner_nodes/, 'with a merger/splitter/panner test');
like($audio, qr/fn audio_stereo_panner_applies_gains_in_stereo_render/, 'with a stereo-aware panner render test');
like($design, qr/A7 WebAudio breadth landed 2026-12-25/, 'the design note records WebAudio breadth');
like($acceptance, qr/A7 WebAudio compressor, convolver, channel merge\/split and spatial panner/, 'and the acceptance plan records it');

# Slice 2: A7 media breadth.
my $media = read_file("$leaf/src/media.rs");
like($media, qr/MediaEvent::LoadedData => "loadeddata"/, 'loadeddata event is named');
like($media, qr/MediaEvent::DurationChange => "durationchange"/, 'durationchange event is named');
like($media, qr/MediaEvent::CanPlayThrough => "canplaythrough"/, 'canplaythrough event is named');
like($media, qr/MediaEvent::Progress => "progress"/, 'progress event is named');
like($media, qr/pub fn abort\(/, 'media abort dispatches Abort/Emptied');
like($media, qr/pub fn suspend\(/, 'media suspend dispatches Suspend');
like($media, qr/pub fn active_cue_lines/, 'active cues render as overlay lines');
like($media, qr/defaultPlaybackRate/, 'defaultPlaybackRate is in the state JSON');
like($media, qr/default_playback_rate: i32/, 'SinkFrame carries the default rate');
like($media, qr/pub codec: String/, 'SinkFrame carries the seam codec');
like($media, qr/__jawn_media_active_cue_lines/, 'the active cue lines host call is present');
like($media, qr/__jawn_media_abort/, 'the abort host call is present');
like($media, qr/activeCues: function/, 'the shim exposes activeCues');
like($media, qr/onloadeddata: null/, 'the shim carries the remaining event handlers');
like($media, qr/fn media_remaining_events_dispatch_in_order/, 'with a remaining events test');
like($media, qr/fn media_default_rate_cues_and_state_json/, 'with a default-rate/cue/state test');
like($media, qr/fn media_sink_frame_reports_codec_and_rate/, 'with a sink-frame codec/rate test');
like($design, qr/A7 media breadth landed 2026-12-25/, 'the design note records media breadth');
like($acceptance, qr/A7 media default-rate state JSON, cue rendering and remaining events/, 'and the acceptance plan records it');

# Slice 3: A7 RTC breadth.
my $rtc = read_file("$leaf/src/rtc.rs");
like($rtc, qr/pub fn create_data_channel_with_reliability/, 'reliability-aware channel creation exists');
like($rtc, qr/__jawn_rtc_create_data_channel_reliable/, 'the reliability host call is present');
like($rtc, qr/maxRetransmits: retransmits/, 'the shim forwards maxRetransmits');
like($rtc, qr/maxPacketLifeTime: lifetime/, 'the shim forwards maxPacketLifeTime');
like($rtc, qr/pub struct DtmfSender/, 'a DTMF sender is modelled');
like($rtc, qr/pub fn insert_dtmf/, 'DTMF tones can be queued');
like($rtc, qr/__jawn_rtc_create_dtmf_sender/, 'the DTMF sender host call is present');
like($rtc, qr/createDTMFSender: function/, 'the shim exposes createDTMFSender');
like($rtc, qr/pub trait RtcTransport/, 'the native transport seam exists');
like($rtc, qr/pub struct RecordingRtcTransport/, 'a recording transport fake exists');
like($rtc, qr/fn rtc_reliability_reaches_create_data_channel_host_and_shim/, 'with a reliability wiring test');
like($rtc, qr/fn rtc_dtmf_sender_validates_and_queues_tones/, 'with a DTMF test');
like($rtc, qr/fn rtc_native_transport_seam_records_sends/, 'with a transport seam test');
like($design, qr/A7 RTC breadth landed 2026-12-25/, 'the design note records RTC breadth');
like($acceptance, qr/A7 RTC reliability wiring, DTMF sender and transport seam/, 'and the acceptance plan records it');

# Slice 4: A7 WebGL breadth.
my $webgl = read_file("$shims/src/webgl.rs");
like($webgl, qr/pub fn set_stencil_function/, 'the stencil function is settable');
like($webgl, qr/pub fn set_stencil_op/, 'stencil ops are settable');
like($webgl, qr/pub fn set_stencil_mask/, 'the stencil write mask is settable');
like($webgl, qr/pub fn set_clear_stencil/, 'clear stencil is settable');
like($webgl, qr/pub fn set_polygon_offset/, 'polygon offset is settable');
like($webgl, qr/pub fn set_line_width/, 'line width is settable');
like($webgl, qr/__jawn_webgl_stencil_func/, 'the stencilFunc host call is present');
like($webgl, qr/__jawn_webgl_polygon_offset/, 'the polygonOffset host call is present');
like($webgl, qr/__jawn_webgl_line_width/, 'the lineWidth host call is present');
like($webgl, qr/stencilFunc: function/, 'the shim exposes stencilFunc');
like($webgl, qr/polygonOffset: function/, 'the shim exposes polygonOffset');
like($webgl, qr/lineWidth: function/, 'the shim exposes lineWidth');
like($webgl, qr/Software raster seam/, 'the module documents the software raster seam');
like($webgl, qr/WebGL2 entry points/, 'the module documents the WebGL2 entry points');
like($webgl, qr/fn webgl_stencil_func_ops_mask_and_clear_state/, 'with a stencil state test');
like($webgl, qr/fn webgl_stencil_test_masks_pixels_in_raster/, 'with a stencil raster test');
like($webgl, qr/fn webgl_polygon_offset_and_line_width_state_validate/, 'with a polygon offset/line width test');
like($design, qr/A7 WebGL breadth landed 2026-12-25/, 'the design note records WebGL breadth');
like($acceptance, qr/A7 WebGL stencil, polygon offset and line width landed 2026-12-25/, 'and the acceptance plan records it');

# Slice 5: A7 compatibility harness pages.
my $harness_test = read_file("$crate/tests/a7_compat_harness.rs");
like($harness_test, qr/pub const ORACLE_ROWS/, 'the harness carries the reference oracle table');
like($harness_test, qr/id: "canvas2d"/, 'the harness covers canvas2d');
like($harness_test, qr/id: "webgl"/, 'the harness covers webgl');
like($harness_test, qr/id: "rtc_datachannel"/, 'the harness covers the RTC data channel');
like($harness_test, qr/id: "get_user_media"/, 'the harness covers getUserMedia');
like($harness_test, qr/id: "mse"/, 'the harness covers MSE');
like($harness_test, qr/id: "webaudio"/, 'the harness covers WebAudio');
like($harness_test, qr/fn a7_compat_matrix_rows_report_pass_or_shim/, 'with the matrix row test');
like($harness, qr/a7_canvas2d/, 'the harness script reports the canvas2d row');
like($harness, qr/a7_webgl/, 'the harness script reports the webgl row');
like($harness, qr/a7_rtc_datachannel/, 'the harness script reports the rtc_datachannel row');
like($harness, qr/a7_get_user_media/, 'the harness script reports the get_user_media row');
like($harness, qr/a7_mse/, 'the harness script reports the mse row');
like($harness, qr/a7_webaudio/, 'the harness script reports the webaudio row');
like($harness, qr/a7_matrix => run_cargo_test/, 'the harness script runs the A7 matrix test');
like($design, qr/A7 compatibility harness landed 2026-12-25/, 'the design note records the harness');
like($acceptance, qr/A7 compatibility harness runtime pages landed 2026-12-25/, 'and the acceptance plan records it');

# Slice 6: A4.11 getUserMedia host grant (job 00000885).
my $grant = read_file("$crate/tests/a7_get_user_media_grant.rs");
like($grant, qr/fn untrusted_origin_get_user_media_rejects_not_allowed/,
    'the host-grant test covers the untrusted NotAllowedError');
like($grant, qr/fn first_party_prompt_grant_returns_a_media_stream_backed_by_the_capture_seam/,
    'and the prompt-granted MediaStream backed by the capture seam');
like($grant, qr/fn display_capture_asks_for_display_capture_and_stored_grant_returns_a_stream/,
    'and display capture');
like($rtc, qr/pub trait CaptureGrant/, 'the RTC leaf exposes the host capture grant seam');
like($rtc, qr/install_host_functions_with_grant/, 'the hub installs with a host capture grant');
like($rtc, qr/function mediaStream\(raw\)/, 'the shim returns a MediaStream-shaped object');
like($rtc, qr/denied\.name = "NotAllowedError"/, 'a denied capture rejects with NotAllowedError');
my $permissions = read_file("$root/engine/crates/jawn-web-host/src/permissions.rs");
like($permissions, qr/pub struct PermissionCaptureGrant/, 'the permission broker owns the per-origin capture grant');
like($permissions, qr/impl CaptureGrant for PermissionCaptureGrant/, 'and implements the RTC capture grant trait');
my $page_rs = read_file("$root/engine/crates/jawn-web-host/src/page.rs");
like($page_rs, qr/pub fn install_rtc_host_functions_for/, 'Page wires the host grant for a page URL');
like($design, qr/A4\.11 getUserMedia host grant landed 2026-12-30/, 'the design note records the host grant');
like($acceptance, qr/A4\.11 getUserMedia host grant \(2026-12-30, job 00000885\)/, 'and the acceptance doc records it');


done_testing();
