# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-core/Cargo.toml kernel/crates/j-core/src/handoff_boot.rs kernel/crates/j-core/src/lib.rs kernel/crates/j-core/src/selftest.rs kernel/crates/j-core/src/smp.rs kernel/crates/j-core/src/arch.rs kernel/crates/j-core/src/frame.rs scripts/j_kernel.pl docs/j-kernel.md
# covers:    J kernel hot reload H2: the warm handoff (kexec-lite) - A reads a
#            staged slot image from fw_cfg, validates it with j-reload, builds
#            the j-handoff block, copies the image to reserved frames and jumps
#            the AP to the embedded warm entry while the BSP watches for the
#            ready stamp; kernel B reattaches COM1, validates the block, prints
#            "J: warm boot build <id>" and "J: warm ready"; corrupt images,
#            images without a warm record and a stalled entry are refused or
#            aborted with kernel A continuing.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/kernel/Cargo.toml";
my $script = "$root/scripts/j_kernel.pl";
my $stager = "$root/scripts/j_kernel_reload.pl";

sub slurp_raw {
	my ($path) = @_;
	open my $fh, '<:raw', $path or die "cannot read $path: $!\n";
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return defined $bytes ? $bytes : '';
}

sub spew_raw {
	my ($path, $bytes) = @_;
	open my $fh, '>:raw', $path or die "cannot write $path: $!\n";
	print {$fh} $bytes;
	close $fh;
}

# --- static contract -------------------------------------------------------
my $crate_manifest = read_file("$root/kernel/crates/j-core/Cargo.toml");
like($crate_manifest, qr/^j-handoff = \{ path = "\.\.\/j-handoff" \}$/m, 'j-core depends on j-handoff');
like($crate_manifest, qr/^j-reload = \{ path = "\.\.\/j-reload" \}$/m, 'j-core depends on j-reload');

my $handoff = read_file("$root/kernel/crates/j-core/src/handoff_boot.rs");
like($handoff, qr/WARM_MAGIC: \[u8; 8\] = \*b"JWARM01\\0"/, 'the warm record magic is JWARM01');
like($handoff, qr/pub const WARM_HEADER_SIZE: usize = 32;/, 'the warm record header is 32 bytes');
like($handoff, qr/pub const WARM_VERSION: u32 = 1;/, 'the warm record version is 1');
like($handoff, qr/pub const WARM_ABI: u32 = 1;/, 'the warm ABI version is 1');
like($handoff, qr/pub const WARM_FLAG_STALL: u32 = 1;/, 'the diagnostic stall flag exists');
like($handoff, qr/UPDATE_FW_NAME: &str = "opt\/j\/update"/, 'the staged slot arrives on fw_cfg opt/j/update');
like($handoff, qr/STATE_FW_NAME: &str = "opt\/j\/state"/, 'the state-partition image is read for its size');
like($handoff, qr/pub const READY_MAGIC: u64 = 0x2159_4441_4552_574A;/, 'the ready cell magic is pinned');
like($handoff, qr/pub const WARM_SLOT_MAX: usize = 8 \* 1024 \* 1024;/, 'the slot image is bounded at 8 MiB');
like($handoff, qr/option_env!\("J_BUILD_TAG"\)/, 'the build tag env differentiates kernel builds');
like($handoff, qr/#\[repr\(C\)\]/, 'the warm params are a C-layout struct');
like($handoff, qr/pub struct WarmParams/, 'the warm params struct is exported');
like($handoff, qr/\.global j_warm_record_start/, 'the embedded warm record exists');
like($handoff, qr/\.asciz "J: warm boot build "/, 'the warm entry prints its banner');
like($handoff, qr/\.asciz "J: warm ready\\n"/, 'and its ready marker');
like($handoff, qr/\.asciz "J: warm stalled\\n"/, 'and the stalled diagnostic');
like($handoff, qr/\.asciz "J: warm refused\\n"/, 'and the refusal line');
like($handoff, qr/out dx, al/, 'the warm entry reattaches COM1 directly');
like($handoff, qr/0x31464F444E41484A/, 'the warm entry checks the JHANDOF1 handoff magic');
like($handoff, qr/0x811C9DC5/, 'the warm entry recomputes the FNV-1a handoff checksum');
like($handoff, qr/pub fn warm_record_fixture\(/, 'the embedded record fixture is exported');
like($handoff, qr/pub fn find_warm_record\(/, 'the warm record scanner is exported');
like($handoff, qr/pub fn entry_address\(/, 'the entry address helper is exported');
like($handoff, qr/pub fn boot_if_present\(/, 'the warm boot entry point is exported');
like($handoff, qr/pub fn selftest\(/, 'the pure handoff selftest is exported');
like($handoff, qr/j_reload::verify_slot_image\(/, 'the staged slot is verified with j-reload');
like($handoff, qr/j_reload::pack_slot_image\(/, 'and the selftest packs a slot with j-reload');
like($handoff, qr/j_handoff::check_compatibility\(/, 'the handoff block compatibility is checked with j-handoff');
like($handoff, qr/j_handoff::encode\(/, 'and the handoff block is encoded with j-handoff');
like($handoff, qr/"J: handoff slot ok build \{\}"/, 'A reports the staged build id');
like($handoff, qr/"J: handoff go"/, 'A reports the jump');
like($handoff, qr/"J: handoff ok"/, 'A reports handed-off success');
like($handoff, qr/"J: handoff aborted no ready marker"/, 'A reports the watchdog abort');
like($handoff, qr/"J: handoff refused \{\}"/, 'A reports refusals with a code');

my $arch = read_file("$root/kernel/crates/j-core/src/arch.rs");
like($arch, qr/pub fn prepare_idt\(/, 'arch prepares the IDT before the handoff');
like($arch, qr/\.global j_ap_jump/, 'the AP jump stub exists');
like($arch, qr/crate::smp::take_ap_jump\(\)/, 'the AP timer ISR takes an armed handoff jump');
my $smp = read_file("$root/kernel/crates/j-core/src/smp.rs");
like($smp, qr/pub fn arm_ap_jump\(/, 'smp arms the AP handoff jump');
like($smp, qr/pub fn take_ap_jump\(/, 'and takes it once');
like($smp, qr/pub fn silence_ap_interrupts\(/, 'and masks the AP timer before the jump');
my $frame = read_file("$root/kernel/crates/j-core/src/frame.rs");
like($frame, qr/pub fn region\(&self\) -> \(u64, u64\)/, 'the frame allocator exposes its region for the memory map');
my $lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($lib, qr/^pub mod handoff_boot;$/m, 'j-core exports the handoff boot module');
like($lib, qr/if handoff_boot::boot_if_present\(\)/, 'the boot path tries the warm handoff first');
like($lib, qr/"J: build \{\}"/, 'the cold boot prints its build tag');
like($lib, qr/"J: ready"/, 'the kernel prints a ready marker');
my $selftest = read_file("$root/kernel/crates/j-core/src/selftest.rs");
like($selftest, qr/report\.record\("handoff", crate::handoff_boot::selftest\(\)\)/, 'the handoff selftest record is wired into run_all');

my $runner = read_file($script);
like($runner, qr/'--handoff'/, 'the runner exposes --handoff');
like($runner, qr/'--expect'/, 'the runner exposes --expect');
like($runner, qr/sub handoff_path/, 'the handoff path is validated');
like($runner, qr/name=opt\/j\/update,file=/, 'the staged slot is passed on fw_cfg');
like($runner, qr/J: warm ready/, 'the runner checks the warm ready marker');
like($runner, qr/J: handoff aborted/, 'and the watchdog abort');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/H2 Warm handoff to the new kernel.*built/s, 'the H2 slice is recorded built');
like($doc, qr/Hot reload H2 — Warm handoff to the new kernel \(kexec-lite\)/, 'the H2 section heading is present');
like($doc, qr/Hot reload H2 — Warm handoff.*\*\*Status:\*\* built/s, 'the H2 section records built status');
like($doc, qr/J: warm boot build/, 'the docs name the warm boot banner');
like($doc, qr/WARM_FLAG_STALL/, 'the docs name the stall flag');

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
my $why = '';
$why ||= 'no cargo toolchain on this machine' unless length $cargo;
$why ||= 'the x86_64-unknown-uefi target is not installed' unless $have_target;
$why ||= 'qemu-system-x86_64 is not available' unless length $qemu;
$why ||= 'no OVMF firmware found' unless length $ovmf;

SKIP: {
	skip $why, 23 if length $why;
	my $tmp = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	# Build the staged kernel B with its own build tag so its build id differs.
	local $ENV{'CARGO_TARGET_DIR'} = "$tmp/target-b";
	local $ENV{'J_BUILD_TAG'} = 'warm-b';
	my $build_b = `'$cargo' build --offline --manifest-path '$manifest' -p j-boot --target x86_64-unknown-uefi --release 2>&1`;
	is($? >> 8, 0, 'kernel B builds with the warm-b build tag') or diag($build_b);
	my $b_efi = "$tmp/target-b/x86_64-unknown-uefi/release/j-boot.efi";
	like(-f $b_efi ? 'yes' : 'no', qr/^yes$/, 'the kernel B image exists');
	my $valid_slot = "$tmp/valid.slot";
	my $stage_out = `'$^X' '$stager' --stage --image '$b_efi' --version warm-b --slot b --out '$valid_slot' --json 2>&1`;
	my $stage_ok = $? >> 8;
	is($stage_ok, 0, 'kernel B stages into slot B with j-reload') or diag($stage_out);
	my $desc = eval { JSON::PP->new->decode($stage_out) } || {};
	my $build_id = $desc->{'build_id'} || '';
	like($build_id, qr/^[0-9a-f]{16}$/, 'the staged slot descriptor carries the build id');

	# Kernel A's build target is shared by the four QEMU runs below.
	local $ENV{'CARGO_TARGET_DIR'} = "$tmp/target-a";
	delete $ENV{'J_BUILD_TAG'};
	my $prebuild = `'$^X' '$script' --build 2>&1`;
	is($? >> 8, 0, 'kernel A builds') or diag($prebuild);

	# 1. Valid staged slot: A hands off to B; B prints its build id and ready.
	my $valid = `'$^X' '$script' --handoff '$valid_slot' --expect ready --timeout 25 2>&1`;
	my $code = $? >> 8;
	is($code, 0, 'the valid handoff run exits 0') or diag($valid);
	like($valid, qr/^J: build dev$/m, 'kernel A boots with its own build tag');
	like($valid, qr/^J: handoff slot ok build \Q$build_id\E$/m, 'A validates the staged slot and reports B build id');
	like($valid, qr/^J: warm boot build \Q$build_id\E$/m, 'kernel B prints its build id on COM1');
	like($valid, qr/^J: warm ready$/m, 'kernel B reaches its ready marker');
	like($valid, qr/^J: handoff ok$/m, 'A confirms the handoff');
	like($valid, qr/^J: ready$/m, 'A is still running after the handoff');

	# 2. Corrupt slot: j-reload refuses it and A keeps running.
	my $slot_bytes = slurp_raw($valid_slot);
	my $corrupt = $slot_bytes;
	substr($corrupt, -1, 1, chr(ord(substr($corrupt, -1, 1)) ^ 0xFF));
	my $corrupt_slot = "$tmp/corrupt.slot";
	spew_raw($corrupt_slot, $corrupt);
	my $refused = `'$^X' '$script' --handoff '$corrupt_slot' --expect refused --timeout 25 2>&1`;
	is($? >> 8, 0, 'the corrupt slot is refused and A keeps running') or diag($refused);
	like($refused, qr/^J: handoff refused JRELOAD_BAD_CHECKSUM$/m, 'the refusal names the checksum code');
	unlike($refused, qr/^J: warm (?:boot|ready)/m, 'kernel B never runs from a corrupt image');
	like($refused, qr/^J: ready$/m, 'kernel A continues after the refusal');

	# 3. A staged image without a warm record: refused, A continues.
	my $nowarm_img = 'MZ';
	for my $i (0..599) { $nowarm_img .= chr((($i * 7 + 3) & 0xFF)); }
	my $nowarm_efi = "$tmp/nowarm.efi";
	spew_raw($nowarm_efi, $nowarm_img);
	my $nowarm_slot = "$tmp/nowarm.slot";
	my $nowarm_stage = `'$^X' '$stager' --stage --image '$nowarm_efi' --version no-warm --slot a --out '$nowarm_slot' --json 2>&1`;
	is($? >> 8, 0, 'the warm-less MZ image stages cleanly') or diag($nowarm_stage);
	my $nowarm = `'$^X' '$script' --handoff '$nowarm_slot' --expect refused --timeout 25 2>&1`;
	is($? >> 8, 0, 'an image without a warm record is refused and A keeps running') or diag($nowarm);
	like($nowarm, qr/^J: handoff refused JWARM_MISSING$/m, 'the refusal names the missing warm record');
	unlike($nowarm, qr/^J: warm (?:boot|ready)/m, 'kernel B never runs without a warm record');
	like($nowarm, qr/^J: ready$/m, 'kernel A continues after the missing-record refusal');

	# 4. A staged warm entry that stalls: the watchdog aborts and A continues.
	my $b_bytes = slurp_raw($b_efi);
	my $at = index($b_bytes, "JWARM01\0");
	ok($at >= 0, 'kernel B carries the warm record');
	my $stalled = $b_bytes;
	substr($stalled, $at + 16, 4, pack('V', 1));
	my $stalled_efi = "$tmp/stalled.efi";
	spew_raw($stalled_efi, $stalled);
	my $stalled_slot = "$tmp/stalled.slot";
	my $stall_stage = `'$^X' '$stager' --stage --image '$stalled_efi' --version warm-stall --slot b --out '$stalled_slot' --json 2>&1`;
	is($? >> 8, 0, 'the stalled image re-stages with the stall flag') or diag($stall_stage);
	my $stall = `'$^X' '$script' --handoff '$stalled_slot' --expect aborted --timeout 25 2>&1`;
	is($? >> 8, 0, 'the stalled handoff is aborted by the watchdog and A keeps running') or diag($stall);
	like($stall, qr/^J: warm stalled$/m, 'the stalled entry prints its diagnostic');
	like($stall, qr/^J: handoff aborted no ready marker$/m, 'A reports the watchdog abort');
	unlike($stall, qr/^J: warm ready$/m, 'the stalled entry never stamps ready');
	like($stall, qr/^J: ready$/m, 'kernel A continues after the abort');
}

done_testing();
