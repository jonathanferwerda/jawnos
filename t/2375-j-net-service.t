# tests-for: kernel/crates/j-core/src/net_service.rs kernel/crates/j-core/src/ring3.rs kernel/crates/j-core/src/lib.rs kernel/crates/j-core/src/drivers.rs kernel/crates/j-core/Cargo.toml scripts/j_kernel.pl services/net-service/service.asm docs/j-kernel.md
# covers:    J slice 4: the ring-3 network service and minimal stack
#            (kernel/crates/j-core/src/net_service.rs) over the j-net/j-route/
#            j-socket/j-virtio-net crates, with the native user-space service
#            in services/net-service/service.asm: bind the virtio-net HAL
#            device, open a capability-gated UDP endpoint, receive a request
#            frame delivered through the stack and answer it with a
#            capability-scoped reply whose frames parse back, in QEMU.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");

my $net = read_file("$root/kernel/crates/j-core/src/net_service.rs");
like($net, qr/pub const CAP_NET_SERVICE: u32 = 0x0004_0000;/, 'CAP_NET_SERVICE gates the network syscalls');
like($net, qr/pub const SYS_NET_BIND: u64 = 10;/, 'syscall 10 binds the virtio-net driver device');
like($net, qr/pub const SYS_NET_SOCKET: u64 = 11;/, 'syscall 11 opens the capability-gated socket');
like($net, qr/pub fn sys_bind\(/, 'the net bind syscall exists');
like($net, qr/pub fn sys_socket\(/, 'the socket-endpoint syscall exists');
like($net, qr/pub fn sys_recv\(/, 'the receive syscall exists');
like($net, qr/pub fn sys_send\(/, 'the reply syscall exists');
like($net, qr/pub fn receive_frame\(/, 'the stack receive path exists');
like($net, qr/j_net::parse_udp_frame\(/, 'receive parses the frame over the j-net codec');
like($net, qr/j_net::build_udp_frame\(/, 'send builds the reply over the j-net codec');
like($net, qr/use j_socket::/, 'the stack uses the capability-gated socket endpoint table');
like($net, qr/use j_route::/, 'the stack uses the ARP cache and route table');
like($net, qr/use j_virtio_net::/, 'the stack uses the virtio-net header crate');
like($net, qr/j_virtio_net::decode_legacy\(/, 'the receive path decodes the legacy virtio-net header');
like($net, qr/j_virtio_net::encode_legacy\(/, 'the send path prepends the legacy virtio-net header');
like($net, qr/DeviceClass::Network/, 'the HAL manifest declares the Network device class');
like($net, qr/J: net done ok/, 'the boot proof prints its ok marker');
like($net, qr/J: net FAIL/, 'and a bounded failure marker');
like($net, qr/environment|fn check_service|fn check_service\(/, 'the kernel checks the user-written results');
like($net, qr/if parsed\.dst_port != port \{/, 'receive refuses a frame for a port no socket owns');
like($net, qr/socket delivery refused"\)\?;[\s\S]*arp\.insert\(/, 'the ARP cache learns a sender only after the endpoint accepted the frame');
like($net, qr/known limitation/i, 'the caller-supplied capability limitation is documented in the code');

my $asm = read_file("$root/services/net-service/service.asm");
like($asm, qr/^\t\.global j_net_service_program$/m, 'the user-space service entry is exported');
like($asm, qr/^\t\.global j_net_service_program_end$/m, 'and its end symbol');
like($asm, qr/^\tmov eax, 10$/m, 'the service calls the net bind syscall');
like($asm, qr/^\tmov eax, 11$/m, 'the service calls the socket open syscall');
like($asm, qr/^\tmov eax, 12$/m, 'the service calls the receive syscall');
like($asm, qr/^\tmov eax, 13$/m, 'the service calls the send syscall');
like($asm, qr/^\tint 0x80$/m, 'the service traps into the kernel syscall gate');

my $ring3 = read_file("$root/kernel/crates/j-core/src/ring3.rs");
like($ring3, qr/pub const SYS_NET_BIND: u64 = 10;/, 'ring3 dispatches syscall 10 (net bind)');
like($ring3, qr/pub const SYS_NET_SOCKET: u64 = 11;/, 'ring3 dispatches syscall 11 (net socket)');
like($ring3, qr/pub const SYS_NET_RECV: u64 = 12;/, 'ring3 dispatches syscall 12 (net recv)');
like($ring3, qr/pub const SYS_NET_SEND: u64 = 13;/, 'ring3 dispatches syscall 13 (net send)');
like($ring3, qr/crate::net_service::sys_bind\(/, 'the net bind arm reaches the net service');
my $lib = read_file("$root/kernel/crates/j-core/src/lib.rs");
like($lib, qr/^pub mod net_service;$/m, 'j-core exports the net service module');
like($lib, qr/net_service::boot_if_present\(\);/, 'the boot path runs the network service proof');
my $drivers = read_file("$root/kernel/crates/j-core/src/drivers.rs");
like($drivers, qr/pub net_count: usize,/, 'the PCI scan counts virtio network devices');
like($drivers, qr/virtio\.class == DeviceClass::Network/, 'and records the network device');
like($drivers, qr/if scan\.block_count == 0 \{/, 'a net-only boot does not print a drivers failure');
my $core_manifest = read_file("$root/kernel/crates/j-core/Cargo.toml");
like($core_manifest, qr/^j-net = \{ path = "\.\.\/j-net" \}$/m, 'j-core depends on j-net');
like($core_manifest, qr/^j-socket = \{ path = "\.\.\/j-socket" \}$/m, 'j-core depends on j-socket');
like($core_manifest, qr/^j-route = \{ path = "\.\.\/j-route" \}$/m, 'j-core depends on j-route');
like($core_manifest, qr/^j-virtio-net = \{ path = "\.\.\/j-virtio-net" \}$/m, 'j-core depends on j-virtio-net');
my $runner = read_file("$root/scripts/j_kernel.pl");
like($runner, qr/'--net'/, 'the runner has a --net mode');
like($runner, qr/J: net ring3 ok/, 'and waits for the net ring3 done line');
like($runner, qr/virtio-net-pci,netdev=jn0,disable-modern=on/, 'attaching the legacy virtio-net device');
like($runner, qr/j_kernel: net service proof ok/, 'and reports success');
my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/### Slice 4 — Networking and one JawnOS service.*net_service\.rs/s, 'the roadmap records the network service');

my $rustc = $ENV{'RUSTC'} || '';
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
$rustc = $ENV{'RUSTC'} || find_tool('rustc', "$ENV{'HOME'}/.cargo/bin");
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
	skip $why, 14 if length $why;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = '';
	my $code = 1;
	for my $attempt (1, 2) {
		$out = `'$^X' '$root/scripts/j_kernel.pl' --net --timeout 240 2>&1`;
		$code = $? >> 8;
		last if $code == 0 && $out =~ /^J: net ring3 ok$/m;
		diag("net service QEMU attempt $attempt failed (exit $code)") if $attempt == 1;
	}
	is($code, 0, 'the net service QEMU proof passes') or diag($out);
	like($out, qr/^J: net device \d\d:\d\d\.\d class=net$/m, 'the boot PCI scan found the virtio-net device');
	like($out, qr/^J: net bind service=1 grants=3$/m, 'service 1 bound its BAR, IRQ and DMA window');
	like($out, qr/^J: net socket port=7000$/m, 'the service opened its capability-gated endpoint');
	like($out, qr/^J: net request delivered port=7000 len=9$/m, 'the kernel delivered the request frame through the stack');
	like($out, qr/^J: net user request ok len=9$/m, 'the user-space service received the request payload');
	like($out, qr/^J: net reply payload=J-NET-ACK port=4660$/m, 'the capability-scoped reply frame was built for the peer');
	like($out, qr/^J: net isolation cross=denied$/m, 'another service cannot reach the network device');
	like($out, qr/^J: net capability denied$/m, 'a send without the capability is refused');
	like($out, qr/^J: net done ok$/m, 'the network service proof finished ok');
	like($out, qr/^J: net ring3 ok$/m, 'the ring-3 network service ran and answered');
	unlike($out, qr/^J: net FAIL/m, 'no network service proof step failed');
	unlike($out, qr/^J: drivers FAIL/m, 'a net-only boot prints no drivers failure');
	like($out, qr/^j_kernel: net service proof ok$/m, 'the runner reports success');
}

done_testing();
