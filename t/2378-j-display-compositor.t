# tests-for: kernel/Cargo.lock kernel/crates/j-display/Cargo.toml kernel/crates/j-display/src/lib.rs kernel/crates/j-input/Cargo.toml kernel/crates/j-input/src/lib.rs kernel/crates/j-compositor/Cargo.toml kernel/crates/j-compositor/src/lib.rs kernel/crates/j-core/Cargo.toml kernel/crates/j-core/src/display.rs kernel/crates/j-core/src/ring3.rs kernel/crates/j-core/src/paging.rs kernel/crates/j-core/src/lib.rs kernel/crates/j-core/src/arch.rs kernel/crates/j-boot/src/main.rs scripts/j_kernel.pl docs/j-kernel.md
# covers:    J slice 5: the display/input mechanisms and the user-space
#            compositor port. Host tests: j-display surface/mode/flip/cursor,
#            j-input virtio-input decode, j-compositor window/focus/damage
#            model. Static pins for the kernel mechanism (syscalls 14/15/16,
#            CAP_DISPLAY/CAP_INPUT, modern virtio-input driver, ring-3
#            compositor service, GOP framebuffer handover, MMIO remap) and the
#            QEMU display proof (screendumps plus an injected key checked by
#            scripts/j_kernel.pl --display).

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/kernel/Cargo.toml";
like(read_file($manifest), qr/"crates\/(?:j-compositor|\*)"/, 'j-compositor is covered by the kernel workspace members');
my $lock = read_file("$root/kernel/Cargo.lock");
like($lock, qr/name = "j-compositor"\nversion = "0\.1\.0"/, 'the kernel lock records j-compositor');

my $display = read_file("$root/kernel/crates/j-display/src/lib.rs");
like($display, qr/pub struct Surface \{/, 'j-display exports the scanout surface');
like($display, qr/pub enum PixelFormat \{/, 'pixel formats exist');
like($display, qr/pub fn flip\(/, 'the damage-only page flip is exported');
like($display, qr/pub struct Cursor \{/, 'the software cursor is exported');
like($display, qr/pub fn present\(/, 'present restores, flips and composites');
like($display, qr/pub fn choose_mode\(/, 'mode selection over the EDID mode list is exported');
like($display, qr/pub fn mode_fits\(/, 'mode/surface fit validation is exported');
like($display, qr/fn page_flip_copies_only_the_clipped_damage/, 'the page-flip damage test is present');
like($display, qr/fn cursor_composes_restores_moves_and_clamps/, 'the cursor compose/restore test is present');
like($display, qr/fn present_flips_damage_then_composites_the_cursor/, 'the present order test is present');

my $input = read_file("$root/kernel/crates/j-input/src/lib.rs");
like($input, qr/pub struct VirtioInputEvent \{/, 'the virtio-input record is exported');
like($input, qr/pub fn evdev_to_scancode\(/, 'evdev keycodes map to PC set-1 scancodes');
like($input, qr/pub fn decode_virtio_event\(/, 'virtio-input events decode to J input events');
like($input, qr/fn virtio_events_decode_to_input_events/, 'the virtio decode test is present');
like($input, qr/fn decoded_keyboard_events_translate_through_the_keymap/, 'the decoded keymap translation test is present');

my $comp = read_file("$root/kernel/crates/j-compositor/src/lib.rs");
like($comp, qr/pub struct Window \{/, 'j-compositor models windows');
like($comp, qr/pub struct Compositor \{/, 'the compositor core exists');
like($comp, qr/pub fn add_window\(/, 'window creation is exported');
like($comp, qr/pub fn handle_event\(/, 'input handling is exported');
like($comp, qr/pub fn render\(/, 'damage-only rendering is exported');
like($comp, qr/fn draws_desktop_cursor_and_two_windows/, 'the presentation test is present');
like($comp, qr/fn key_press_damages_only_the_focused_window/, 'the damage-only key redraw test is present');
like($comp, qr/fn tab_cycles_focus_and_damages_both_windows/, 'the focus cycle test is present');
like($comp, qr/fn pointer_moves_cursor_clamped_and_damages_old_and_new/, 'the pointer cursor damage test is present');
like($comp, qr/fn damage_overflow_falls_back_to_a_full_redraw/, 'the damage overflow full-redraw test is present');

my $cd = read_file("$root/kernel/crates/j-core/src/display.rs");
like($cd, qr/pub const CAP_DISPLAY: u32 = 0x0004_0000;/, 'CAP_DISPLAY gates the display syscalls');
like($cd, qr/pub const CAP_INPUT: u32 = 0x0008_0000;/, 'CAP_INPUT gates the input syscall');
like($cd, qr/pub const SYS_DISPLAY_INFO: u64 = 14;/, 'display info is syscall 14');
like($cd, qr/pub const SYS_DISPLAY_FLIP: u64 = 15;/, 'page flip is syscall 15');
like($cd, qr/pub const SYS_INPUT_READ: u64 = 16;/, 'input read is syscall 16');
like($cd, qr/pub fn sys_display_info\(/, 'the display info handler exists');
like($cd, qr/pub fn sys_display_flip\(/, 'the flip handler exists');
like($cd, qr/pub fn sys_input_read\(/, 'the input read handler exists');
like($cd, qr/pub struct BootFramebuffer \{/, 'the GOP framebuffer handover is carried by the kernel');
like($cd, qr/fn init_virtio_input\(/, 'the modern virtio-input driver exists');
like($cd, qr/VIRTIO_INPUT_MODERN_DEVICE: u16 = 0x1040 \+ 18;/, 'the modern virtio-input device id is pinned');
like($cd, qr/FEATURE_HIGH_VERSION_1/, 'VIRTIO_F_VERSION_1 is negotiated');
like($cd, qr/\.attenuate\(owner, 0x4A5E, j_input::OP_READ\)/, 'the compositor gets an attenuated read-only input token');
like($cd, qr/global_asm!/, 'the ring-3 compositor service is embedded');
like($cd, qr/Lj_comp_window:/, 'the compositor draws windows');
like($cd, qr/Lj_comp_rect:/, 'the compositor reports damage rectangles');
like($cd, qr/J: display ready flips=/, 'the ready marker is printed');
like($cd, qr/J: display done ok/, 'the done marker is printed');
like($cd, qr/J: display FAIL/, 'and a bounded failure marker');
like($cd, qr/poll_input\(\)/, 'the boot proof polls the real input device');

my $ring3 = read_file("$root/kernel/crates/j-core/src/ring3.rs");
like($ring3, qr/pub const SYS_DISPLAY_INFO: u64 = 14;/, 'ring3 dispatches syscall 14');
like($ring3, qr/pub const SYS_DISPLAY_FLIP: u64 = 15;/, 'ring3 dispatches syscall 15');
like($ring3, qr/pub const SYS_INPUT_READ: u64 = 16;/, 'ring3 dispatches syscall 16');
like($ring3, qr/pub fn map_user_pages\(/, 'ring3 maps the back buffer into the compositor');
my $paging = read_file("$root/kernel/crates/j-core/src/paging.rs");
like($paging, qr/pub fn map_kernel_mmio\(/, 'high PCI BARs are remapped into the shared slot-0 MMIO window');
my $lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($lib, qr/^pub mod display;$/m, 'j-core exports the display module');
like($lib, qr/pub fn boot_with_framebuffer\(/, 'the boot entry takes the firmware framebuffer');
like($lib, qr/display::boot_if_present\(\);/, 'the boot path runs the display mechanism');
my $boot = read_file("$root/kernel/crates/j-boot/src/main.rs");
like($boot, qr/BOOT_SERVICES_LOCATE_PROTOCOL: usize = 0x140;/, 'j-boot locates the GOP protocol');
like($boot, qr/GOP_GUID: \[u8; 16\]/, 'via the graphics output protocol GUID');
like($boot, qr/fn gop_framebuffer\(/, 'the GOP mode is read before ExitBootServices');
like($boot, qr/boot_with_framebuffer\(region, framebuffer\)/, 'and handed to the kernel');

my $runner = read_file("$root/scripts/j_kernel.pl");
like($runner, qr/'--display'/, 'the runner has a --display mode');
like($runner, qr/virtio-keyboard-pci,id=jkey/, 'attaching a modern virtio keyboard');
like($runner, qr/"execute":"screendump"/, 'taking a screendump through QMP');
like($runner, qr/"execute":"input-send-event"/, 'injecting a key through QMP');
like($runner, qr/sub verify_display_frames \{/, 'and checking both frames');
like($runner, qr/changed outside the focused window's damage/, 'that the redraw stayed inside the damage');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/### Slice 5 — Display, input and the compositor port.*kernel\/crates\/j-compositor.*\*\*Status:\*\* built/s, 'the roadmap records slice 5 built');

sub find_tool {
	my ($name, @extra) = @_;
	my @dirs = split /:/, ($ENV{'PATH'} || '');
	push @dirs, @extra;
	for my $dir (@dirs) {
		next unless length $dir;
		return "$dir/$name" if -x "$dir/$name";
	}
	return '';
}
my $cargo = $ENV{'CARGO'} || find_tool('cargo', "$ENV{'HOME'}/.cargo/bin");

SKIP: {
	skip 'no cargo toolchain on this machine', 6 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-compositor 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-compositor passes') or diag($out);
	like($out, qr/test result: ok\. 12 passed; 0 failed/, 'the j-compositor tests ran');
	like($out, qr/draws_desktop_cursor_and_two_windows/, 'two windows and the desktop are drawn');
	like($out, qr/key_press_damages_only_the_focused_window/, 'a key redraws only the focused window damage');
	like($out, qr/damage_overflow_falls_back_to_a_full_redraw/, 'damage overflow falls back to a full redraw');
	like($out, qr/pointer_moves_cursor_clamped_and_damages_old_and_new/, 'pointer motion damages old and new cursor rects');
}

my $rustc = $ENV{'RUSTC'} || find_tool('rustc', "$ENV{'HOME'}/.cargo/bin");
my $qemu = $ENV{'QEMU'} || find_tool('qemu-system-x86_64', '/usr/bin');
my $ovmf = $ENV{'OVMF'} || '';
if (!length $ovmf) {
	for my $path ('/usr/share/ovmf/OVMF.fd', '/usr/share/OVMF/OVMF.fd', '/usr/share/qemu/OVMF.fd') {
		if (-f $path) { $ovmf = $path; last; }
	}
}
my $have_target = 0;
if (length $rustc) {
	my $sysroot = `'$rustc' --print sysroot 2>/dev/null`;
	$sysroot =~ s/\s+\z//;
	$have_target = 1 if length $sysroot && -d "$sysroot/lib/rustlib/x86_64-unknown-uefi";
}
my $why = '';
$why ||= 'no cargo toolchain on this machine' unless length $cargo;
$why ||= 'the x86_64-unknown-uefi target is not installed' unless $have_target;
$why ||= 'qemu-system-x86_64 is not available' unless length $qemu;
$why ||= 'no OVMF firmware found' unless length $ovmf;

SKIP: {
	skip $why, 10 if length $why;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	# One retry absorbs a heavily loaded box where a QEMU boot can be
	# starved past the runner limit; the proof itself is deterministic.
	my $out = '';
	my $code = 1;
	for my $attempt (1, 2) {
		$out = `'$^X' '$root/scripts/j_kernel.pl' --display --timeout 120 2>&1`;
		$code = $? >> 8;
		last if $code == 0 && $out =~ /^J: display done ok$/m;
		diag("display QEMU attempt $attempt failed (exit $code): $out") if $attempt == 1;
	}
	is($code, 0, 'the display/input/compositor QEMU proof passes') or diag($out);
	like($out, qr/^J: display framebuffer base=0x[0-9a-f]+ width=\d+ height=\d+ stride=\d+ format=bgrx8888$/m, 'the firmware framebuffer was handed over');
	like($out, qr/^J: display input virtio-input device=0x1052 queue=8$/m, 'the modern virtio-input device is up');
	like($out, qr/^J: display ready flips=1$/m, 'the compositor presented its first frame');
	like($out, qr/^J: display key scancode=0x1e char=a$/m, 'the injected key was decoded through the keymap');
	like($out, qr/^J: display redraw flips=2 redraws=1$/m, 'the compositor redrew the damaged window and flipped again');
	like($out, qr/^J: display done ok$/m, 'the display proof finished ok');
	unlike($out, qr/^J: display FAIL/m, 'no display proof step failed');
	like($out, qr/^j_kernel: display\/input\/compositor proof ok/m, 'the runner reports the frame checks passed');
	like($out, qr/redrew inside the focused window damage/, 'and that only the focused window damage redrew');
}

done_testing();
