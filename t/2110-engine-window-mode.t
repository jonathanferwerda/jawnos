# tests-for: engine/crates/jawn-ui/src/screen_mode.rs engine/crates/jawn-ui/src/coordinator.rs engine/crates/jawn-ui/src/wayland.rs engine/crates/jawn-ui/src/lib.rs engine/crates/jawn-ui/examples/screen.rs lib/JawnOS/Domain/UiProtocol.pm docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the A1 per-window solo/coordinator switch: a window profile and
#            mode actions, page-window app-id binding, the unified screen
#            runner and the coordinator/widgets switch controls.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Slurp qw(read_file);
use Test::More;
use JawnOSTest;

my $root = abs_path("$FindBin::Bin/..");
my $mode = read_file("$root/engine/crates/jawn-ui/src/screen_mode.rs");
my $coord = read_file("$root/engine/crates/jawn-ui/src/coordinator.rs");
my $wayland = read_file("$root/engine/crates/jawn-ui/src/wayland.rs");
my $example = read_file("$root/engine/crates/jawn-ui/examples/screen.rs");
my $lib = read_file("$root/engine/crates/jawn-ui/src/lib.rs");
my $domain = read_file("$root/lib/JawnOS/Domain/UiProtocol.pm");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $matrix = read_file("$root/docs/engine-a-compatibility.md");

like($mode, qr/^pub enum ScreenMode\b/m, 'the screen mode type exists');
like($mode, qr/^pub struct WindowProfile\b/m, 'and the per-window profile');
like($mode, qr/fn surface_app_id\(/, 'a solo window binds its page-window id');
like($mode, qr/fn apply_action\(/, 'and mode actions switch it');
like($mode, qr/window\.mode:switch/, 'including the switch action');
like($mode, qr/COORDINATOR_APP_ID/, 'with the coordinator app id');
like($coord, qr/coordinator\.mode/, 'the coordinator bar has the switch control');
like($coord, qr/ACTION_MODE_SWITCH/, 'with the window mode action');
like($wayland, qr/pub fn set_title\(/, 'Wayland can update the title');
like($wayland, qr/pub fn set_app_id\(/, 'and the app_id');
like($wayland, qr/pub fn set_window_identity\(/, 'together');
like($example, qr/--mode/, 'the screen runner takes a mode');
like($example, qr/--window-id/, 'and a page-window id');
like($example, qr/--solo-bridge/, 'with per-mode bridge overrides');
like($example, qr/engine_coordinator_bridge\.pl/, 'and a coordinator bridge default');
like($example, qr/action_switches_mode/, 'the runner intercepts mode actions');
like($example, qr/set_window_identity/, 'updating the surface on switch');
like($lib, qr/mod screen_mode;/, 'lib.rs exposes the screen mode module');
like($lib, qr/pub use screen_mode::\{/, 'and re-exports its types');
like($domain, qr/'window\.mode:switch'/, 'the Widgets demo can ask for the switch');

ok(subs::provides('ui_protocol_state'), 'the domain still maps the protocol builder');
my $state = subs::ui_protocol_state('widgets', 480, 320, undef, 1);
my ($mode_item) = grep {
	ref $_ eq 'HASH' && ($_->{'id'} // '') eq 'mode'
} @{ $state->{'items'} || [] };
is(ref $mode_item eq 'HASH' ? $mode_item->{'action'} : undef, 'window.mode:switch',
	'the Widgets screen has a mode switch button');

like($design, qr/A1 per-window solo\/coordinator switch landed/,
	'the design note records the per-window switch');
like($matrix, qr/per-window solo\/coordinator switch landed/,
	'and the acceptance plan records it');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	my $out = `'$cargo' test --offline --manifest-path '$root/engine/Cargo.toml' -p jawn-ui screen_mode 2>&1`;
	is($? >> 8, 0, 'cargo screen_mode tests pass') or diag($out);
	like($out, qr/screen_mode::tests::mode_actions_switch_a_window_and_toggle_changes_back/,
		'the mode switch test ran');
}

done_testing();
