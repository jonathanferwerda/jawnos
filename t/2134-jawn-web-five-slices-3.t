# tests-for: engine/crates/jawn-web-a11y/src/accessibility.rs engine/crates/jawn-web-leaf/src/audio.rs engine/crates/jawn-web-net/src/trust.rs engine/crates/jawn-web-net/src/net.rs engine/crates/jawn-web-dom/src/canvas.rs engine/crates/jawn-web-host/src/modules.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five jawn-web slices: A9 accessibility keyboard focus navigation,
#            A7 audio scheduled automation, A5 custom root store, A7 canvas
#            gradients and clipping, and A4.1 module live bindings. The crate
#            tests (run by t/2105) cover behavior; this pins the modules,
#            entry points and docs.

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
my $netdir = "$root/engine/crates/jawn-web-net";
my $a11ydir = "$root/engine/crates/jawn-web-a11y";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: A9 accessibility keyboard focus navigation.
my $accessibility = read_file("$a11ydir/src/accessibility.rs");
like($accessibility, qr/pub focusable: bool/, 'accessibility nodes carry focusability');
like($accessibility, qr/pub tab_index: i32/, 'and their tabindex');
like($accessibility, qr/pub fn focusable_nodes\b/, 'focusable nodes are listed in tab order');
like($accessibility, qr/pub fn next_focusable\b/, 'and next/previous focus wraps');
like($accessibility, qr/pub fn focused_node\b/, 'the focused node is exposed');
like($accessibility, qr/pub fn focus_accessibility_node\b/, 'focus can move through the tree');
like($accessibility, qr/pub fn activate_accessibility_node\b/, 'and activation runs the default click');
like($design, qr/A9 accessibility keyboard focus navigation landed 2026-12-24/,
	'the design note records accessibility focus navigation');
like($acceptance, qr/A9 accessibility keyboard focus navigation landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A7 audio scheduled automation.
my $audio = read_file("$leaf/src/audio.rs");
like($audio, qr/pub enum AutomationEvent\b/, 'audio automation events are exposed');
like($audio, qr/pub fn set_value_at_time\b/, 'instant value scheduling is present');
like($audio, qr/pub fn linear_ramp_to_value_at_time\b/, 'linear ramps are present');
like($audio, qr/pub fn exponential_ramp_to_value_at_time\b/, 'exponential ramps are present');
like($audio, qr/pub fn set_target_at_time\b/, 'target-time scheduling is present');
like($audio, qr/pub fn cancel_scheduled_values\b/, 'scheduled values can be cancelled');
like($audio, qr/__jawn_audio_linear_ramp/, 'the host function bridge is present');
like($design, qr/A7 audio scheduled automation landed 2026-12-24/,
	'the design note records audio automation');
like($acceptance, qr/A7 audio scheduled automation landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A5 custom root store.
my $trust = read_file("$netdir/src/trust.rs");
my $net = read_file("$netdir/src/net.rs");
like($trust, qr/pub struct RootStore\b/, 'the root store is present');
like($trust, qr/pub fn add_pem\b/, 'PEM roots parse');
like($trust, qr/replace_system_roots/, 'and can replace platform roots');
like($net, qr/pub fn with_root_store\b/, 'the native-tls transport installs a root store');
like($net, qr/disable_built_in_roots/, 'and disables built-in roots when replacing');
like($net, qr/pub fn with_native_tls_root_store\b/, 'Networks can trust a custom root store');
like($design, qr/A5 custom root store landed 2026-12-24/,
	'the design note records the custom root store');
like($acceptance, qr/A5 custom root store landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A7 canvas gradients and clipping.
my $canvas = read_file("$domdir/src/canvas.rs");
like($canvas, qr/pub struct Gradient\b/, 'canvas gradients are present');
like($canvas, qr/pub fn set_fill_gradient\b/, 'and set the fill style');
like($canvas, qr/pub fn clip_rect\b/, 'rectangular clipping is present');
like($canvas, qr/pub fn clip\(/, 'and clips from the current path');
like($canvas, qr/__jawn_canvas_fill_linear_gradient/, 'the gradient host function is present');
like($canvas, qr/createLinearGradient: function/, 'the JS shim creates gradients');
like($design, qr/A7 canvas gradients and clipping landed 2026-12-24/,
	'the design note records canvas gradients and clipping');
like($acceptance, qr/A7 canvas gradients and clipping landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A4.1 module live bindings.
my $modules = read_file("$host/src/modules.rs");
like($modules, qr/Object\.defineProperty\(__exports/, 'exports are defined as live getters');
like($modules, qr/fn rewrite_bindings\b/, 'imported bindings are rewritten to registry reads');
like($modules, qr/__JAWN_DEPS__\[id\] \|\| id/, 'specifiers resolve through the dependency map');
like($modules, qr/live_bindings_reflect_mutation_under_jawnjs/, 'and a jawnjs test proves mutation is live');
like($design, qr/A4\.1 module live bindings landed 2026-12-24/,
	'the design note records module live bindings');
like($acceptance, qr/A4\.1 module live bindings landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
