#!/usr/bin/perl
# J kernel runner: build the x86_64 UEFI image and boot it under OVMF/QEMU
# with -serial stdio, capturing the COM1 console. See docs/j-kernel.md.
#   --run       slice-0 smoke: banner ("J: boot") and first timer tick
#   --selftest  slice-1 self-tests: wait for "J: selftest done" and fail on a FAIL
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

sub usage {
	my ($code) = @_;
	print STDERR "usage: perl scripts/j_kernel.pl [--build] [--run] [--selftest] [--timeout SECONDS]\n";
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

# Boot the image under OVMF/QEMU and return the serial output.
sub boot_qemu {
	my ($qemu, $ovmf, $efi, $limit, $mode) = @_;
	my $tmp = tempdir(CLEANUP => 1);
	my $drive = boot_drive($tmp, $efi);
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err,
		$qemu, '-m', '128M', '-smp', '2', '-bios', $ovmf, '-drive', $drive,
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
			if (defined $read && $read > 0) { $buffer .= $chunk; }
			else { $selector->remove($fh); }
		}
		if (($mode // 'smoke') eq 'selftest') {
			last if $buffer =~ /J: selftest done/;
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

while (my $arg = shift @ARGV) {
	if ($arg eq '--build') { $mode = 'build'; }
	elsif ($arg eq '--run' || $arg eq '--smoke') { $mode = 'smoke'; }
	elsif ($arg eq '--selftest') { $mode = 'selftest'; }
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

my $output = boot_qemu($qemu, $ovmf, $efi, $timeout, $mode);
print $output;
print "\n" if length($output) && $output !~ /\n\z/;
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
