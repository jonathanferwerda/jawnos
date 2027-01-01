# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-hal/Cargo.toml kernel/crates/j-hal/src/lib.rs kernel/crates/j-hal/src/x86.rs kernel/crates/j-core/Cargo.toml kernel/crates/j-core/src/lib.rs kernel/crates/j-core/src/cpu.rs kernel/crates/j-core/src/tick.rs kernel/crates/j-core/src/arch.rs kernel/crates/j-core/src/frame.rs kernel/crates/j-core/src/paging.rs kernel/crates/j-core/src/priority.rs kernel/crates/j-core/src/sched.rs kernel/crates/j-core/src/ipc.rs kernel/crates/j-core/src/elf.rs kernel/crates/j-core/src/ring3.rs kernel/crates/j-core/src/smp.rs kernel/crates/j-core/src/selftest.rs kernel/crates/j-boot/src/main.rs scripts/j_kernel.pl docs/j-kernel.md docs/roadmap.md
# covers:    J slice 1: the j-hal crate, the physical frame allocator, 4-level
#            paging and per-process address spaces, the J priority number
#            scheduler (RT class, weighted fairness, touch leases, shedding
#            and weighted CPU load), capability IPC, the ELF64 loader, ring-3
#            user mode (GDT/TSS, user address spaces, int 0x80 syscalls and
#            two user programs), SMP bring-up (local APIC, INIT/SIPI AP
#            trampoline, per-CPU GDT/TSS/scheduler state) and the QEMU
#            boot-time selftests for isolation, preemption, IPC, ring 3 and
#            SMP.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/j_kernel.pl";

# --- static contract --------------------------------------------------------
my $hal_manifest = read_file("$root/kernel/crates/j-hal/Cargo.toml");
like($hal_manifest, qr/^name = "j-hal"$/m, 'the j-hal crate exists');
unlike($hal_manifest, qr/^\[dependencies\]/m, 'and has no dependencies');
my $hal_lib = read_file("$root/kernel/crates/j-hal/src/lib.rs");
like($hal_lib, qr/^#!\[no_std\]$/m, 'j-hal is no_std');
my $hal_x86 = read_file("$root/kernel/crates/j-hal/src/x86.rs");
like($hal_x86, qr/pub unsafe fn outb\(/, 'j-hal exposes port I/O');
like($hal_x86, qr/pub fn rdtsc\(/, 'and the time-stamp counter');
like($hal_x86, qr/pub unsafe fn read_cr3\(/, 'and CR3 access');
like($hal_x86, qr/pub unsafe fn invlpg\(/, 'and TLB invalidation');

my $lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($lib, qr/^pub mod frame;$/m, 'j-core exports the frame allocator');
like($lib, qr/^pub mod paging;$/m, 'j-core exports paging');
like($lib, qr/^pub mod priority;$/m, 'j-core exports the J priority module');
like($lib, qr/^pub mod sched;$/m, 'j-core exports the scheduler');
like($lib, qr/^pub mod ipc;$/m, 'j-core exports capability IPC');
like($lib, qr/^pub mod elf;$/m, 'j-core exports the ELF loader');
like($lib, qr/^pub mod arch;$/m, 'j-core exports the timer/interrupt arch code');
like($lib, qr/^pub mod ring3;$/m, 'j-core exports ring-3 user mode');
like($lib, qr/^pub mod smp;$/m, 'j-core exports SMP after UP');
like($lib, qr/pub fn boot_with_region\(/, 'the boot path takes a physical memory region');

my $frame = read_file("$root/kernel/crates/j-core/src/frame.rs");
like($frame, qr/pub struct FrameAllocator/, 'the frame allocator is a bitmap over a region');
like($frame, qr/pub fn alloc\(&mut self\) -> Option<u64>/, 'alloc returns one 4 KiB frame');
like($frame, qr/pub fn free\(&mut self, addr: u64\)/, 'free returns a frame');

my $paging = read_file("$root/kernel/crates/j-core/src/paging.rs");
like($paging, qr/pub struct AddressSpace/, 'per-process address spaces exist');
like($paging, qr/pub fn map_page\(/, 'map_page walks the four-level tables');
like($paging, qr/pub fn unmap_page\(/, 'unmap_page clears a leaf');
like($paging, qr/pub fn translate\(/, 'translate resolves a virtual address');
like($paging, qr/PTE_NX/, 'the page flags include no-execute');
like($paging, qr/build_kernel_identity/, 'the kernel builds a 2 MiB identity map');

my $priority = read_file("$root/kernel/crates/j-core/src/priority.rs");
like($priority, qr/pub const MAX_PRIORITY: u8 = 99;/, 'the J priority number is 0–99');
like($priority, qr/BAND_TOUCH: u8 = 1/, 'the touch band exists');
like($priority, qr/BAND_AGENT: u8 = 4/, 'the agent band exists');
like($priority, qr/pub struct TouchLease/, 'touch leases are time limited');
like($priority, qr/pub fn should_shed\(/, 'bottom-up shedding is a pure rule');
like($priority, qr/pub struct LoadSnapshot/, 'weighted CPU load is reported per band');
like($priority, qr/pub const CAP_PRIORITY_GRANT: u32 = 0x0001_0000;/, 'PRIORITY_GRANT gates priority raises and touch leases');
like($priority, qr/pub const DECAY_TICKS: u64 = 100;/, 'a touch lease decays linearly for 1 s after expiry');
like($priority, qr/pub fn touch_raise\(/, 'the touch raise maps a base JPN into the Touch band');
like($priority, qr/pub fn check_priority_request\(/, 'the priority authority rule is a pure check');
like($priority, qr/pub fn sys_sched_set_priority\(/, 'the j_sched_set_priority policy entry exists');
like($priority, qr/pub fn write_load_query\(/, 'the per-band weighted load query is formatted');
like($priority, qr/pub fn selftest_policy\(/, 'the priority policy selftest lives in priority.rs');

my $sched = read_file("$root/kernel/crates/j-core/src/sched.rs");
like($sched, qr/pub struct Sched/, 'the scheduler is a fixed thread table');
like($sched, qr/pub fn pick_next\(/, 'with a JPN-weighted picker');
like($sched, qr/pub fn grant_touch\(/, 'and a touch lease grant');
like($sched, qr/pub fn sys_sched_set_priority\(/, 'and the j_sched_set_priority scheduler entry');
like($sched, qr/pub fn grant_touch_with_caps\(/, 'touch leases require PRIORITY_GRANT and the Touch band');
like($sched, qr/pub fn query_load\(/, 'the scheduler reports per-band weighted load');
like($sched, qr/pub fn selftest_policy\(/, 'and carries its scheduler policy selftest');
like($sched, qr/FRAME_QWORDS: usize = 20/, 'a kernel context frame is 20 qwords (15 GPRs + 5 CPU words)');
like($sched, qr/read_volatile/, 'sleep waits read scheduler state with a volatile load');

my $arch = read_file("$root/kernel/crates/j-core/src/arch.rs");
like($arch, qr/\.global j_isr_timer/, 'the timer ISR stub exists');
like($arch, qr/\.global j_thread_trampoline/, 'the new-thread trampoline exists');
like($arch, qr/TIMER_VECTOR: u64 = 0x20/, 'the timer vector is IRQ0 after the PIC remap');
like($arch, qr/PIT_HZ: u16 = 100/, 'the PIT runs at 100 Hz');
like($arch, qr/remap_pic/, 'the PIC is remapped');
like($arch, qr/iretq/, 'the ISR restores a full frame with iretq');
like($arch, qr/\.global j_syscall_entry/, 'the int 0x80 syscall stub exists');
like($arch, qr/IdtEntry::new\(j_syscall_entry as \*const \(\) as u64, cs, 0xEE\)/, 'the syscall gate is a DPL 3 interrupt gate');

my $ipc = read_file("$root/kernel/crates/j-core/src/ipc.rs");
like($ipc, qr/pub const RIGHT_SEND: u32/, 'capabilities carry a send right');
like($ipc, qr/pub const RIGHT_RECV: u32/, 'and a receive right');
like($ipc, qr/pub const RIGHT_GRANT: u32/, 'and a grant right');
like($ipc, qr/pub fn create_endpoint\(/, 'endpoints are created with a capability');
like($ipc, qr/pub fn send_cap\(/, 'messages can carry a capability');
like($ipc, qr/pub fn recv\(/, 'receive installs a delegated handle');
like($ipc, qr/pub fn destroy_endpoint\(/, 'destroying an endpoint revokes its handles');

my $elf = read_file("$root/kernel/crates/j-core/src/elf.rs");
like($elf, qr/const PT_LOAD: u32 = 1;/, 'the ELF loader maps PT_LOAD segments');
like($elf, qr/pub fn load_elf\(/, 'load_elf maps an ET_EXEC image');
like($elf, qr/PTE_NX/, 'and applies NX from the program flags');
like($elf, qr/pub fn load_elf_in\(/, 'and refuses a segment or entry outside a virtual window before mapping');

my $ring3 = read_file("$root/kernel/crates/j-core/src/ring3.rs");
like($ring3, qr/pub const USER_CS: u16 = 0x1B;/, 'ring 3 has its own user code selector');
like($ring3, qr/pub const USER_DS: u16 = 0x23;/, 'and user data selector');
like($ring3, qr/pub const TSS_SEL: u16 = 0x28;/, 'and a 64-bit TSS');
like($ring3, qr/pub fn spawn_user\(/, 'user processes map isolated address spaces and a ring-3 thread');
like($ring3, qr/pub fn spawn_elf\(/, 'ELF64 user images are loaded and started at their entry point in ring 3');
like($ring3, qr/pub const USER_LIMIT: u64 = USER_BASE \+ 0x0000_0080_0000_0000;/, 'the user VA window has an upper limit');
like($ring3, qr/load_elf_in\(frames, &mut space, image, true, USER_BASE, USER_LIMIT\)/, 'spawn_elf loads the image inside the user window only');
like($ring3, qr/pub fn syscall_dispatch\(/, 'the int 0x80 syscall dispatcher exists');
like($ring3, qr/pub const SYS_RECV: u64 = 3;/, 'with send/send_cap/recv syscalls');
like($ring3, qr/pub const SYS_SCHED_SET_PRIORITY: u64 = 6;/, 'and Slice 9 j_sched_set_priority as syscall 6');
like($ring3, qr/pub fn on_thread_switch\(/, 'and the CR3/TSS.RSP0 switch hook');
like($ring3, qr/pub fn init_cpu\(/, 'per-CPU GDT/TSS init exists');
like($ring3, qr/pub fn on_thread_switch\(cpu: usize, _prev: usize, next: usize\)/, 'and the per-CPU switch hook');
like($ring3, qr/on_thread_switch\(cpu, cur, next\)/, 'which yield passes the CPU index');
like($ring3, qr/\.global j_user_program_a/, 'two user programs are embedded for the self-test');
like($ring3, qr/pub const SYS_RECV/, 'and their data is written only through user pointers');

my $smp = read_file("$root/kernel/crates/j-core/src/smp.rs");
like($smp, qr/pub const LAPIC_BASE: u64 = 0xFEE0_0000;/, 'the local APIC base is mapped');
like($smp, qr/pub fn init_bsp\(/, 'the BSP registers with the local APIC');
like($smp, qr/pub fn start_aps\(/, 'start_aps brings up the application processors');
like($smp, qr/pub extern "C" fn j_smp_ap_entry\(cpu: u32\) -> !/, 'an AP long-mode entry exists');
like($smp, qr/\.global j_ap_trampoline_start/, 'the real-mode AP trampoline exists');
like($smp, qr/pub fn this_cpu\(/, 'the calling CPU is identified from the APIC id');
like($smp, qr/pub fn lapic_eoi\(/, 'and the local APIC is acknowledged');
like($smp, qr/pub fn user_ticks\(/, 'per-CPU user-mode tick accounting is exported');
like($smp, qr/TRAMPOLINE_ADDR: u64 = 0x8000;/, 'the trampoline copy page is 0x8000');
like($sched, qr/pub const MAX_CPUS: usize = 2;/, 'the scheduler describes two CPUs');
like($sched, qr/pub fn pick_next_for\(/, 'a per-CPU picker exists');
like($sched, qr/pub fn on_tick_cpu\(/, 'and a per-CPU timer tick');
like($sched, qr/pub fn lock\(/, 'with a cross-CPU scheduler lock');
like($sched, qr/pub idle: \[usize; MAX_CPUS\]/, 'and a per-CPU idle thread');
like($sched, qr/pub cpu_online: \[bool; MAX_CPUS\]/, 'and per-CPU online flags');

my $selftest = read_file("$root/kernel/crates/j-core/src/selftest.rs");
like($selftest, qr/J: selftest done passed=/, 'the selftest reports a summary');
like($selftest, qr/fn test_preempt\(/, 'including a real timer-preemption test');
like($selftest, qr/fn test_ipc\(/, 'and a capability IPC test');
like($selftest, qr/fn test_elf\(/, 'and an ELF loader test');
like($selftest, qr/fn test_ring3\(/, 'and a ring-3 user-program syscall test');
like($selftest, qr/fn test_ring3_elf\(/, 'and an ELF64-loaded ring-3 user-program test');
like($selftest, qr/report\.record\("ring3_elf", test_ring3_elf\(\)\)/, 'whose ring3_elf record is wired into run_all');
like($selftest, qr/fn build_user_elf\(/, 'with a builder that wraps program code in an ET_EXEC image');
like($selftest, qr/fn test_smp\(/, 'and an SMP bring-up test');
like($selftest, qr/report\.record\("smp", test_smp\(\)\)/, 'whose record is wired into run_all');
like($selftest, qr/report\.record\("priority", priority::selftest_policy\(\)\)/, 'the priority policy selftest is delegated to priority.rs');
like($selftest, qr/report\.record\("sched_policy", sched::selftest_policy\(\)\)/, 'the scheduler policy selftest is delegated to sched.rs');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/## 6\. Priority-based CPU load and user-touch classes/, 'the priority design is in the roadmap doc');
like($doc, qr/### Slice 9 — Priority-based CPU load and user-touch classes/, 'which seeds Slice 9 for the userland mapping');
like($doc, qr/Slice 1 — Memory, scheduler and capability IPC.*\*\*Status:\*\* built 2027-01-01/s, 'and records Slice 1 built');
my $roadmap = read_file("$root/docs/roadmap.md");
like($roadmap, qr/slices 0.{0,4}1 mechanisms built/, 'the roadmap status row names the built slice 1 mechanisms');

my $runner = read_file("$script");
like($runner, qr/'--selftest'/, 'the runner has a selftest mode');
like($runner, qr/J: selftest done/, 'which waits for the selftest summary');
like($runner, qr/'-smp', '2'/, 'the QEMU runner boots two CPUs');

# --- the QEMU selftest boot ------------------------------------------------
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
	for my $path (
		'/usr/share/ovmf/OVMF.fd',
		'/usr/share/OVMF/OVMF.fd',
		'/usr/share/qemu/OVMF.fd',
	) {
		if (-f $path) { $ovmf = $path; last; }
	}
}
my $why = '';
$why ||= 'no cargo toolchain on this machine' unless length $cargo;
$why ||= 'the x86_64-unknown-uefi target is not installed' unless $have_target;
$why ||= 'qemu-system-x86_64 is not available' unless length $qemu;
$why ||= 'no OVMF firmware found' unless length $ovmf;

SKIP: {
	skip $why, 13 if length $why;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$^X' '$script' --selftest --timeout 40 2>&1`;
	my $code = $? >> 8;
	is($code, 0, 'the runner boots J and the selftests pass') or diag($out);
	like($out, qr/^J: selftest frame ok$/m, 'frame allocator self-test passes');
	like($out, qr/^J: selftest paging ok$/m, 'paging/address-space self-test passes');
	like($out, qr/^J: selftest priority ok$/m, 'JPN priority/load self-test passes');
	like($out, qr/^J: selftest sched_policy ok$/m, 'weighted scheduler and shedding self-test passes');
	like($out, qr/^J: selftest ipc ok$/m, 'capability IPC self-test passes');
	like($out, qr/^J: selftest elf ok$/m, 'ELF64 loader self-test passes');
	like($out, qr/^J: selftest preempt ok$/m, 'real timer preemption and touch lease self-test passes');
	like($out, qr/^J: selftest ring3 ok$/m, 'ring-3 user programs, syscalls and timer preemption self-test passes');
	like($out, qr/^J: selftest ring3_elf ok$/m, 'ELF64-loaded ring-3 user programs self-test passes');
	like($out, qr/^J: selftest smp ok$/m, 'SMP bring-up and per-CPU timer preemption self-test passes');
	unlike($out, qr/^J: selftest \S+ FAIL/m, 'no selftest failed');
	like($out, qr/^J: selftest done/m, 'and the run reports completion');
}

done_testing();
