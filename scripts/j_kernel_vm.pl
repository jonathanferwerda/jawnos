#!/usr/bin/perl

# j_kernel_vm.pl - run the J kernel QEMU tests in the ks5 test VM.
#
# The kernel's QEMU selftests also run in a dedicated disposable Debian VM on
# the ks5 Proxmox host (VM 104, j-kernel-test). This runner:
#   1. resolves the VM's vmbr1 address from ks5's `qm config <vmid>`
#      (ipconfig0 ip=<addr>/<bits>,gw=<gw>) unless --address is given,
#   2. syncs kernel/Cargo.toml, kernel/Cargo.lock, kernel/crates, services and
#      scripts/j_kernel.pl to the VM over ssh (ProxyJump <host>),
#   3. uploads any local scenario image (--blk-image FILE, --handoff FILE)
#      into <remote-dir>/j-input, and
#   4. runs scripts/j_kernel.pl there with the VM's rustup toolchain for the
#      chosen scenario (or every scenario with --matrix).
#
#   perl scripts/j_kernel_vm.pl [--selftest|--run|--build|--seed-image|--drivers]
#                               [--blk-image [FILE]]
#                               [--handoff FILE [--expect ready|refused|aborted|rolled-back]]
#                               [--matrix] [--timeout N]
#                               [--host ks5] [--vmid 104] [--vmuser jawn]
#                               [--address ADDR] [--remote-dir jawnos]
#                               [--no-sync] [--dry-run] [--help]
#
# Every option that reaches ssh or tar is validated strictly (no shell
# metacharacters, NUL, whitespace, leading dash or '..' escapes), every flag
# forwarded to scripts/j_kernel.pl is validated before it is passed through,
# and both the sync and the run are exec'd list-form: the sync and each upload
# run tar and ssh as two processes joined by a pipe, never through a shell.
#
# Exit: 0 the remote command succeeded - the remote exit code on failure (or 1
#       in --matrix when any scenario failed) - 2 usage.

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use File::Basename qw(basename dirname);
use Getopt::Long qw(GetOptions);
use IPC::Open3 qw(open3);
use POSIX ();
use Symbol qw(gensym);

my %opt = (
	host       => 'ks5',
	vmid       => 104,
	vmuser     => 'jawn',
	address    => undef,
	remote_dir => 'jawnos',
	mode       => 'selftest',
	timeout    => 60,
	sync       => 1,
	dry_run    => 0,
	help       => 0,
	blk_image  => undef,
	handoff    => undef,
	expect     => undef,
	drivers    => 0,
	matrix     => 0,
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
	'seed-image'   => sub { $opt{'mode'} = 'seedimage' },
	'blk-image:s'  => sub {
		$opt{'mode'} = 'blkimage';
		$opt{'blk_image'} = defined $_[1] ? $_[1] : '';
	},
	'handoff=s'    => sub { $opt{'mode'} = 'handoff'; $opt{'handoff'} = $_[1] },
	'expect=s'     => \$opt{'expect'},
	'drivers'      => sub { $opt{'mode'} = 'drivers'; $opt{'drivers'} = 1 },
	'matrix'       => \$opt{'matrix'},
	'timeout=i'    => \$opt{'timeout'},
	'no-sync'      => sub { $opt{'sync'} = 0 },
	'dry-run'      => \$opt{'dry_run'},
	'help|h'       => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};

# A plain name/token: starts alphanumeric, then letters, digits, '_', '.', '-';
# never a '..' escape and never empty.
sub valid_token {
	my ($v) = @_;
	return defined $v && length $v && $v =~ /\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/ && index($v, '..') < 0;
}

# An address: IPv4, IPv6 or hostname characters only, no '..' escape.
sub valid_address {
	my ($v) = @_;
	return defined $v && length $v && $v =~ /\A[A-Za-z0-9][A-Za-z0-9.:_-]*\z/ && index($v, '..') < 0;
}

# A local scenario image path (--blk-image FILE / --handoff FILE): a readable
# regular file with a strict allowlist (letters, digits, '.', '_', '-', '/'
# only, no '..' traversal, at most 512 characters). Returns (absolute path,
# plain basename).
sub valid_input {
	my ($path, $flag) = @_;
	die "j_kernel_vm: $flag needs a local image path\n" unless defined $path && length $path;
	die "j_kernel_vm: $flag path is not allowed\n"
		if length $path > 512 || $path !~ /\A[A-Za-z0-9._\/-]+\z/ || $path =~ /(?:^|\/)\.\.(?:\/|$)/;
	die "j_kernel_vm: $flag file not found: $path\n" unless -f $path && -r _;
	my $abs = abs_path($path);
	die "j_kernel_vm: could not resolve the $flag path: $path\n" unless defined $abs && length $abs;
	my $name = basename($abs);
	die "j_kernel_vm: $flag file name is not a plain name: $name\n" unless valid_token($name);
	return ($abs, $name);
}

# A token forwarded to scripts/j_kernel.pl on the VM: a flag name, or a plain
# value (an uploaded image's relative path, a positive number or the --expect
# word) with no shell metacharacters and no '..' escape.
sub safe_flag_arg {
	my ($v) = @_;
	return 0 unless defined $v && length $v && length $v <= 512;
	return 1 if $v =~ /\A--[a-z][a-z-]*\z/;
	return 1 if $v =~ /\A[A-Za-z0-9][A-Za-z0-9._\/-]*\z/ && index($v, '..') < 0;
	return 0;
}

die "j_kernel_vm: --vmid must be a positive number\n" unless defined $opt{'vmid'} && $opt{'vmid'} =~ /\A\d+\z/ && $opt{'vmid'} > 0;
die "j_kernel_vm: --host must be a plain host name (letters, digits, . _ -)\n" unless valid_token($opt{'host'});
die "j_kernel_vm: --vmuser must be a plain user name (letters, digits, . _ -)\n" unless valid_token($opt{'vmuser'});
die "j_kernel_vm: --remote-dir must be a plain relative directory name\n" unless valid_token($opt{'remote_dir'});
die "j_kernel_vm: --address must be an address or host name\n"
	if defined $opt{'address'} && length $opt{'address'} && !valid_address($opt{'address'});
die "j_kernel_vm: --timeout must be a positive number\n"
	if defined $opt{'timeout'} && $opt{'timeout'} !~ /\A\d+\z/;
die "j_kernel_vm: --expect must be ready, refused, aborted or rolled-back\n"
	if defined $opt{'expect'} && $opt{'expect'} !~ /\A(?:ready|refused|aborted|rolled-back)\z/;
die "j_kernel_vm: --expect needs --handoff\n"
	if defined $opt{'expect'} && !defined $opt{'handoff'};

# Scenario images named on the command line are uploaded under the remote
# dir's j-input directory and passed to scripts/j_kernel.pl by that relative
# path (j_kernel.pl runs with the remote dir as its working directory).
my $remote_input_dir = 'j-input';
my %inputs;         # basename => local absolute path
my %remote_input;   # flag => remote relative path (j-input/<name>)
for my $pair ([ '--blk-image', $opt{'blk_image'} ], [ '--handoff', $opt{'handoff'} ]) {
	my ($flag, $path) = @$pair;
	next unless defined $path && length $path;
	my ($abs, $name) = valid_input($path, $flag);
	if (exists $inputs{$name} && $inputs{$name} ne $abs) {
		die "j_kernel_vm: $flag file name $name collides with another uploaded image; rename one of them\n";
	}
	$inputs{$name} = $abs;
	$remote_input{$flag} = "$remote_input_dir/$name";
}

my $root = abs_path(getcwd());
die "j_kernel_vm: could not resolve the working directory\n" unless defined $root && length $root;
my $rd = $opt{'remote_dir'};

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
		my ($rc, $out, $err) = run_capture(20, 'ssh', '-o', 'BatchMode=yes', $opt{'host'}, "sudo -n /usr/sbin/qm config $opt{'vmid'}");
		die "j_kernel_vm: could not read VM $opt{'vmid'} from $opt{'host'}: " . ($err =~ /\S/ ? $err : "exit $rc") . "\n"
			if $rc != 0 || !length $out;
		if ($out =~ /^ipconfig0:\s*ip=([0-9.]+)\/\d+/m) {
			$address = $1;
		}
		die "j_kernel_vm: VM $opt{'vmid'} on $opt{'host'} has no static ipconfig0 address (pass --address)\n"
			unless defined $address && length $address;
		die "j_kernel_vm: resolved address is not a plain address\n" unless valid_address($address);
	}
}

my @ssh = (
	'ssh', '-o', 'BatchMode=yes', '-o', "ProxyJump=$opt{'host'}",
	'-o', 'StrictHostKeyChecking=accept-new', '-o', 'ServerAliveInterval=15',
);
my $ssh_display = join(' ', @ssh);
my $target = "$opt{'vmuser'}\@$address";

my @tar = (
	'tar', '-C', $root, '--exclude=kernel/target', '-cf', '-',
	'kernel/Cargo.toml', 'kernel/Cargo.lock', 'kernel/crates', 'services', 'scripts/j_kernel.pl',
);
my $sink_cmd = "mkdir -p $rd && tar -C $rd -xf -";
my $upload_sink = "mkdir -p $rd/$remote_input_dir && tar -C $rd/$remote_input_dir -xf -";

# Validate every flag forwarded to scripts/j_kernel.pl before it is joined
# into the remote command.
sub scenario_flags {
	my (@flags) = @_;
	for my $flag (@flags) {
		die "j_kernel_vm: refusing to pass an unsafe argument to j_kernel.pl: $flag\n"
			unless safe_flag_arg($flag);
	}
	return @flags;
}

my @timeout_flags = defined $opt{'timeout'} ? ('--timeout', scalar $opt{'timeout'}) : ();
my @blk_flags_tail = defined $remote_input{'--blk-image'} ? ($remote_input{'--blk-image'}) : ();
my @handoff_flags = ('--handoff', (defined $remote_input{'--handoff'} ? $remote_input{'--handoff'} : ()),
	(defined $opt{'expect'} ? ('--expect', $opt{'expect'}) : ()));

# Each scenario is a name and the flags it passes to scripts/j_kernel.pl.
my @scenarios;
if ($opt{'matrix'}) {
	push @scenarios, { name => 'selftest', flags => [ scenario_flags('--selftest', @timeout_flags) ] };
	push @scenarios, { name => 'run', flags => [ scenario_flags('--run', @timeout_flags) ] };
	push @scenarios, { name => 'seed-image', flags => [ scenario_flags('--seed-image', @timeout_flags) ] };
	if (defined $opt{'blk_image'}) {
		push @scenarios, { name => 'blk-image', flags => [ scenario_flags('--blk-image', @blk_flags_tail, @timeout_flags) ] };
	}
	if (defined $opt{'handoff'}) {
		push @scenarios, { name => 'handoff', flags => [ scenario_flags(@handoff_flags, @timeout_flags) ] };
	}
}
else {
	my $mode = $opt{'mode'};
	if ($mode eq 'handoff') {
		push @scenarios, { name => 'handoff', flags => [ scenario_flags(@handoff_flags, @timeout_flags) ] };
	}
	elsif ($mode eq 'blkimage') {
		push @scenarios, { name => 'blk-image', flags => [ scenario_flags('--blk-image', @blk_flags_tail, @timeout_flags) ] };
	}
	elsif ($mode eq 'seedimage') {
		push @scenarios, { name => 'seed-image', flags => [ scenario_flags('--seed-image', @timeout_flags) ] };
	}
	elsif ($mode eq 'drivers') {
		push @scenarios, { name => 'drivers', flags => [ scenario_flags('--drivers', @timeout_flags) ] };
	}
	elsif ($mode eq 'build') {
		push @scenarios, { name => 'build', flags => [ scenario_flags('--build', @timeout_flags) ] };
	}
	elsif ($mode eq 'smoke') {
		push @scenarios, { name => 'run', flags => [ scenario_flags('--run', @timeout_flags) ] };
	}
	else {
		push @scenarios, { name => 'selftest', flags => [ scenario_flags('--selftest', @timeout_flags) ] };
	}
}

# The scenario images referenced by the selected scenarios, uploaded once.
my %need;
for my $scenario (@scenarios) {
	my $flags = $scenario->{flags};
	for my $i (0 .. $#$flags) {
		next unless $flags->[$i] eq '--blk-image' || $flags->[$i] eq '--handoff';
		my $value = $flags->[$i + 1];
		next unless defined $value && $value =~ m{\A\Q$remote_input_dir\E/(.+)\z};
		$need{$1} = $inputs{$1};
	}
}
my @uploads = map { [ $need{$_}, $_ ] } sort keys %need;

sub remote_cmd_for {
	my ($dir, $flags) = @_;
	return "cd $dir && export PATH=\$HOME/.cargo/bin:\$PATH"
		. " CARGO_TARGET_DIR=\$HOME/$dir/kernel/target"
		. " && perl scripts/j_kernel.pl " . join(' ', @$flags);
}

if ($opt{'dry_run'}) {
	if ($resolve_note) { print "resolve:$resolve_note\n"; }
	if ($opt{'sync'}) {
		print "sync: tar -C '$root' --exclude=kernel/target -cf - kernel/Cargo.toml kernel/Cargo.lock kernel/crates services scripts/j_kernel.pl"
			. " | $ssh_display '$target' '$sink_cmd'\n";
	}
	for my $upload (@uploads) {
		print "upload: tar -C '" . dirname($upload->[0]) . "' -cf - '$upload->[1]'"
			. " | $ssh_display '$target' '$upload_sink'\n";
	}
	if ($opt{'matrix'}) {
		print "matrix: plan: " . join(', ', map { $_->{name} } @scenarios) . "\n";
		for my $scenario (@scenarios) {
			my $cmd = remote_cmd_for($rd, $scenario->{flags});
			print "matrix: $scenario->{name}: $ssh_display '$target' \"$cmd\"\n";
		}
	}
	else {
		my $cmd = remote_cmd_for($rd, $scenarios[0]{flags});
		print "run: $ssh_display '$target' \"$cmd\"\n";
	}
	exit 0;
}

if ($opt{'sync'}) {
	tar_pipe('sync', \@tar, $sink_cmd);
}
for my $upload (@uploads) {
	tar_pipe("upload of $upload->[1]",
		[ 'tar', '-C', dirname($upload->[0]), '-cf', '-', $upload->[1] ], $upload_sink);
}

if ($opt{'matrix'}) {
	my @results;
	for my $scenario (@scenarios) {
		my $cmd = remote_cmd_for($rd, $scenario->{flags});
		my $rc = system(@ssh, $target, $cmd);
		my $ok = $rc == 0 ? 1 : 0;
		my $code = $rc == 0 ? 0 : (($rc >> 8) || 1);
		print "matrix: $scenario->{name} " . ($ok ? 'ok' : "FAILED (exit $code)") . "\n";
		push @results, [ $scenario->{name}, $ok ];
	}
	my @failed = map { $_->[0] } grep { !$_->[1] } @results;
	my $passed = scalar(@results) - scalar(@failed);
	print "matrix: $passed/" . scalar(@results) . " scenarios passed\n";
	if (@failed) {
		print STDERR "matrix: failed: " . join(', ', @failed) . "\n";
		exit 1;
	}
	exit 0;
}

my $run_cmd = remote_cmd_for($rd, $scenarios[0]{flags});
my $run_rc = system(@ssh, $target, $run_cmd);
exit($run_rc == 0 ? 0 : ($run_rc >> 8) || 1);

# Stream a local tar archive into a remote sink over ssh, list-form: tar and
# ssh are two processes joined by a pipe, never a shell.
sub tar_pipe {
	my ($label, $tar_argv, $remote_sink) = @_;
	my $ssh_pid = open(my $ssh_fh, '|-', @ssh, $target, $remote_sink)
		or die "j_kernel_vm: could not start ssh for $label: $!\n";
	binmode($ssh_fh);
	my $tar_pid = fork();
	die "j_kernel_vm: could not fork tar: $!\n" unless defined $tar_pid;
	if ($tar_pid == 0) {
		open(STDOUT, '>&', $ssh_fh) or POSIX::_exit(127);
		exec { $tar_argv->[0] } @$tar_argv or POSIX::_exit(127);
	}
	close $ssh_fh;
	my $ssh_ok = ($? == 0);
	waitpid($tar_pid, 0);
	my $tar_ok = ($? == 0);
	die "j_kernel_vm: $label to $target failed (tar=" . ($tar_ok ? 'ok' : 'failed')
		. ", ssh=" . ($ssh_ok ? 'ok' : 'failed') . ")\n" unless $tar_ok && $ssh_ok;
}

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
  --seed-image     run scripts/j_kernel.pl --seed-image (seed/state fw_cfg boot)
  --blk-image [FILE]
                   run scripts/j_kernel.pl --blk-image; FILE is a local JSTATE1
                   state image uploaded to the VM and attached as the virtio-blk
                   state disk (without FILE j_kernel.pl builds one itself)
  --handoff FILE   run scripts/j_kernel.pl --handoff FILE; FILE is a local
                   staged slot image uploaded to the VM
  --expect OUTCOME pass --expect ready|refused|aborted|rolled-back (needs --handoff)
  --drivers        run scripts/j_kernel.pl --drivers (HAL and ring-3 proof)
  --matrix         run selftest, run and seed-image in one pass, plus blk-image
                   (when --blk-image is given) and handoff (when --handoff is
                   given), with a per-scenario summary; exits non-zero if any fails
  --timeout N      pass --timeout N to scripts/j_kernel.pl (default 60 in the VM)
  --host NAME      ssh config host for the Proxmox host (default ks5)
  --vmid N         Proxmox VM id of the test VM (default 104)
  --vmuser USER    ssh user in the VM (default jawn)
  --address ADDR   VM address; skips resolving it from `qm config` on the host
  --remote-dir D   directory on the VM to sync into (default jawnos)
  --no-sync        skip syncing the kernel workspace to the VM
  --dry-run        print the planned sync, upload and run commands without connecting
  --help           this text

The runner resolves the VM's vmbr1 address from `qm config <vmid>`
(ipconfig0), syncs kernel/Cargo.toml, kernel/Cargo.lock, kernel/crates,
services and scripts/j_kernel.pl over ssh (ProxyJump <host>), uploads any local scenario
image into <remote-dir>/j-input, then runs scripts/j_kernel.pl in the VM with
its rustup toolchain. Names, addresses and image paths are validated strictly,
every flag forwarded to j_kernel.pl is checked, and tar/ssh run list-form (no
shell interpolation).

USAGE
	exit $code;
}
