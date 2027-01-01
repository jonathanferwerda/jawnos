#!/usr/bin/perl

# j_kernel_vm.pl - run the J kernel QEMU tests in the ks5 test VM.
#
# The kernel's QEMU selftests also run in a dedicated disposable Debian VM on
# the ks5 Proxmox host (VM 104, j-kernel-test). This runner:
#   1. resolves the VM's vmbr1 address from ks5's `qm config <vmid>`
#      (ipconfig0 ip=<addr>/<bits>,gw=<gw>) unless --address is given,
#   2. syncs kernel/Cargo.toml, kernel/Cargo.lock, kernel/crates and
#      scripts/j_kernel.pl to the VM over ssh (ProxyJump <host>), and
#   3. runs scripts/j_kernel.pl there with the VM's rustup toolchain.
#
#   perl scripts/j_kernel_vm.pl [--selftest|--run|--build] [--timeout N]
#                               [--host ks5] [--vmid 104] [--vmuser jawn]
#                               [--address ADDR] [--remote-dir jawnos]
#                               [--no-sync] [--dry-run] [--help]
#
# Exit: 0 the remote command succeeded - the remote exit code on failure -
#       2 usage.

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use Getopt::Long qw(GetOptions);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

my %opt = (
	host       => 'ks5',
	vmid       => 104,
	vmuser     => 'jawn',
	address    => undef,
	remote_dir => 'jawnos',
	mode       => 'selftest',
	timeout    => undef,
	sync       => 1,
	dry_run    => 0,
	help       => 0,
);

GetOptions(
	'host=s'       => \$opt{'host'},
	'vmid=i'       => \$opt{'vmid'},
	'vmuser=s'     => \$opt{'vmuser'},
	'address=s'    => \$opt{'address'},
	'remote-dir=s' => \$opt{'remote_dir'},
	'selftest'     => sub { $opt{'mode'} = 'selftest' },
	'run|smoke'    => sub { $opt{'mode'} = 'smoke' },
	'build'        => sub { $opt{'mode'} = 'build' },
	'timeout=i'    => \$opt{'timeout'},
	'no-sync'      => sub { $opt{'sync'} = 0 },
	'dry-run'      => \$opt{'dry_run'},
	'help|h'       => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};

die "j_kernel_vm: --vmid must be a positive number\n" unless $opt{'vmid'} =~ /\A\d+\z/ && $opt{'vmid'} > 0;
die "j_kernel_vm: --host is required\n" unless defined $opt{'host'} && length $opt{'host'};
die "j_kernel_vm: --vmuser is required\n" unless defined $opt{'vmuser'} && length $opt{'vmuser'};
die "j_kernel_vm: --remote-dir must be a simple relative name\n"
	unless defined $opt{'remote_dir'} && $opt{'remote_dir'} =~ /\A[A-Za-z0-9_.-]+\z/;
die "j_kernel_vm: --timeout must be a positive number\n"
	if defined $opt{'timeout'} && $opt{'timeout'} !~ /\A\d+\z/;

my $root = abs_path(getcwd());
my $mode_flag = $opt{'mode'} eq 'smoke' ? '--run' : '--' . $opt{'mode'};
my $timeout_flag = defined $opt{'timeout'} ? " --timeout $opt{'timeout'}" : '';
my $ssh_opts = "-o BatchMode=yes -o ProxyJump=$opt{'host'} -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=15";

# The resolve command runs on the Proxmox host; `qm config` is root-only, and
# the host user has passwordless sudo.
my $resolve_cmd = "ssh -o BatchMode=yes $opt{'host'} \"sudo -n /usr/sbin/qm config $opt{'vmid'}\"";
my $address = $opt{'address'};
my $resolve_note = '';
if (!defined $address || !length $address) {
	if ($opt{'dry_run'}) {
		$address = '<vmbr1-address>';
		$resolve_note = " (resolved by: $resolve_cmd)";
	}
	else {
		my ($rc, $out, $err) = run_capture(20, qw(ssh -o BatchMode=yes), $opt{'host'}, "sudo -n /usr/sbin/qm config $opt{'vmid'}");
		die "j_kernel_vm: could not read VM $opt{'vmid'} from $opt{'host'}: " . ($err =~ /\S/ ? $err : "exit $rc") . "\n"
			if $rc != 0 || !length $out;
		if ($out =~ /^ipconfig0:\s*ip=([0-9.]+)\/\d+/m) {
			$address = $1;
		}
		die "j_kernel_vm: VM $opt{'vmid'} on $opt{'host'} has no static ipconfig0 address (pass --address)\n"
			unless defined $address && length $address;
	}
}

my $target = "$opt{'vmuser'}\@$address";
my @sync_argv = (
	'sh', '-c',
	"tar -C '$root' --exclude=kernel/target -cf - kernel/Cargo.toml kernel/Cargo.lock kernel/crates scripts/j_kernel.pl"
	. " | ssh $ssh_opts '$target' 'mkdir -p $opt{'remote_dir'} && tar -C $opt{'remote_dir'} -xf -'",
);
my $remote_cmd = "cd $opt{'remote_dir'} && export PATH=\$HOME/.cargo/bin:\$PATH"
	. " CARGO_TARGET_DIR=\$HOME/$opt{'remote_dir'}/kernel/target"
	. " && perl scripts/j_kernel.pl $mode_flag$timeout_flag";
my @run_argv = (
	'ssh', split(/ /, $ssh_opts), $target, $remote_cmd,
);

if ($opt{'dry_run'}) {
	if ($resolve_note) { print "resolve:$resolve_note\n"; }
	if ($opt{'sync'}) { print "sync: " . $sync_argv[2] . "\n"; }
	print "run: ssh $ssh_opts '$target' \"$remote_cmd\"\n";
	exit 0;
}

if ($opt{'sync'}) {
	my $sync_rc = system(@sync_argv);
	die "j_kernel_vm: sync to $target failed (exit " . ($sync_rc >> 8) . ")\n" if $sync_rc != 0;
}

my $run_rc = system(@run_argv);
exit($run_rc == 0 ? 0 : ($run_rc >> 8) || 1);

sub run_capture {
	my ($limit, @command) = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, @command) };
	return (127, '', "could not run $command[0]: $@") unless $pid;
	close $in;
	local $/;
	my $out_text = <$out> // '';
	my $err_text = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $out_text, $err_text);
}

sub usage {
	my ($code) = @_;
	my $fh = $code ? \*STDERR : \*STDOUT;
	print {$fh} <<'USAGE';
j_kernel_vm.pl - run the J kernel QEMU tests in the ks5 test VM

  perl scripts/j_kernel_vm.pl [options]

  --selftest       run scripts/j_kernel.pl --selftest in the VM (default)
  --run            run scripts/j_kernel.pl --run (boot smoke)
  --build          build the kernel image in the VM and exit
  --timeout N      pass --timeout N to scripts/j_kernel.pl
  --host NAME      ssh config host for the Proxmox host (default ks5)
  --vmid N         Proxmox VM id of the test VM (default 104)
  --vmuser USER    ssh user in the VM (default jawn)
  --address ADDR   VM address; skips resolving it from `qm config` on the host
  --remote-dir D   directory on the VM to sync into (default jawnos)
  --no-sync        skip syncing the kernel workspace to the VM
  --dry-run        print the planned sync and run commands without connecting
  --help           this text

The runner resolves the VM's vmbr1 address from `qm config <vmid>`
(ipconfig0), syncs kernel/Cargo.toml, kernel/Cargo.lock, kernel/crates and
scripts/j_kernel.pl over ssh (ProxyJump <host>), then runs scripts/j_kernel.pl
in the VM with its rustup toolchain.

USAGE
	exit $code;
}
