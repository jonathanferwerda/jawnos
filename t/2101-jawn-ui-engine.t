# tests-for: engine/Cargo.toml engine/Cargo.lock engine/crates/jawn-ui/ engine/crates/jawn-ui/src/host.rs engine/crates/jawn-ui/src/bridge.rs engine/crates/jawn-ui/src/text.rs engine/crates/jawn-ui/src/shape.rs engine/crates/jawn-ui/src/input.rs engine/crates/jawn-ui/src/json.rs engine/crates/jawn-ui/src/protocol.rs engine/crates/jawn-ui/src/android.rs engine/crates/jawn-ui/src/android_abi.rs engine/crates/jawn-ui/src/clock.rs engine/crates/jawn-ui/examples/host.rs engine/crates/jawn-ui/examples/bridge.rs engine/crates/jawn-ui/examples/clock.rs scripts/engine_clock_state.pl scripts/build_engine.pl docs/compositor-backed-engine.md docs/THIRD-PARTY.md
# covers:    the B engine spine: jawn-ui is a workspace member, its retained
#            scene/damage/idle model and CPU fallback build and pass their
#            tests, and the design note names B as the active checkpoint with A
#            as the long-term web-engine destination.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawn-ui";

my $workspace = read_file($manifest);
like($workspace, qr/"crates\/jawn-ui"/, 'jawn-ui is a Cargo workspace member');
like(read_file("$crate/Cargo.toml"), qr/^name = "jawn-ui"$/m,
	'the crate manifest names jawn-ui');
like(read_file("$crate/src/lib.rs"), qr/pub use scene::\{Node, NodeId, Paint, Scene\}/,
	'the public spine exposes the scene types');
like(read_file("$crate/src/lib.rs"), qr/pub use text::\{text_size, GLYPH_HEIGHT, GLYPH_WIDTH\}/,
	'and text metrics');
like(read_file("$crate/src/lib.rs"), qr/pub use input::/, 'and input events');
like(read_file("$crate/src/lib.rs"), qr/pub use protocol::/, 'and the state/action protocol');
like(read_file("$crate/src/lib.rs"), qr/pub use android::/, 'and the Android conversion seam');
like(read_file("$crate/src/lib.rs"), qr/pub use clock::/, 'and the native Clock screen');
like(read_file("$crate/src/lib.rs"), qr/pub use renderer::RenderTarget/,
	'the scene paints through the render-target seam');
like(read_file("$crate/src/lib.rs"), qr/pub use host::Host/,
	'the runnable host is exported');
like(read_file("$crate/src/host.rs"), qr/pub struct Host/,
	'the host owns the scene and frame');
like(read_file("$crate/src/bridge.rs"), qr/pub struct Bridge/,
	'the live line bridge is present');
like(read_file("$crate/src/lib.rs"), qr/pub use bridge::Bridge/,
	'and exported from the crate root');
like(read_file("$crate/examples/bridge.rs"), qr/Bridge::new/,
	'with a stdin/stdout example');
like(read_file("$crate/src/host.rs"), qr/fn host_renders_only_changed_frames/,
	'and its test observes idle frames producing nothing');
like(read_file("$crate/src/wayland.rs"), qr/pub struct WaylandHost/,
	'the Wayland host drives the event loop');
like(read_file("$crate/src/wayland.rs"), qr/impl Dispatch<wl_seat::WlSeat/,
	'and binds the Wayland seat');
like(read_file("$crate/src/wayland.rs"), qr/fn configure_updates_size_and_ignores_zero/,
	'and its test checks configure size changes');
like(read_file("$crate/src/wayland.rs"), qr/pub fn page_surface_app_id/,
	'the Wayland adapter names per-window content surfaces');
like(read_file("$crate/src/wayland.rs"), qr/pub fn open_with_app_id/,
	'and opens a toplevel with an app id');
like(read_file("$crate/src/wayland.rs"), qr/fn page_surface_app_id_prefixes_and_normalises/,
	'with an app-id normalisation test');
like(read_file("$crate/src/lib.rs"), qr/pub use wayland::\{[\s\S]*page_surface_app_id/,
	'and exports the page-surface helper');
like(read_file("$crate/src/text.rs"), qr/pub fn draw_text/,
	'the text rasterizer paints glyph runs');
like(read_file("$crate/src/text.rs"), qr/fn scale_doubles_glyph_pixels/,
	'with a scale test');
like(read_file("$crate/src/text.rs"), qr/pub enum FontFamily/,
	'the text rasterizer selects a font family');
like(read_file("$crate/src/text.rs"), qr/pub fn text_size_styled/,
	'and shapes styled text for measurement');
like(read_file("$crate/src/text.rs"), qr/pub fn draw_text_styled/,
	'and draws aligned shaped text');
like(read_file("$crate/src/lib.rs"), qr/draw_text_styled/,
	'and exports the styled text API');
like(read_file("$crate/src/shape.rs"), qr/pub fn rounded_rect/,
	'the shape rasterizer draws rounded rectangles');
like(read_file("$crate/src/shape.rs"), qr/pub fn circle/,
	'and circles');
like(read_file("$crate/src/scene.rs"), qr/pub fn hit_test/,
	'the scene hit-tests visible nodes');
like(read_file("$crate/src/input.rs"), qr/pub struct InputState/,
	'the input state is pure and testable');
like(read_file("$crate/src/input.rs"), qr/pub fn key_from_evdev/,
	'and evdev keys translate');
like(read_file("$crate/src/input.rs"), qr/fn pointer_press_and_release_click_the_topmost_node/,
	'with a hit-test click test');
like(read_file("$crate/src/json.rs"), qr/pub fn parse/,
	'the in-tree JSON parser handles protocol lines');
like(read_file("$crate/src/protocol.rs"), qr/pub enum Message/,
	'the one-line state/action protocol is exported');
like(read_file("$crate/src/protocol.rs"), qr/fn state_message_roundtrips_as_one_line/,
	'with a roundtrip test');
like(read_file("$crate/src/protocol.rs"), qr/pub struct UiState/,
	'and state/action types');
like(read_file("$crate/src/host.rs"), qr/pub fn set_state/,
	'the host applies Manager state snapshots');
like(read_file("$crate/src/host.rs"), qr/pub fn input/,
	'and routes input events');
like(read_file("$crate/src/host.rs"), qr/fn host_applies_state_and_turns_clicks_into_actions/,
	'with a click-to-action test');
like(read_file("$crate/src/android.rs"), qr/pub fn write_frame_to_slice/,
	'the Android adapter converts frame formats');
like(read_file("$crate/src/android.rs"), qr/pub struct AndroidSurface/,
	'and wraps ANativeWindow');
like(read_file("$crate/src/android.rs"), qr/pub struct AndroidHost/,
	'and the runnable Android host');
like(read_file("$crate/src/android_abi.rs"), qr/jawn_ui_android_attach/,
	'and exports the Android C ABI for the app JNI shim');
like(read_file("$crate/src/android_abi.rs"), qr/jawn_ui_android_present/,
	'including present and state/compat calls');
like(read_file("$crate/Cargo.toml"), qr/crate-type = \["rlib", "cdylib"\]/,
	'and builds a cdylib for Android');
like(read_file("$root/scripts/build_engine.pl"), qr/libjawn_ui\.so/,
	'and the Android engine build stages libjawn_ui.so');
like(read_file("$crate/src/android.rs"), qr/fn rgba_format_premultiplies_and_honours_stride/,
	'with a conversion test');
like(read_file("$crate/src/clock.rs"), qr/pub struct ClockScreen/,
	'the Clock screen builds Manager state into UiState');
like(read_file("$crate/src/clock.rs"), qr/fn eastern_time_handles_dst_boundaries/,
	'with an Eastern DST boundary test');
like(read_file("$crate/src/clock.rs"), qr/fn parses_the_manager_clock_state_shape/,
	'and parses the Manager clock state shape');
like(read_file("$crate/examples/clock.rs"), qr/WaylandHost::open/,
	'a runnable Clock screen example exists');
like(read_file("$crate/src/coordinator.rs"), qr/pub struct CoordinatorScreen/,
	'the native coordinator screen parses the compositor list');
like(read_file("$crate/examples/coordinator.rs"), qr/WaylandHost::open_with_app_id/,
	'and has a runnable Wayland example');
like(read_file("$root/scripts/engine_clock_state.pl"), qr/subs::clock_state/,
	'the state helper reads the existing clock route function');
my $clock_script_check = `'$^X' -c '$root/scripts/engine_clock_state.pl' 2>&1`;
is($? >> 8, 0, 'engine_clock_state.pl compiles') or diag($clock_script_check);
like(read_file("$crate/src/lib.rs"), qr/pub use wayland_buffer::\{argb_word, clip_damage, ShmBuffer\}/,
	'and exposes the Wayland buffer mapping');
like(read_file("$crate/src/renderer.rs"), qr/pub trait RenderTarget/,
	'the renderer seam is a small target trait');
like(read_file("$crate/src/renderer.rs"), qr/fn clear_rect/,
	'a target clears only the damage rectangle');
like(read_file("$crate/src/scene.rs"), qr/pub fn paint_damage/,
	'and the CPU paint clips to the damage rectangle');
like(read_file("$crate/src/gpu.rs"), qr/pub struct GpuRenderer/,
	'the optional wgpu renderer is present');
like(read_file("$crate/src/gpu.rs"), qr/fn gpu_renders_a_scene_when_an_adapter_is_available/,
	'and carries its own headless test');
like(read_file("$crate/src/wayland.rs"), qr/pub struct WaylandWindow/,
	'the optional Wayland surface adapter is present');
like(read_file("$crate/src/wayland_buffer.rs"), qr/pub struct ShmBuffer/,
	'and the wl_shm mapping is dependency-free');
like(read_file("$crate/examples/wayland_demo.rs"), qr/WaylandWindow::open/,
	'a bounded live-session demo exists for the adapter');
like(read_file("$crate/examples/host.rs"), qr/WaylandHost::open/,
	'a runnable host example exists');
like(read_file("$crate/examples/host.rs"), qr/app\.run\(seconds\)/,
	'and runs the bounded event loop');
my $toml = read_file("$crate/Cargo.toml");
like($toml, qr/^gpu = \["dep:wgpu"\]$/m, 'the gpu feature is opt-in');
like($toml, qr/^wayland = \["dep:wayland-client", "dep:wayland-protocols", "dep:libc"\]$/m,
	'and the wayland feature carries its own dependencies');
like($toml, qr/^x11 = \["dep:libc"\]$/m,
	'and the x11 feature is opt-in');
like(read_file("$crate/src/lib.rs"), qr/pub use x11::X11Window/,
	'the optional X11 window adapter is exported');
like(read_file("$crate/src/x11.rs"), qr/pub struct X11Window/,
	'with an Xlib window that presents frames and input');
like($toml, qr/^android = \[\]$/m, 'and the android feature is dependency-free');
like($toml, qr/name = "wayland_demo"[\s\S]*required-features = \["wayland"\]/,
	'the Wayland demo is gated on the wayland feature');
like($toml, qr/name = "host"[\s\S]*required-features = \["wayland"\]/,
	'the runnable host example is gated on the wayland feature');
like($toml, qr/name = "clock"[\s\S]*required-features = \["wayland"\]/,
	'the Clock screen example is gated on the wayland feature');
like($toml, qr/name = "jawn-ui-host"[\s\S]*path = "src\/bin\/jawn_ui_host\.rs"[\s\S]*required-features = \["wayland"\]/,
	'the staged UI host bin is gated on the wayland feature');
like(read_file("$crate/src/bin/jawn_ui_host.rs"), qr/WaylandHost::open/,
	'the UI host bin opens the Wayland host');
like(read_file("$root/scripts/build_web.pl"), qr/jawn-ui-host/,
	'and scripts/build_web.pl stages it');

my $doc = read_file("$root/docs/compositor-backed-engine.md");
like($doc, qr/\*\*A \(destination\):\*\*/, 'the design note names A as the destination');
like($doc, qr/\*\*B \(checkpoint\):\*\*/, 'and B as the active checkpoint');
like($doc, qr/Runnable host landed/, 'and records the runnable host landing');
unlike($doc, qr/Write a full browser engine from scratch/,
	'the design note no longer rejects our own engine');
like($doc, qr/JawnOS is building its own `jawn-web` engine/,
	'and names jawn-web as the A engine');
like($doc, qr/own engine, chosen/, 'with the own engine chosen in the options table');
like($doc, qr/Text, shapes, input, the Manager state\/action protocol and the Android adapter/,
	'and the text/input/protocol/Android landing');
like($doc, qr/Damage-clipped CPU painting landed/,
	'and records damage-clipped CPU painting');
like($doc, qr/Live line bridge landed/,
	'and the engine-side live line bridge');
like($doc, qr/Font selection and text shaping landed/,
	'and records text shaping and font selection');
like($doc, qr/A3 text Latin-1 glyph coverage landed 2026-12-23/,
	'and records Latin-1 glyph coverage');
like($doc, qr/A3 text punctuation and currency glyphs landed 2026-12-23/,
	'and records punctuation and currency glyphs');
like($doc, qr/A3 text Latin Extended-A glyph coverage landed 2026-12-23/,
	'and records Latin Extended-A glyph coverage');
like($doc, qr/A3 text Greek glyph coverage landed 2026-12-23/,
	'and records Greek glyph coverage');
like($doc, qr/A3 text Cyrillic glyph coverage landed 2026-12-23/,
	'and records Cyrillic glyph coverage');
like($doc, qr/A3 text wrapping helper landed 2026-12-23/,
	'and records the text wrapping helper');
like(read_file("$crate/src/text.rs"), qr/pub fn wrap_text/,
	'the text stack wraps lines to a width');
like(read_file("$crate/src/lib.rs"), qr/wrap_text/,
	'and exports the wrapping helper');
like($doc, qr/A3 text ellipsize helper landed 2026-12-23/,
	'and records the ellipsize helper');
like(read_file("$crate/src/text.rs"), qr/pub fn ellipsize/,
	'the text stack ellipsizes to a width');
like(read_file("$crate/src/lib.rs"), qr/ellipsize/,
	'and exports the ellipsize helper');
like($doc, qr/A3 text line-height support landed 2026-12-23/,
	'and records line-height support');
like(read_file("$crate/src/text.rs"), qr/pub fn with_line_height/,
	'the text style has a line height');
like($doc, qr/A3 text arrows and math glyphs landed 2026-12-23/,
	'and records arrow/math glyphs');
like($doc, qr/A3 text accented Greek glyphs landed 2026-12-23/,
	'and records accented Greek glyphs');
like($doc, qr/A3 text underline styling landed 2026-12-23/,
	'and records underline styling');
like(read_file("$crate/src/text.rs"), qr/pub fn with_underline/,
	'the text style can underline lines');
like($doc, qr/A3 text wrapped block measurement landed 2026-12-23/,
	'and records wrapped block measurement');
like(read_file("$crate/src/text.rs"), qr/pub fn wrap_text_size/,
	'the text stack measures wrapped blocks');
like(read_file("$crate/src/lib.rs"), qr/wrap_text_size/,
	'and exports the wrapped size helper');
like($doc, qr/A3 text wrapped drawing helper landed 2026-12-23/,
	'and records the wrapped drawing helper');
like(read_file("$crate/src/text.rs"), qr/pub fn draw_text_wrapped/,
	'the text stack draws wrapped text');
like(read_file("$crate/src/lib.rs"), qr/draw_text_wrapped/,
	'and exports the wrapped drawing helper');
like($doc, qr/A3 text strikethrough and overline styling landed 2026-12-23/,
	'and records strikethrough and overline styling');
like(read_file("$crate/src/text.rs"), qr/pub fn with_strikethrough/,
	'the text style can strike and overline lines');
like($doc, qr/Manager-side Clock stream landed/,
	'and the Manager-side Clock stream');
like($doc, qr/First native Clock screen landed/,
	'and the first native Clock screen landing');
like(read_file("$root/docs/THIRD-PARTY.md"), qr/5x7 bitmap font glyph data/,
	'the bundled public-domain font data is noticed');

# Prefer cargo on PATH, then the usual rustup location; skip when neither exists.
my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 18 unless length $cargo;

	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-ui 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawn-ui passes') or diag($out);
	like($out, qr/test result: ok\./, 'the scene model tests ran');
	like($out, qr/latin1_accented_letters_compose_and_draw/,
		'the Latin-1 glyph tests ran');
	like($out, qr/punctuation_and_currency_glyphs_have_shapes/,
		'the punctuation glyph test ran');
	like($out, qr/latin_extended_a_glyphs_compose_and_shape/,
		'the Latin Extended-A glyph test ran');
	like($out, qr/greek_glyphs_have_shapes/,
		'the Greek glyph test ran');
	like($out, qr/cyrillic_glyphs_have_shapes/,
		'the Cyrillic glyph test ran');
	like($out, qr/wrap_text_breaks_at_spaces_hyphens_and_cjk/,
		'the text wrapping tests ran');
	like($out, qr/ellipsize_fits_text_to_width_with_ellipsis/,
		'the ellipsize test ran');
	like($out, qr/line_height_changes_line_steps/,
		'the line-height test ran');
	like($out, qr/arrows_and_math_glyphs_have_shapes/,
		'the arrow/math glyph test ran');
	like($out, qr/greek_accented_glyphs_compose/,
		'the accented Greek test ran');
	like($out, qr/underline_draws_a_line_under_the_text/,
		'the underline test ran');
	like($out, qr/wrap_text_size_measures_the_wrapped_block/,
		'the wrapped block size test ran');
	like($out, qr/draw_text_wrapped_paints_lines_and_clips_to_bounds/,
		'the wrapped drawing test ran');
	like($out, qr/strikethrough_and_overline_draw_text_lines/,
		'the strikethrough/overline test ran');
	my $android = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-ui --features android 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawn-ui --features android passes') or diag($android);
	like($android, qr/rgba_format_premultiplies_and_honours_stride/, 'the Android conversion tests ran');
	SKIP: {
		skip 'libX11 is not available', 2
			unless system('pkg-config --exists x11 2>/dev/null') == 0;
		my $x11 = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-ui --features x11 x11 2>&1`;
		is($? >> 8, 0, 'cargo test -p jawn-ui --features x11 passes') or diag($x11);
		like($x11, qr/keysym_mapping_covers_named_and_character_keys/,
			'the X11 adapter tests ran');
	}
}

done_testing();
