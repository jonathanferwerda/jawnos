# tests-for: kernel/crates/j-acpi/src/hardware.rs kernel/crates/j-acpi/src/lib.rs kernel/crates/j-gpu/Cargo.toml kernel/crates/j-gpu/src/lib.rs kernel/crates/j-power/Cargo.toml kernel/crates/j-power/src/lib.rs kernel/crates/j-core/Cargo.toml kernel/crates/j-core/src/selftest.rs kernel/Cargo.lock docs/j-kernel.md
# covers:    Slice 8 real-hardware bring-up groundwork (job 00001131): the
#            j-acpi FADT/PM-timer/PM1 power-event model, the j-gpu Intel
#            GPU/KMS bring-up model (Skylake HD 530 box, Alder Lake Iris Xe
#            laptop), the j-power lid/suspend/resume state machine with
#            rollback, the QEMU J: selftest hw_bringup boot, and the
#            bring-up runbook in docs/j-kernel.md Slice 8.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/j_kernel.pl";

# --- static contract ---------------------------------------------------------

my $hardware = read_file("$root/kernel/crates/j-acpi/src/hardware.rs");
like($hardware, qr/pub const PM_TIMER_HZ: u64 = 3_579_545;/, 'the PM timer is 3.579545 MHz');
like($hardware, qr/pub fn parse_fadt\(/, 'the FADT parser exists');
like($hardware, qr/pub fn pm_ticks_to_us\(/, 'PM timer ticks convert to microseconds');
like($hardware, qr/pub fn pm_ticks_to_ms\(/, 'and milliseconds');
like($hardware, qr/pub struct PmTimer \{/, 'the 24-bit PM timer delta tracker exists');
like($hardware, qr/pub const PM1_PWRBTN_STS: u16 = 0x0100;/, 'the power button PM1 status bit is modelled');
like($hardware, qr/pub const PM1_SLPBTN_STS: u16 = 0x0200;/, 'the sleep button bit');
like($hardware, qr/pub const PM1_WAK_STS: u16 = 0x8000;/, 'the wake status bit');
like($hardware, qr/pub enum PowerEvent \{/, 'power events decode from PM1 status and the lid');
like($hardware, qr/pub fn decode_pm1_status\(/, 'decode_pm1_status decodes a PM1 status value');
like($hardware, qr/pub fn lid_event\(/, 'lid_event maps the lid switch edge');
like($hardware, qr/pub enum SleepState \{/, 'sleep states are named');
like($hardware, qr/pub fn sleep_control\(/, 'sleep_control encodes the S3 PM1 control value');
like($hardware, qr/UnsupportedSleep/, 'and refuses S4/S5 as suspend targets');
like($hardware, qr/PM1_SLP_EN/, 'with the SLP_EN bit');
my $acpi_lib = read_file("$root/kernel/crates/j-acpi/src/lib.rs");
like($acpi_lib, qr/^pub mod hardware;$/m, 'j-acpi exports the hardware model');

my $gpu = read_file("$root/kernel/crates/j-gpu/src/lib.rs");
like($gpu, qr/^#!\[cfg_attr\(not\(test\), no_std\)\]$/m, 'j-gpu is no_std outside tests');
like($gpu, qr/pub const INTEL_VENDOR: u16 = 0x8086;/, 'Intel is the vendor');
like($gpu, qr/pub const SKYLAKE_HD530: u16 = 0x1912;/, 'the box GPU (i5-6500T HD 530) is classified');
like($gpu, qr/pub const ALDERLAKE_IRIS_XE: u16 = 0x46A6;/, 'the laptop GPU (i5-1235U Iris Xe) is classified');
like($gpu, qr/pub fn classify\(/, 'classify rejects non-Intel/non-display devices');
like($gpu, qr/pub fn probe\(/, 'probe validates the MMIO and aperture windows');
like($gpu, qr/pub fn pick_mode\(/, 'pick_mode chooses a supported preferred mode');
like($gpu, qr/pub struct Kms \{/, 'the KMS state exists');
like($gpu, qr/pub fn set_mode\(/, 'set_mode commits a mode and framebuffer');
like($gpu, qr/pub fn page_flip\(/, 'page_flip moves the framebuffer');
like($gpu, qr/pub fn set_cursor\(/, 'set_cursor places the cursor inside the mode');
like($gpu, qr/pub enum GpuError \{/, 'a bounded GpuError covers the refusals');
like($gpu, qr/struct GpuInfo|pub struct GpuInfo/, 'the probe reports GpuInfo');

my $power = read_file("$root/kernel/crates/j-power/src/lib.rs");
like($power, qr/^#!\[cfg_attr\(not\(test\), no_std\)\]$/m, 'j-power is no_std outside tests');
like($power, qr/pub enum PowerState \{/, 'the power states are named');
like($power, qr/pub enum PowerEvent \{/, 'the power events are named');
like($power, qr/pub struct PowerManager \{/, 'the power manager exists');
like($power, qr/pub fn handle\(/, 'handle advances the state machine');
like($power, qr/pub fn counters\(/, 'and reports suspend/resume/failure counters');
like($power, qr/pub fn lid_event\(/, 'lid_event mirrors the lid edge');
like($power, qr/SuspendFailed/, 'a failed suspend is an event');
like($power, qr/WakeFailed/, 'and rolls back through WakeFailed');
like($power, qr/PowerError::BadTransition/, 'invalid transitions are refused');

my $core_manifest = read_file("$root/kernel/crates/j-core/Cargo.toml");
like($core_manifest, qr/^j-acpi = \{ path = "\.\.\/j-acpi" \}$/m, 'j-core depends on j-acpi');
like($core_manifest, qr/^j-gpu = \{ path = "\.\.\/j-gpu" \}$/m, 'j-core depends on j-gpu');
like($core_manifest, qr/^j-power = \{ path = "\.\.\/j-power" \}$/m, 'j-core depends on j-power');
my $selftest = read_file("$root/kernel/crates/j-core/src/selftest.rs");
like($selftest, qr/report\.record\("hw_bringup", test_hw_bringup\(\)\)/, 'the hw_bringup selftest is wired into run_all');
like($selftest, qr/fn test_hw_bringup\(/, 'the hw_bringup selftest exists');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/^### Slice 8 — Real-hardware bring-up: box first, then laptop$/m, 'docs/j-kernel.md has the Slice 8 section');
like($doc, qr/i5-6500T, Skylake HD 530/, 'the runbook names the box (i5-6500T, Skylake HD 530)');
like($doc, qr/i5-1235U, Iris Xe/, 'and the laptop (i5-1235U, Iris Xe)');
like($doc, qr/Linux dual-boot rollback/, 'with the Linux dual-boot rollback');
like($doc, qr/idle CPU\/PSS/, 'and the measured daily-driver acceptance criteria');
like($doc, qr/kernel\/crates\/j-gpu/, 'naming the new crates');
like($doc, qr/kernel\/crates\/j-power/, 'including j-power');
like($doc, qr/J: selftest hw_bringup ok/, 'and the QEMU selftest marker');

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
my $rustc = $ENV{'RUSTC'} || find_exe('rustc', "$ENV{'HOME'}/.cargo/bin");
my $qemu = $ENV{'QEMU'} || find_exe('qemu-system-x86_64', '/usr/bin');
my $have_target = 0;
if (length $rustc) {
	my $sysroot = `'$rustc' --print sysroot 2>/dev/null`;
	$sysroot =~ s/\s+\z//;
	$have_target = 1 if length $sysroot && -d "$sysroot/lib/rustlib/x86_64-unknown-uefi";
}
my $ovmf = $ENV{'OVMF'} || '';
if (!length $ovmf) {
	for my $path ('/usr/share/ovmf/OVMF.fd', '/usr/share/OVMF/OVMF.fd', '/usr/share/qemu/OVMF.fd') {
		if (-f $path) { $ovmf = $path; last; }
	}
}

SKIP: {
	skip 'no cargo toolchain on this machine', 4 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$root/kernel/Cargo.toml' -p j-acpi -p j-gpu -p j-power 2>&1`;
	is($? >> 8, 0, 'host tests pass for j-acpi, j-gpu and j-power') or diag($out);
	like($out, qr/hardware::tests::pm_timer_converts_ticks_and_tracks_the_24bit_wrap \.\.\. ok/, 'the PM timer wrap test ran');
	like($out, qr/tests::pick_mode_prefers_the_preferred_supported_mode \.\.\. ok/, 'the GPU mode pick test ran');
	like($out, qr/tests::a_failed_suspend_rolls_back_to_running_with_an_error \.\.\. ok/, 'the power rollback test ran');
}

SKIP: {
	my $why = '';
	$why ||= 'no cargo toolchain on this machine' unless length $cargo;
	$why ||= 'the x86_64-unknown-uefi target is not installed' unless $have_target;
	$why ||= 'qemu-system-x86_64 is not available' unless length $qemu;
	$why ||= 'no OVMF firmware found' unless length $ovmf;
	skip $why, 3 if length $why;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$^X' '$script' --selftest --timeout 45 2>&1`;
	is($? >> 8, 0, 'the QEMU selftest boot passes') or diag($out);
	like($out, qr/^J: selftest hw_bringup ok$/m, 'the hardware bring-up groundwork selftest passes');
	unlike($out, qr/^J: selftest \S+ FAIL/m, 'no selftest failed');
}

done_testing();
