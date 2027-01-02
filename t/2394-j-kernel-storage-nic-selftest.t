# tests-for: kernel/crates/j-core/Cargo.toml kernel/crates/j-core/src/selftest.rs kernel/Cargo.lock docs/j-kernel.md
# covers:    Slice 8 selftest ladder wiring (job 00001467): j-core depends on
#            j-nvme/j-ahci/j-nic and run_all records nvme_driver, ahci_driver
#            and nic_dhcp; the QEMU selftest boot prints the three markers and
#            reaches passed>=18 failed=0 (verified on ks5 VM 104).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/j_kernel.pl";

# --- static contract ---------------------------------------------------------

my $manifest = read_file("$root/kernel/crates/j-core/Cargo.toml");
like($manifest, qr/^j-nvme = \{ path = "\.\.\/j-nvme" \}$/m, 'j-core depends on j-nvme');
like($manifest, qr/^j-ahci = \{ path = "\.\.\/j-ahci" \}$/m, 'j-core depends on j-ahci');
like($manifest, qr/^j-nic = \{ path = "\.\.\/j-nic" \}$/m, 'j-core depends on j-nic');

my $selftest = read_file("$root/kernel/crates/j-core/src/selftest.rs");
like($selftest, qr/report\.record\("nvme_driver", test_nvme_driver\(\)\)/, 'run_all records the nvme_driver selftest');
like($selftest, qr/report\.record\("ahci_driver", test_ahci_driver\(\)\)/, 'run_all records the ahci_driver selftest');
like($selftest, qr/report\.record\("nic_dhcp", test_nic_dhcp\(\)\)/, 'run_all records the nic_dhcp selftest');
like($selftest, qr/fn test_nvme_driver\(\) -> Result<\(\), &'static str>/, 'the nvme_driver selftest exists');
like($selftest, qr/fn test_ahci_driver\(\) -> Result<\(\), &'static str>/, 'the ahci_driver selftest exists');
like($selftest, qr/fn test_nic_dhcp\(\) -> Result<\(\), &'static str>/, 'the nic_dhcp selftest exists');
like($selftest, qr/use j_nvme::/, 'nvme_driver drives j-nvme');
like($selftest, qr/use j_ahci::/, 'ahci_driver drives j-ahci');
like($selftest, qr/use j_nic::/, 'nic_dhcp drives j-nic');
like($selftest, qr/NvmeDisk::identify\(mock, 1\)/, 'nvme_driver identifies and uses the mock disk');
like($selftest, qr/AhciDisk::identify\(mock\)/, 'ahci_driver identifies and uses the mock disk');
like($selftest, qr/DhcpClient::new\(mac,/, 'nic_dhcp runs the DHCP client');
like($selftest, qr/apply_lease\(&lease, &mut table\)/, 'nic_dhcp applies the lease to the route table');
like($selftest, qr/build_prdt\(0x003F_0000/, 'ahci_driver splits the PRDT at the 4 MiB boundary');
like($selftest, qr/plan_prp\(0x1000_0000, 3 \* 4096/, 'nvme_driver plans a PRP list');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/Selftest ladder wiring \(job 00001467\)/, 'the docs record the selftest ladder wiring');
like($doc, qr/J: selftest nvme_driver ok/, 'naming the nvme_driver marker');
like($doc, qr/J: selftest ahci_driver ok/, 'the ahci_driver marker');
like($doc, qr/J: selftest nic_dhcp ok/, 'the nic_dhcp marker');
like($doc, qr/ks5 VM 104/, 'and the ks5 VM 104 ladder verification');

# --- QEMU selftest boot ------------------------------------------------------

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

my $rustc = $ENV{'RUSTC'} || find_exe('rustc', "$ENV{'HOME'}/.cargo/bin");
my $qemu = $ENV{'QEMU'} || find_exe('qemu-system-x86_64', '/usr/bin');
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

SKIP: {
	my $why = '';
	$why ||= 'the x86_64-unknown-uefi target is not installed' unless $have_target;
	$why ||= 'qemu-system-x86_64 is not available' unless length $qemu;
	$why ||= 'no OVMF firmware found' unless length $ovmf;
	skip $why, 6 if length $why;
	my $out = `'$^X' '$script' --selftest --timeout 60 2>&1`;
	is($? >> 8, 0, 'the QEMU selftest boot passes') or diag($out);
	like($out, qr/^J: selftest nvme_driver ok$/m, 'the nvme_driver selftest passes');
	like($out, qr/^J: selftest ahci_driver ok$/m, 'the ahci_driver selftest passes');
	like($out, qr/^J: selftest nic_dhcp ok$/m, 'the nic_dhcp selftest passes');
	unlike($out, qr/^J: selftest \S+ FAIL/m, 'no selftest failed');
	if ($out =~ /^J: selftest done passed=(\d+) failed=(\d+)$/m) {
		cmp_ok($1, '>=', 18, 'at least 18 selftests passed');
		is($2, 0, 'no selftests failed in the summary');
	}
	else {
		fail('the selftest summary line is present');
		fail('no selftests failed in the summary');
	}
}

done_testing();
