# tests-for: kernel/crates/j-input/src/lib.rs kernel/crates/j-input/src/usb_hid.rs kernel/crates/j-compositor/src/lib.rs kernel/crates/j-compositor/src/port.rs desktop/compositor/wm.c docs/j-kernel.md
# covers:    Slice 5 follow-up (job 00001338): the host-testable compositor
#            port model (j-compositor::port, the JawnOS desktop window-manager
#            policy from desktop/compositor/wm.c over the J display/input
#            mechanisms) and the USB HID boot-protocol keyboard/mouse decoder
#            (j-input::usb_hid), with host tests and the docs current.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");

# --- static contract ---------------------------------------------------------

my $port = read_file("$root/kernel/crates/j-compositor/src/port.rs");
like($port, qr/^\/\/! J compositor port model/m, 'j-compositor has the port model module');
like($port, qr/pub struct Wm \{/, 'the window-manager port model exists');
like($port, qr/pub struct WmWindow \{/, 'native windows are modelled');
like($port, qr/pub struct PageWindow \{/, 'page windows are modelled');
like($port, qr/pub enum PageActionKind \{/, 'the page title-bar actions are modelled');
like($port, qr/pub const COORDINATOR_APP: &str = "jawnos-coordinator";/, 'the coordinator bar app id is pinned');
like($port, qr/pub const COORDINATOR_BAR_HEIGHT: i32 = 32;/, 'and its 32-pixel strip height');
like($port, qr/pub const PAGE_SURFACE_PREFIX: &str = "jawnos-window:";/, 'the page-surface app id prefix is pinned');
like($port, qr/pub const EDGE_LEFT: u8 = 4;/, 'resize edges use the wlroots bit positions');
like($port, qr/pub fn add\(/, 'the model adds windows');
like($port, qr/pub fn focus\(/, 'focuses and raises a window');
like($port, qr/pub fn cycle\(/, 'cycles focus over the visible stack');
like($port, qr/pub fn switch_desk\(/, 'switches desks');
like($port, qr/pub fn layout\(/, 'lays out the usable area and the bar');
like($port, qr/pub fn at\(/, 'hit-tests the topmost window');
like($port, qr/pub fn resize_at\(/, 'computes resize edges');
like($port, qr/pub fn stack_order\(/, 'orders the visible native stack');
like($port, qr/pub fn stack_rows\(/, 'reports the combined stack with occlusion');
like($port, qr/pub fn page_set\(/, 'registers page window rows');
like($port, qr/pub fn page_focus\(/, 'focuses a page row');
like($port, qr/pub fn page_settle_focus\(/, 'settles focus after a page report');
like($port, qr/pub fn page_action_add\(/, 'queues page title-bar actions');
like($port, qr/pub fn page_action_take_for\(/, 'drains actions per page id');
like($port, qr/fn adds_windows_focuses_stacks_and_lays_out_the_coordinator_bar/, 'the window/focus/bar host test is present');
like($port, qr/fn floating_fullscreen_minimized_and_usable_area/, 'the floating/fullscreen/minimise host test is present');
like($port, qr/fn desks_cycle_and_switch/, 'the desk/cycle host test is present');
like($port, qr/fn resize_edges_and_at_follow_the_stack/, 'the resize-edge/occlusion host test is present');
like($port, qr/fn page_windows_actions_and_occlusion/, 'the page-window/action host test is present');
like($port, qr/fn bounds_and_refusals/, 'the bounded-table refusal host test is present');
my $comp_lib = read_file("$root/kernel/crates/j-compositor/src/lib.rs");
like($comp_lib, qr/^pub mod port;$/m, 'j-compositor exports the port module');
my $wm_c = read_file("$root/desktop/compositor/wm.c");
like($wm_c, qr/void jw_wm_layout\(jw_wm \*wm\)/, 'the C window-manager policy the port mirrors is still in desktop/compositor/wm.c');

my $hid = read_file("$root/kernel/crates/j-input/src/usb_hid.rs");
like($hid, qr/pub const HID_KEYBOARD_REPORT_LEN: usize = 8;/, 'the 8-byte USB HID keyboard boot report is pinned');
like($hid, qr/pub const HID_MOUSE_REPORT_LEN: usize = 3;/, 'the 3-byte USB HID mouse boot report is pinned');
like($hid, qr/pub struct HidKeyboard \{/, 'the stateful HID keyboard decoder exists');
like($hid, qr/pub struct HidMouse \{/, 'the stateful HID mouse decoder exists');
like($hid, qr/pub struct HidEvents \{/, 'decoded events are a bounded list');
like($hid, qr/pub fn hid_usage_to_scancode\(/, 'HID page-0x07 usages map to PC set-1 scancodes');
like($hid, qr/pub const HID_MOD_LSHIFT: u8 = 1 << 1;/, 'the keyboard modifier bits are pinned');
like($hid, qr/pub fn report_with_wheel\(/, 'the mouse report decodes buttons, motion and the wheel');
like($hid, qr/fn keyboard_report_decodes_modifiers_presses_and_releases/, 'the keyboard report host test is present');
like($hid, qr/fn keyboard_report_ignores_phantom_and_unmapped_usages/, 'the phantom/unmapped host test is present');
like($hid, qr/fn mouse_report_decodes_buttons_motion_and_wheel/, 'the mouse report host test is present');
my $input_lib = read_file("$root/kernel/crates/j-input/src/lib.rs");
like($input_lib, qr/^pub mod usb_hid;$/m, 'j-input exports the USB HID module');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/### Slice 5 — Display, input and the compositor port/, 'docs/j-kernel.md has the Slice 5 section');
like($doc, qr/\*\*Slice 5 follow-up built \(job 00001338/, 'the follow-up port model is recorded built');
like($doc, qr/kernel\/crates\/j-compositor\/src\/port\.rs/, 'the docs name the compositor port model');
like($doc, qr/kernel\/crates\/j-input\/src\/usb_hid\.rs/, 'and the USB HID decoder');
like($doc, qr/USB HID boot-protocol/, 'describing the USB HID boot-protocol seam');
like($doc, qr/ks5 VM 104/, 'the kernel VM runs on ks5 VM 104');
like($doc, qr/t\/2389-j-compositor-port\.t/, 'and the follow-up test is named');

# --- host tests -------------------------------------------------------------

sub find_exe {
	my ($name, @extra) = @_;
	my @dirs = split /:/, ($ENV{'PATH'} || '');
	push @dirs, @extra;
	for my $dir (@dirs) {
		next unless length $dir;
		return "$dir/$name" if -x "$dir/$name";
	}
	return '';
}

my $cargo = $ENV{'CARGO'} || find_exe('cargo', "$ENV{'HOME'}/.cargo/bin");

SKIP: {
	skip 'no cargo toolchain on this machine', 4 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$root/kernel/Cargo.toml' -p j-input -p j-compositor 2>&1`;
	is($? >> 8, 0, 'host tests pass for j-input and j-compositor') or diag($out);
	like($out, qr/port::tests::adds_windows_focuses_stacks_and_lays_out_the_coordinator_bar \.\.\. ok/, 'the compositor port model test ran');
	like($out, qr/port::tests::page_windows_actions_and_occlusion \.\.\. ok/, 'the page-window port model test ran');
	like($out, qr/usb_hid::tests::keyboard_report_decodes_modifiers_presses_and_releases \.\.\. ok/, 'the USB HID keyboard decoder test ran');
}

done_testing();
