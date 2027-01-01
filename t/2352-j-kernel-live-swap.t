# tests-for: kernel/crates/j-core/src/live_swap.rs kernel/crates/j-core/src/handoff_boot.rs kernel/crates/j-core/src/smp.rs kernel/crates/j-core/src/ring3.rs kernel/crates/j-core/src/lib.rs scripts/j_kernel.pl docs/j-kernel.md
# covers:    J kernel hot reload H3: the live core swap - A snapshots its live
#            state into a bounded SwapState block (magic, version, state-layout
#            ABI, build id, handoff pointer, state-partition descriptor,
#            capability and scheduler totals, checksum) and checks the staged
#            core's declared state-layout ABI before switching; the warm entry
#            validates and prints the transferred state; a stalled new core is
#            aborted by the watchdog, the AP restarts into the old core and the
#            swap rolls back with the old core still serving.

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
my $swap = read_file("$root/kernel/crates/j-core/src/live_swap.rs");
like($swap, qr/SWAP_MAGIC: \[u8; 8\] = \*b"JSWAP1\\0\\0"/, 'the swap state magic is JSWAP1');
like($swap, qr/SWAP_MAGIC_U64: u64 = 0x0000_3150_4157_534A;/, 'the swap magic u64 is pinned');
like($swap, qr/pub const SWAP_VERSION: u64 = 1;/, 'the swap state version is 1');
like($swap, qr/pub const SWAP_WORDS: usize = 14;/, 'the swap state is 14 words');
like($swap, qr/pub const SWAP_CHECKSUM_OFFSET: usize = SWAP_CHECKSUM_LEN;/, 'the checksum covers the first 104 bytes');
like($swap, qr/pub fn fnv1a32\(/, 'the FNV-1a 32 checksum helper exists');
like($swap, qr/pub struct SwapState \{/, 'the swap state block is exported');
for my $field (qw(magic version state_layout_abi build_id handoff_ptr handoff_len state_slot state_block_count state_journal_id caps_total threads_total threads_ready scheduler_ready checksum)) {
	like($swap, qr/pub ${field}: u64,/, "SwapState carries $field");
}
like($swap, qr/pub fn build\(/, 'the swap state snapshot builder is exported');
like($swap, qr/pub unsafe fn write_to\(/, 'writing the state block to reserved memory is exported');
like($swap, qr/pub fn read_from\(/, 'validating a state block from memory is exported');
like($swap, qr/pub fn verify_bytes\(/, 'and the buffer validation helper');
like($swap, qr/crate::ring3::ipc\(\)/, 'the snapshot reads the live capability table');
like($swap, qr/crate::sched::sched\(\)/, 'and the live scheduler threads');
unlike($swap, qr/\b(?:Vec|Box|String|alloc::)/, 'the swap module never allocates');

my $handoff = read_file("$root/kernel/crates/j-core/src/handoff_boot.rs");
like($handoff, qr/pub struct WarmRecord \{/, 'the warm record description is exported');
like($handoff, qr/pub state_layout_abi: u32,/, 'the warm record carries the declared state-layout ABI');
like($handoff, qr/JWARM_ABI_MISMATCH/, 'A refuses an incompatible state-layout ABI');
like($handoff, qr/pub state_ptr: u64,/, 'WarmParams carries the swap state pointer');
like($handoff, qr/crate::live_swap::build\(/, 'A snapshots live state into the swap block');
like($handoff, qr/crate::live_swap::write_to\(/, 'and writes it to a reserved frame');
like($handoff, qr/"J: swap state abi=\{\} caps=\{\} threads=\{\} ready=\{\}"/, 'A reports the swap state');
like($handoff, qr/"J: swap ok"/, 'A reports a successful swap');
like($handoff, qr/"J: swap rolled back"/, 'A reports the rollback');
like($handoff, qr/smp::restart_ap\(\)/, 'the rollback restarts the AP into the old core');
like($handoff, qr/0x000031504157534A/, 'the warm entry checks the swap magic');
like($handoff, qr/\.Lw_msg_state_abi:/, 'the warm entry prints the transferred state');
like($handoff, qr/\.asciz "J: warm state abi="/, 'with the state ABI label');
like($handoff, qr/\.Lw_msg_caps:/, 'the capability total');
like($handoff, qr/\.Lw_msg_threads:/, 'the thread count');
like($handoff, qr/\.asciz "J: warm refused abi\\n"/, 'the warm entry refuses a bad ABI');
like($handoff, qr/\.asciz "J: warm refused state\\n"/, 'and a bad or missing state block');

my $smp = read_file("$root/kernel/crates/j-core/src/smp.rs");
like($smp, qr/pub fn restart_ap\(\) -> bool/, 'the AP restart for rollback is exported');
like($smp, qr/crate::ring3::reinit_cpu\(cpu\)/, 'the restarted AP reloads its GDT/TSS');
my $ring3 = read_file("$root/kernel/crates/j-core/src/ring3.rs");
like($ring3, qr/pub fn reinit_cpu\(/, 'per-CPU state can be force-reloaded');
my $lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($lib, qr/^pub mod live_swap;$/m, 'j-core exports the live swap module');

my $runner = read_file($script);
like($runner, qr/'rolled-back'/, 'the runner checks the rollback expectation');
like($runner, qr/J: swap ok/, 'the runner requires the swap ok line on success');
like($runner, qr/J: swap rolled back/, 'and checks the rolled-back line');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/H3 Live core swap with state transfer, ABI check and rollback.*built/s, 'the H3 slice is recorded built');
like($doc, qr/Hot reload H3 — Live core swap with state transfer, ABI check and rollback/, 'the H3 section heading is present');
like($doc, qr/Hot reload H3.*\*\*Status:\*\* built/s, 'the H3 section records built status');
like($doc, qr/JSWAP1/, 'the docs name the swap state magic');
like($doc, qr/J: swap rolled back/, 'the docs name the rollback line');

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
	skip $why, 29 if length $why;
	my $tmp = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	local $ENV{'CARGO_TARGET_DIR'} = "$tmp/target-b";
	local $ENV{'J_BUILD_TAG'} = 'warm-b';
	my $build_b = `'$cargo' build --offline --manifest-path '$manifest' -p j-boot --target x86_64-unknown-uefi --release 2>&1`;
	is($? >> 8, 0, 'the staged kernel B builds with the warm-b build tag') or diag($build_b);
	my $b_efi = "$tmp/target-b/x86_64-unknown-uefi/release/j-boot.efi";
	like(-f $b_efi ? 'yes' : 'no', qr/^yes$/, 'the kernel B image exists');
	my $valid_slot = "$tmp/valid.slot";
	my $stage_out = `'$^X' '$stager' --stage --image '$b_efi' --version warm-b --slot b --out '$valid_slot' --json 2>&1`;
	is($? >> 8, 0, 'kernel B stages into slot B with j-reload') or diag($stage_out);
	my $desc = eval { JSON::PP->new->decode($stage_out) } || {};
	my $build_id = $desc->{'build_id'} || '';
	like($build_id, qr/^[0-9a-f]{16}$/, 'the staged slot descriptor carries the build id');
	local $ENV{'CARGO_TARGET_DIR'} = "$tmp/target-a";
	delete $ENV{'J_BUILD_TAG'};
	my $prebuild = `'$^X' '$script' --build 2>&1`;
	is($? >> 8, 0, 'kernel A builds') or diag($prebuild);

	# 1. Successful live core swap: state is transferred and B reports ready.
	my $valid = `'$^X' '$script' --handoff '$valid_slot' --expect ready --timeout 40 2>&1`;
	is($? >> 8, 0, 'the valid swap run exits 0') or diag($valid);
	like($valid, qr/^J: build dev$/m, 'kernel A boots with its own build tag');
	like($valid, qr/^J: handoff slot ok build \Q$build_id\E$/m, 'A validates the staged slot and reports B build id');
	like($valid, qr/^J: swap state abi=1 caps=\d+ threads=\d+ ready=1$/m, 'A snapshots the live state (ABI 1, scheduler ready)');
	my ($swap_caps, $swap_threads) = $valid =~ /^J: swap state abi=1 caps=(\d+) threads=(\d+) ready=1$/m;
	$swap_caps //= '0';
	$swap_threads //= '0';
	my $hex_caps = sprintf('%016x', $swap_caps);
	my $hex_threads = sprintf('%016x', $swap_threads);
	like($valid, qr/^J: warm boot build \Q$build_id\E$/m, 'kernel B prints its build id on COM1');
	like($valid, qr/^J: warm state abi=0000000000000001 caps=\Q$hex_caps\E threads=\Q$hex_threads\E ready=0000000000000001$/m, 'kernel B receives the same transferred state');
	like($valid, qr/^J: warm ready$/m, 'kernel B reaches its ready marker');
	like($valid, qr/^J: handoff ok$/m, 'A confirms the handoff');
	like($valid, qr/^J: swap ok$/m, 'A confirms the live swap');
	like($valid, qr/^J: ready$/m, 'A is still running after the swap');

	# 2. Incompatible state-layout ABI: refused before the switch, A keeps serving.
	my $b_bytes = slurp_raw($b_efi);
	my $at = index($b_bytes, "JWARM01\0");
	ok($at >= 0, 'kernel B carries the warm record');
	my $abi2 = $b_bytes;
	substr($abi2, $at + 20, 4, pack('V', 2));
	my $abi2_efi = "$tmp/abi2.efi";
	spew_raw($abi2_efi, $abi2);
	my $abi2_slot = "$tmp/abi2.slot";
	my $abi2_stage = `'$^X' '$stager' --stage --image '$abi2_efi' --version warm-abi2 --slot b --out '$abi2_slot' --json 2>&1`;
	is($? >> 8, 0, 'the incompatible-ABI image stages cleanly') or diag($abi2_stage);
	my $refused = `'$^X' '$script' --handoff '$abi2_slot' --expect refused --timeout 40 2>&1`;
	is($? >> 8, 0, 'the incompatible ABI is refused and A keeps serving') or diag($refused);
	like($refused, qr/^J: handoff refused JWARM_ABI_MISMATCH$/m, 'the refusal names the ABI mismatch');
	unlike($refused, qr/^J: warm /m, 'kernel B never runs with an incompatible ABI');
	unlike($refused, qr/^J: swap ok$/m, 'the swap never happens on an incompatible ABI');
	like($refused, qr/^J: ready$/m, 'kernel A continues after the ABI refusal');

	# 3. Stalled new core: watchdog aborts, the AP restarts into A, swap rolls back.
	my $stalled = $b_bytes;
	substr($stalled, $at + 16, 4, pack('V', 1));
	my $stall_efi = "$tmp/stalled.efi";
	spew_raw($stall_efi, $stalled);
	my $stall_slot = "$tmp/stalled.slot";
	my $stall_stage = `'$^X' '$stager' --stage --image '$stall_efi' --version warm-stall --slot b --out '$stall_slot' --json 2>&1`;
	is($? >> 8, 0, 'the stalled image re-stages with the stall flag') or diag($stall_stage);
	my $stall = `'$^X' '$script' --handoff '$stall_slot' --expect rolled-back --timeout 40 2>&1`;
	is($? >> 8, 0, 'the stalled swap rolls back and A keeps serving') or diag($stall);
	like($stall, qr/^J: warm stalled$/m, 'the stalled entry prints its diagnostic');
	like($stall, qr/^J: handoff aborted no ready marker$/m, 'A reports the watchdog abort');
	like($stall, qr/^J: swap rolled back$/m, 'A restarts the AP and rolls the swap back');
	unlike($stall, qr/^J: warm ready$/m, 'the stalled entry never stamps ready');
	unlike($stall, qr/^J: swap ok$/m, 'the swap is not reported ok');
	like($stall, qr/^J: ready$/m, 'the old core keeps serving after the rollback');
}

done_testing();
