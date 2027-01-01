#!/usr/bin/perl
# J kernel runner: build the x86_64 UEFI image and boot it under OVMF/QEMU
# with -serial stdio, capturing the COM1 console. See docs/j-kernel.md.
#   --run       slice-0 smoke: banner ("J: boot") and first timer tick
#   --selftest  slice-1 self-tests: wait for "J: selftest done" and fail on a FAIL
#   --seed-image slice-2 storage: build seed/state images, pass them with QEMU
#               fw_cfg (opt/j/seed, opt/j/state) and wait for "J: storage done"
#   --blk-image [FILE] slice-2 storage: attach a JSTATE1 state image on a
#               legacy virtio-blk-pci disk and wait for "J: virtio-blk done ok";
#               FILE (a local JSTATE1 image) is used when given, else the
#               runner builds a 64-block state image itself.
#   --handoff FILE [--expect ready|refused|aborted]  H2 warm handoff: boot J
#               with a staged slot image on fw_cfg (opt/j/update) and require
#               kernel B's warm ready, a refusal, or the watchdog abort.
#   --drivers   slice-3 HAL proof: two legacy virtio-blk-pci disks registered
#               in the j-drivers HAL and wait for "J: drivers done ok"
#   --net       slice-4 network service: one legacy virtio-net-pci device on a
#               user-mode NIC and wait for "J: net ring3 ok"
#   --build     build only
# Exit 0 when the requested boot contract holds.
use strict;
use warnings;
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IO::Select;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

my $root = abs_path(dirname(abs_path(__FILE__)) . '/..');
my $manifest = "$root/kernel/Cargo.toml";
my $target = 'x86_64-unknown-uefi';
my $mode = 'smoke';
my $timeout = 10;
my $expect = 'ready';
my $handoff_file = '';
my $blk_file = '';

sub usage {
	my ($code) = @_;
	print STDERR "usage: perl scripts/j_kernel.pl [--build] [--run] [--selftest] [--seed-image] [--blk-image [FILE]] [--handoff FILE [--expect ready|refused|aborted]] [--drivers] [--net] [--timeout SECONDS]\n";
	exit $code;
}

sub find_tool {
	my ($name, @extra) = @_;
	my @dirs = split /:/, ($ENV{'PATH'} || '');
	push @dirs, @extra;
	for my $dir (@dirs) {
		next unless length $dir;
		my $path = "$dir/$name";
		return $path if -x $path;
	}
	return '';
}

# Run a command, capture stdout and stderr, kill it at the limit.
sub run_capture {
	my ($limit, @command) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, @command);
	close $in;
	$out->blocking(0);
	$err->blocking(0);
	my $selector = IO::Select->new($out, $err);
	my ($stdout, $stderr) = ('', '');
	my $deadline = time() + $limit;
	while ($selector->count && time() < $deadline) {
		for my $fh ($selector->can_read(0.1)) {
			my $chunk;
			my $read = sysread($fh, $chunk, 8192);
			if (defined $read && $read > 0) {
				if (fileno($fh) == fileno($out)) { $stdout .= $chunk; }
				else { $stderr .= $chunk; }
			}
			else { $selector->remove($fh); }
		}
	}
	kill 'TERM', $pid if $selector->count;
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# Build the FAT image (mkfs.vfat + mtools) or expose the directory with vvfat.
sub boot_drive {
	my ($tmp, $efi) = @_;
	make_path("$tmp/EFI/BOOT");
	copy($efi, "$tmp/EFI/BOOT/BOOTX64.EFI") or die "j_kernel: copy efi: $!\n";
	my $mkfs = find_tool('mkfs.vfat', '/usr/sbin', '/sbin');
	my $mmd = find_tool('mmd', '/usr/bin');
	my $mcopy = find_tool('mcopy', '/usr/bin');
	if (length $mkfs && length $mmd && length $mcopy) {
		my $image = "$tmp/j-fat.img";
		for my $cmd (
			[ $mkfs, '-C', $image, '65536' ],
			[ $mmd, '-i', $image, '::/EFI', '::/EFI/BOOT' ],
			[ $mcopy, '-i', $image, "$tmp/EFI/BOOT/BOOTX64.EFI", '::/EFI/BOOT/BOOTX64.EFI' ],
		) {
			my ($code, $out, $err) = run_capture(30, @{$cmd});
			die "j_kernel: $cmd->[0] failed: $out$err\n" if $code;
		}
		return "format=raw,file=$image";
	}
	return "format=raw,file=fat:rw:$tmp";
}

# FNV-1a 32-bit checksum used by JSEEDIMG and JSTATE1.
sub fnv1a32 {
	my ($data) = @_;
	my $hash = 0x811c9dc5;
	for my $byte (unpack 'C*', $data) {
		$hash = (($hash ^ $byte) * 0x01000193) & 0xFFFFFFFF;
	}
	return $hash;
}

sub le32 { return pack 'V', ($_[0] & 0xFFFFFFFF); }
sub le64 { return pack 'V2', ($_[0] & 0xFFFFFFFF), (($_[0] >> 32) & 0xFFFFFFFF); }

# Build a JSEEDIMG v1 image (see kernel/crates/j-fs): block 0 superblock, block
# 1.. directory entries (64 bytes each), file data from data_start.
sub build_seed_image {
	my ($files) = @_;
	my $block = 512;
	my $dir_blocks = int((scalar(@$files) + 7) / 8);
	$dir_blocks = 1 if $dir_blocks < 1;
	my $data_start = 1 + $dir_blocks;
	my @blocks = map { int((length($_->[1]) + $block - 1) / $block) } @$files;
	my $total = $data_start;
	$total += $_ for @blocks;
	my $image = "\0" x ($total * $block);
	substr($image, 0, 8) = 'JSEEDIMG';
	substr($image, 8, 4) = le32(1);
	substr($image, 12, 4) = le32($block);
	substr($image, 16, 4) = le32(scalar(@$files));
	substr($image, 20, 4) = le32($dir_blocks);
	substr($image, 24, 4) = le32($data_start);
	my $cursor = $data_start;
	for my $i (0 .. $#$files) {
		my ($name, $data) = @{ $files->[$i] };
		my $entry = $block + $i * 64;
		substr($image, $entry, length($name)) = $name;
		substr($image, $entry + 32, 4) = le32($cursor);
		substr($image, $entry + 36, 4) = le32(length($data));
		substr($image, $entry + 40, 4) = le32(fnv1a32($data));
		substr($image, $cursor * $block, length($data)) = $data;
		$cursor += $blocks[$i];
	}
	return $image;
}

# Build a JSTATE1 state-partition image (see kernel/crates/j-state): block 0
# superblock committing one record, block 1 the record, the rest zero.
sub build_state_image {
	my ($blocks, $payload) = @_;
	my $image = "\0" x ($blocks * 512);
	my $record = "\0" x 512;
	substr($record, 0, 4) = 'JREC';
	substr($record, 4, 1) = chr(1);
	substr($record, 8, 8) = le64(1);
	substr($record, 16, 4) = le32(1);
	substr($record, 20, 4) = le32(length($payload));
	substr($record, 24, 4) = le32(fnv1a32($payload));
	substr($record, 28, 4) = le32(fnv1a32(substr($record, 0, 28)));
	substr($record, 32, length($payload)) = $payload;
	substr($image, 512, 512) = $record;
	my $super = "\0" x 512;
	substr($super, 0, 8) = "JSTATE1\0";
	substr($super, 8, 4) = le32(1);
	substr($super, 12, 4) = le32(512);
	substr($super, 16, 8) = le64(1);
	substr($super, 24, 8) = le64(1);
	substr($super, 32, 8) = le64(1);
	substr($super, 40, 4) = le32(fnv1a32(substr($super, 0, 40)));
	substr($image, 0, 512) = $super;
	return $image;
}

# Boot the image under OVMF/QEMU and return the serial output.
sub boot_qemu {
	my ($qemu, $ovmf, $efi, $limit, $mode, $extra) = @_;
	my $tmp = tempdir(CLEANUP => 1);
	my $drive = boot_drive($tmp, $efi);
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err,
		$qemu, '-m', '128M', '-smp', '2', '-bios', $ovmf, '-drive', $drive,
		@{ $extra || [] },
		'-display', 'none', '-serial', 'stdio', '-no-reboot', '-no-shutdown');
	close $in;
	$out->blocking(0);
	$err->blocking(0);
	my $selector = IO::Select->new($out, $err);
	my $buffer = '';
	my $deadline = time() + $limit;
	while ($selector->count && time() < $deadline) {
		for my $fh ($selector->can_read(0.2)) {
			my $chunk;
			my $read = sysread($fh, $chunk, 8192);
			if (defined $read && $read > 0) { $chunk =~ s/\r//g; $buffer .= $chunk; }
			else { $selector->remove($fh); }
		}
		if (($mode // 'smoke') eq 'selftest') {
			last if $buffer =~ /J: selftest done/;
		}
		elsif (($mode // 'smoke') eq 'seedimage') {
			last if $buffer =~ /J: storage done ok/ || $buffer =~ /J: storage boot FAIL/;
		}
		elsif (($mode // 'smoke') eq 'blkimage') {
			last if $buffer =~ /J: virtio-blk done ok/ || $buffer =~ /J: virtio-blk FAIL/;
		}
		elsif (($mode // 'smoke') eq 'drivers') {
			last if $buffer =~ /J: drivers ring3 ok/ || $buffer =~ /J: drivers FAIL/;
		}
		elsif (($mode // 'smoke') eq 'net') {
			last if $buffer =~ /J: net ring3 ok/ || $buffer =~ /J: net FAIL/;
		}
		elsif (($mode // 'smoke') eq 'handoff') {
			last if $buffer =~ /^J: ready$/m;
		}
		else {
			last if $buffer =~ /J: boot/ && $buffer =~ /J: tick\s+1\b/;
		}
	}
	kill 'TERM', $pid if $pid > 0;
	waitpid($pid, 0);
	$buffer =~ s/\r//g;
	$buffer =~ s/\e\[[0-9;?]*[A-Za-z]//g;
	return $buffer;
}

# Validate a staged image path (--handoff, --blk-image FILE): a readable
# regular file whose path is a strict allowlist (no control/whitespace/comma/
# shell characters, no '..' traversal). Returns the absolute path.
sub handoff_path {
	my ($path, $flag) = @_;
	my $name = (defined $flag && length $flag) ? $flag : '--handoff';
	die "j_kernel: $name needs a slot image path\n" unless length $path;
	die "j_kernel: $name path is not allowed\n"
		if length $path > 512 || $path !~ /\A[A-Za-z0-9._\/-]+\z/ || $path =~ /(?:^|\/)\.\.(?:\/|$)/;
	die "j_kernel: $name file not found: $path\n" unless -f $path && -r _;
	return abs_path($path);
}

while (my $arg = shift @ARGV) {
	if ($arg eq '--build') { $mode = 'build'; }
	elsif ($arg eq '--run' || $arg eq '--smoke') { $mode = 'smoke'; }
	elsif ($arg eq '--selftest') { $mode = 'selftest'; }
	elsif ($arg eq '--seed-image') { $mode = 'seedimage'; }
	elsif ($arg eq '--blk-image') {
		$mode = 'blkimage';
		if (@ARGV && $ARGV[0] !~ /\A-/) {
			$blk_file = shift @ARGV;
		}
	}
	elsif ($arg eq '--drivers') { $mode = 'drivers'; }
	elsif ($arg eq '--net') { $mode = 'net'; }
	elsif ($arg eq '--handoff') {
		$mode = 'handoff';
		$handoff_file = shift @ARGV;
		$handoff_file = '' unless defined $handoff_file;
	}
	elsif ($arg eq '--expect') {
		$expect = shift @ARGV;
		$expect = '' unless defined $expect;
	}
	elsif ($arg eq '--timeout') {
		my $value = shift @ARGV;
		$timeout = (defined $value && $value =~ /\A\d+\z/) ? int($value) : 10;
	}
	elsif ($arg eq '--help' || $arg eq '-h') { usage(0); }
	else {
		print STDERR "j_kernel: unknown argument '$arg'\n";
		usage(2);
	}
}

my $cargo = $ENV{'CARGO'} || find_tool('cargo', "$ENV{'HOME'}/.cargo/bin");
die "j_kernel: no cargo toolchain (set CARGO or install rustup)\n" unless length $cargo;

local $ENV{'CARGO_BUILD_JOBS'} = $ENV{'CARGO_BUILD_JOBS'} // 2;
my ($build_rc, $build_out, $build_err) = run_capture(180,
	$cargo, 'build', '--offline', '--manifest-path', $manifest,
	'-p', 'j-boot', '--target', $target, '--release');
if ($build_rc) {
	print STDERR $build_out . $build_err;
	die "j_kernel: cargo build failed for $target\n";
}
my $target_dir = (defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'})
	? $ENV{'CARGO_TARGET_DIR'} : "$root/kernel/target";
my $efi = "$target_dir/$target/release/j-boot.efi";
if (!-f $efi) {
	print STDERR $build_out . $build_err;
	die "j_kernel: no $efi (is the $target std installed? rustup target add $target)\n";
}
print "j_kernel: built $efi\n";
exit 0 if $mode eq 'build';

my $qemu = $ENV{'QEMU'} || find_tool('qemu-system-x86_64', '/usr/bin');
die "j_kernel: qemu-system-x86_64 not found (set QEMU)\n" unless length $qemu;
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
die "j_kernel: OVMF firmware not found (set OVMF)\n" unless length $ovmf;

my @extra;
my $image_dir;
if ($mode eq 'seedimage') {
	$image_dir = tempdir(CLEANUP => 1);
	my $seed = build_seed_image([
		[ 'kernel', 'J kernel seed payload' ],
		[ 'boot.cfg', "console=com1\n" ],
	]);
	my $state = build_state_image(64, 'seed boot record');
	for my $pair ([ 'seed.img', $seed ], [ 'state.img', $state ]) {
		open my $fh, '>:raw', "$image_dir/$pair->[0]" or die "j_kernel: write $pair->[0]: $!\n";
		print $fh $pair->[1];
		close $fh;
	}
	push @extra,
		'-fw_cfg', "name=opt/j/seed,file=$image_dir/seed.img",
		'-fw_cfg', "name=opt/j/state,file=$image_dir/state.img";
}
if ($mode eq 'handoff') {
	die "j_kernel: --expect must be ready, refused, aborted or rolled-back\n"
		unless $expect =~ /\A(?:ready|refused|aborted|rolled-back)\z/;
	my $slot = handoff_path($handoff_file);
	push @extra, '-fw_cfg', "name=opt/j/update,file=$slot";
}

if ($mode eq 'blkimage') {
	if (length $blk_file) {
		my $state = handoff_path($blk_file, '--blk-image');
		push @extra,
			'-drive', "file=$state,format=raw,if=none,id=jstate",
			'-device', 'virtio-blk-pci,drive=jstate,disable-modern=on';
	}
	else {
		$image_dir = tempdir(CLEANUP => 1);
		my $state = build_state_image(64, 'seed boot record');
		open my $fh, '>:raw', "$image_dir/state.img" or die "j_kernel: write state.img: $!\n";
		print $fh $state;
		close $fh;
		push @extra,
			'-drive', "file=$image_dir/state.img,format=raw,if=none,id=jstate",
			'-device', 'virtio-blk-pci,drive=jstate,disable-modern=on';
	}
}

if ($mode eq 'drivers') {
	$image_dir = tempdir(CLEANUP => 1);
	my $state = build_state_image(64, 'seed boot record');
	my $other = "\0" x (8 * 512);
	for my $pair ([ 'state.img', $state ], [ 'other.img', $other ]) {
		open my $fh, '>:raw', "$image_dir/$pair->[0]" or die "j_kernel: write $pair->[0]: $!\n";
		print $fh $pair->[1];
		close $fh;
	}
	push @extra,
		'-fw_cfg', 'name=opt/j/fast,string=1',
		'-drive', "file=$image_dir/state.img,format=raw,if=none,id=jstate",
		'-device', 'virtio-blk-pci,drive=jstate,disable-modern=on',
		'-drive', "file=$image_dir/other.img,format=raw,if=none,id=jother",
		'-device', 'virtio-blk-pci,drive=jother,disable-modern=on';
}

if ($mode eq 'net') {
	push @extra,
		'-fw_cfg', 'name=opt/j/fast,string=1',
		'-netdev', 'user,id=jn0',
		'-device', 'virtio-net-pci,netdev=jn0,disable-modern=on';
}

my $output = boot_qemu($qemu, $ovmf, $efi, $timeout, $mode, \@extra);
print $output;
print "\n" if length($output) && $output !~ /\n\z/;
if ($mode eq 'drivers') {
	my $ok = ($output =~ /^J: drivers done ok$/m && $output =~ /^J: drivers ring3 ok$/m && $output !~ /^J: drivers FAIL/m) ? 1 : 0;
	if ($ok) {
		print "j_kernel: drivers HAL proof ok\n";
		exit 0;
	}
	print STDERR "j_kernel: drivers HAL proof failed\n";
	exit 1;
}
if ($mode eq 'net') {
	my $ok = ($output =~ /^J: net done ok$/m && $output =~ /^J: net ring3 ok$/m && $output !~ /^J: net FAIL/m) ? 1 : 0;
	if ($ok) {
		print "j_kernel: net service proof ok\n";
		exit 0;
	}
	print STDERR "j_kernel: net service proof failed\n";
	exit 1;
}
if ($mode eq 'blkimage') {
	my $ok = ($output =~ /^J: virtio-blk done ok$/m && $output !~ /^J: virtio-blk FAIL/m) ? 1 : 0;
	if ($ok) {
		print "j_kernel: virtio-blk state disk boot ok\n";
		exit 0;
	}
	print STDERR "j_kernel: virtio-blk state disk boot failed\n";
	exit 1;
}
if ($mode eq 'seedimage') {
	my $ok = ($output =~ /^J: storage done ok$/m
		&& $output =~ /^J: storage seed mount files=2$/m
		&& $output =~ /^J: storage powercut replayed=2 discarded=\d+$/m
		&& $output !~ /^J: storage boot FAIL/m) ? 1 : 0;
	if ($ok) {
		print "j_kernel: seed-image storage boot ok\n";
		exit 0;
	}
	print STDERR "j_kernel: seed-image storage boot failed\n";
	exit 1;
}
if ($mode eq 'handoff') {
	my $ready = $output =~ /^J: ready$/m ? 1 : 0;
	my %ok = (
		ready => ($output =~ /^J: warm ready$/m
			&& $output =~ /^J: warm boot build [0-9a-f]{16}$/m
			&& $output =~ /^J: handoff ok$/m
			&& $output =~ /^J: swap ok$/m
			&& $output !~ /^J: handoff (?:refused|aborted)/m) ? 1 : 0,
		refused => ($output =~ /^J: handoff refused \S+$/m
			&& $output !~ /^J: warm /m) ? 1 : 0,
		aborted => ($output =~ /^J: handoff aborted/m
			&& $output =~ /^J: warm stalled$/m
			&& $output !~ /^J: warm ready$/m) ? 1 : 0,
		'rolled-back' => ($output =~ /^J: handoff aborted/m
			&& $output =~ /^J: swap rolled back$/m
			&& $output =~ /^J: ready$/m
			&& $output !~ /^J: warm ready$/m
			&& $output !~ /^J: swap ok$/m) ? 1 : 0,
	);
	if ($ready && $ok{$expect}) {
		print "j_kernel: handoff $expect ok\n";
		exit 0;
	}
	print STDERR "j_kernel: handoff $expect failed (ready=" . ($ready ? 'yes' : 'no') . ")\n";
	exit 1;
}
if ($mode eq 'selftest') {
	my $done = $output =~ /J: selftest done/ ? 1 : 0;
	my $failed = () = $output =~ /^J: selftest \S+ FAIL/gm;
	if ($done && !$failed) {
		print "j_kernel: selftest ok (J: selftest done)\n";
		exit 0;
	}
	print STDERR "j_kernel: selftest failed (done=" . ($done ? 'yes' : 'no')
		. ", failed=$failed)\n";
	exit 1;
}
my $booted = $output =~ /J: boot/ ? 1 : 0;
my $ticked = $output =~ /J: tick\s+1\b/ ? 1 : 0;
if ($booted && $ticked) {
	print "j_kernel: boot ok (J: boot and J: tick 1 on COM1)\n";
	exit 0;
}
print STDERR "j_kernel: boot failed (banner=" . ($booted ? 'yes' : 'no')
	. ", tick=" . ($ticked ? 'yes' : 'no') . ")\n";
exit 1;
