#!/usr/bin/perl
# J kernel hot reload H1/H4 runner (docs/j-kernel.md#hot-reload-h1,
# docs/j-kernel.md#hot-reload-h4):
#   --stage   build j-boot (x86_64-unknown-uefi release) via cargo (or take
#             --image PATH), compute the build id and checksum, pack the A/B
#             update slot image (128-byte JRELOAD1 descriptor + kernel image),
#             verify it and print the slot descriptor.
#   --apply   stage the update, signal the running kernel for handoff through
#             scripts/j_kernel.pl --handoff (fw_cfg opt/j/update), wait for the
#             ready marker (or the rollback/refusal) and report the new build
#             id and services; records the result for Process Monitor.
#   --verify  verify an existing slot image (size, MZ magic, checksum, build id
#             and the descriptor) and print the descriptor.
# The slot format matches kernel/crates/j-reload exactly; t/2350 checks both
# sides agree.
use strict;
use warnings;
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);

my $root = abs_path(dirname(abs_path(__FILE__)) . '/..');

my $DESCRIPTOR_SIZE = 128;
my $MAGIC = 'JRELOAD1';
my $FORMAT_VERSION = 1;
my $MAX_VERSION = 32;
my $MAX_IMAGE_BYTES = 16 * 1024 * 1024;
my $IMAGE_MAGIC = 'MZ';
my $TARGET = 'x86_64-unknown-uefi';

sub usage {
	my ($code) = @_;
	print STDERR "usage: perl scripts/j_kernel_reload.pl --stage [--slot a|b] [--version TEXT] [--image PATH] [--out PATH] [--max-bytes N] [--json]\n"
		. "       perl scripts/j_kernel_reload.pl --apply [--slot a|b] [--version TEXT] [--image PATH] [--out PATH] [--expect ready|refused|aborted|rolled-back] [--timeout N] [--record PATH] [--json]\n"
		. "       perl scripts/j_kernel_reload.pl --verify (--slot-file PATH | --out PATH) [--json]\n";
	exit $code;
}

sub fail_with {
	my ($action, $code, $message, $json) = @_;
	if ($json) {
		print JSON::PP->new->canonical(1)->encode({
			ok => JSON::PP::false, action => $action, error => $code, message => "$message",
		}), "\n";
	}
	print STDERR "j_kernel_reload: $message\n";
	exit 1;
}

sub fnv1a32 {
	my ($bytes, $basis) = @_;
	$basis = 2_166_136_261 unless defined $basis;
	use integer;
	my $hash = $basis & 0xFFFFFFFF;
	my $len = length $bytes;
	for (my $i = 0; $i < $len; $i++) {
		$hash = ($hash ^ ord(substr($bytes, $i, 1))) & 0xFFFFFFFF;
		$hash = ($hash * 16_777_619) & 0xFFFFFFFF;
	}
	no integer;
	return $hash;
}

sub build_id_parts {
	my ($image) = @_;
	my $hi = fnv1a32($image);
	my $lo = fnv1a32($image, 2_166_136_261 ^ 0x9e37_79b9);
	return ($hi, $lo);
}

sub descriptor_pack {
	my ($slot_index, $version, $image_len, $checksum, $hi, $lo) = @_;
	my $out = "\0" x $DESCRIPTOR_SIZE;
	substr($out, 0, 8, $MAGIC);
	substr($out, 8, 4, pack('V', $FORMAT_VERSION));
	substr($out, 12, 1, chr($slot_index));
	substr($out, 13, 1, chr(length $version));
	substr($out, 16, 4, pack('V', $image_len));
	substr($out, 20, 4, pack('V', $checksum));
	substr($out, 24, 8, pack('V', $lo) . pack('V', $hi));
	substr($out, 32, length $version, $version);
	substr($out, 64, 4, pack('V', fnv1a32(substr($out, 0, 64))));
	return $out;
}

# Verify a packed slot image; returns a descriptor hashref or a
# (code, message) pair on failure (check ref for which).
sub verify_slot_bytes {
	my ($bytes) = @_;
	return ('JRELOAD_BAD_SIZE', 'slot image is shorter than the 128-byte descriptor')
		if length($bytes) <= $DESCRIPTOR_SIZE;
	my $desc = substr($bytes, 0, $DESCRIPTOR_SIZE);
	my $image = substr($bytes, $DESCRIPTOR_SIZE);
	return ('JRELOAD_BAD_MAGIC', 'slot descriptor magic is not JRELOAD1')
		unless substr($desc, 0, 8) eq $MAGIC;
	my $format = unpack('V', substr($desc, 8, 4));
	return ('JRELOAD_BAD_VERSION', "descriptor format version $format is not $FORMAT_VERSION")
		unless $format == $FORMAT_VERSION;
	my $slot_index = ord(substr($desc, 12, 1));
	return ('JRELOAD_BAD_SLOT', "slot index $slot_index is not A (0) or B (1)")
		unless $slot_index == 0 || $slot_index == 1;
	my $version_len = ord(substr($desc, 13, 1));
	return ('JRELOAD_BAD_VERSION', "version length $version_len is out of range")
		unless $version_len >= 1 && $version_len <= $MAX_VERSION;
	my $image_len = unpack('V', substr($desc, 16, 4));
	return ('JRELOAD_BAD_SIZE', "descriptor image length $image_len is out of range")
		unless $image_len >= 1 && $image_len <= $MAX_IMAGE_BYTES;
	my $checksum = unpack('V', substr($desc, 20, 4));
	my $stored_lo = unpack('V', substr($desc, 24, 4));
	my $stored_hi = unpack('V', substr($desc, 28, 4));
	my $stored_crc = unpack('V', substr($desc, 64, 4));
	return ('JRELOAD_BAD_CHECKSUM', 'descriptor checksum does not match')
		unless $stored_crc == fnv1a32(substr($desc, 0, 64));
	my $version = substr($desc, 32, $version_len);
	return ('JRELOAD_BAD_VERSION_TEXT', 'version text is not printable ASCII')
		unless $version =~ /\A[\x20-\x7e]+\z/;
	return ('JRELOAD_BAD_SIZE', 'slot image length ' . length($image) . " does not match descriptor $image_len")
		unless length($image) == $image_len;
	return ('JRELOAD_BAD_MAGIC', 'kernel image does not start with MZ')
		unless substr($image, 0, 2) eq $IMAGE_MAGIC;
	return ('JRELOAD_BAD_CHECKSUM', 'image checksum does not match')
		unless fnv1a32($image) == $checksum;
	my ($hi, $lo) = build_id_parts($image);
	return ('JRELOAD_BAD_BUILD_ID', 'image build id does not match')
		unless $hi == $stored_hi && $lo == $stored_lo;
	return {
		magic => $MAGIC, format_version => $FORMAT_VERSION,
		slot => ($slot_index == 0 ? 'a' : 'b'), slot_index => $slot_index,
		version => $version, image_len => $image_len,
		checksum => sprintf('%08x', $checksum),
		build_id => sprintf('%08x%08x', $hi, $lo),
		descriptor_bytes => $DESCRIPTOR_SIZE, slot_bytes => length($bytes),
	};
}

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

sub build_j_boot_efi {
	my $cargo = $ENV{'CARGO'} || find_tool('cargo', "$ENV{'HOME'}/.cargo/bin");
	die "j_kernel_reload: no cargo toolchain (set CARGO or install rustup)\n" unless length $cargo;
	local $ENV{'CARGO_BUILD_JOBS'} = $ENV{'CARGO_BUILD_JOBS'} // 2;
	my ($rc, $out, $err) = run_capture(300,
		$cargo, 'build', '--offline', '--manifest-path', "$root/kernel/Cargo.toml",
		'-p', 'j-boot', '--target', $TARGET, '--release');
	if ($rc) {
		print STDERR $out . $err;
		die "j_kernel_reload: cargo build failed for $TARGET\n";
	}
	my $target_dir = (defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'})
		? $ENV{'CARGO_TARGET_DIR'} : "$root/kernel/target";
	my $efi = "$target_dir/$TARGET/release/j-boot.efi";
	die "j_kernel_reload: no $efi (is $TARGET installed? rustup target add $TARGET)\n" unless -f $efi;
	return $efi;
}

sub read_binary {
	my ($path) = @_;
	open my $fh, '<:raw', $path or die "j_kernel_reload: cannot read $path: $!\n";
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return defined $bytes ? $bytes : '';
}

sub write_binary {
	my ($path, $bytes) = @_;
	my $dir = dirname($path);
	make_path($dir) if length $dir && !-d $dir;
	open my $fh, '>:raw', $path or die "j_kernel_reload: cannot write $path: $!\n";
	print {$fh} $bytes;
	close $fh;
}

my %opt = (slot => 'a', json => 0, max_bytes => $MAX_IMAGE_BYTES, expect => 'ready', timeout => 40, record => '');
my ($action);
while (my $arg = shift @ARGV) {
	if ($arg eq '--stage') { $action = 'stage'; }
	elsif ($arg eq '--apply') { $action = 'apply'; }
	elsif ($arg eq '--verify') { $action = 'verify'; }
	elsif ($arg eq '--slot' || $arg eq '--version' || $arg eq '--image' || $arg eq '--out'
		|| $arg eq '--slot-file' || $arg eq '--max-bytes' || $arg eq '--expect'
		|| $arg eq '--timeout' || $arg eq '--record') {
		my $value = shift @ARGV;
		usage(2) unless defined $value;
		$opt{substr($arg, 2)} = $value;
	}
	elsif ($arg eq '--json') { $opt{json} = 1; }
	elsif ($arg eq '--help' || $arg eq '-h') { usage(0); }
	else {
		print STDERR "j_kernel_reload: unknown argument '$arg'\n";
		usage(2);
	}
}
usage(2) unless defined $action;
my $json = $opt{json};

if ($action eq 'verify') {
	my $path = defined $opt{'slot-file'} && length $opt{'slot-file'} ? $opt{'slot-file'} : ($opt{'out'} // '');
	usage(2) unless length $path;
	open my $fh, '<:raw', $path or fail_with('verify', 'JRELOAD_IO', "cannot read $path: $!", $json);
	local $/;
	my $bytes = <$fh>;
	close $fh;
	$bytes = '' unless defined $bytes;
	my @verified = verify_slot_bytes($bytes);
	fail_with('verify', $verified[0], $verified[1], $json) unless ref $verified[0] eq 'HASH';
	my $result = $verified[0];
	$result->{ok} = JSON::PP::true;
	$result->{action} = 'verify';
	$result->{verified} = JSON::PP::true;
	$result->{slot_file} = $path;
	if ($json) { print JSON::PP->new->canonical(1)->encode($result), "\n"; }
	else {
		print "j_kernel_reload: verified $path slot=$result->{'slot'} version=$result->{'version'} build_id=$result->{'build_id'} checksum=$result->{'checksum'} image_bytes=$result->{'image_len'}\n";
	}
	exit 0;
}

# --stage / --apply
my $apply = ($action eq 'apply') ? 1 : 0;
my $expect = $opt{'expect'} // 'ready';
my $timeout = $opt{'timeout'} // 40;
fail_with($action, 'JRELOAD_BAD_EXPECT', "expect '$expect' is not ready, refused, aborted or rolled-back", $json)
	if $apply && $expect !~ /\A(?:ready|refused|aborted|rolled-back)\z/;
fail_with($action, 'JRELOAD_BAD_TIMEOUT', "timeout '$timeout' is not 1..300 seconds", $json)
	if $apply && !($timeout =~ /\A\d+\z/ && $timeout >= 1 && $timeout <= 300);
my $max_bytes = defined $opt{'max-bytes'} ? $opt{'max-bytes'} : $MAX_IMAGE_BYTES;
fail_with('stage', 'JRELOAD_TOO_LARGE', "max-bytes '$max_bytes' is not a positive integer", $json)
	unless $max_bytes =~ /\A\d+\z/ && $max_bytes > 0;
my $slot_name = lc($opt{'slot'} // 'a');
fail_with('stage', 'JRELOAD_BAD_SLOT', "slot '$slot_name' is not a or b", $json)
	unless $slot_name eq 'a' || $slot_name eq 'b';
my $slot_index = $slot_name eq 'a' ? 0 : 1;
my $version = $opt{'version'};
unless (defined $version && length $version) {
	my $version_file = "$root/VERSION";
	$version = (-f $version_file) ? read_binary($version_file) : '0.1.0';
	$version =~ s/\s+//g;
	$version = '0.1.0' unless length $version;
}
unless (length($version) >= 1 && length($version) <= $MAX_VERSION && $version =~ /\A[\x20-\x7e]+\z/) {
	fail_with('stage', 'JRELOAD_BAD_VERSION_TEXT', 'version text must be 1..32 printable ASCII characters', $json);
}
my ($image_path, $built_efi);
if (defined $opt{'image'} && length $opt{'image'}) {
	$image_path = $opt{'image'};
}
else {
	$built_efi = eval { build_j_boot_efi() };
	unless (defined $built_efi) {
		my $error = $@ || "cargo build failed\n";
		$error =~ s/\s+$//;
		fail_with('stage', 'JRELOAD_BUILD_FAILED', $error, $json);
	}
	$image_path = $built_efi;
}
my $image = eval { read_binary($image_path) };
unless (defined $image && length $image) {
	my $error = $@ || "image $image_path is empty\n";
	$error =~ s/\s+$//;
	fail_with('stage', 'JRELOAD_BAD_IMAGE', $error, $json);
}
fail_with('stage', 'JRELOAD_TOO_LARGE', "image is " . length($image) . " bytes, over the $max_bytes byte limit", $json)
	if length($image) > $max_bytes;
fail_with('stage', 'JRELOAD_BAD_MAGIC', 'kernel image does not start with MZ', $json)
	unless length($image) >= 2 && substr($image, 0, 2) eq $IMAGE_MAGIC;
my $checksum = fnv1a32($image);
my ($hi, $lo) = build_id_parts($image);
my $descriptor = descriptor_pack($slot_index, $version, length($image), $checksum, $hi, $lo);
my $slot_bytes = $descriptor . $image;
my @checked = verify_slot_bytes($slot_bytes);
fail_with('stage', $checked[0], $checked[1], $json) unless ref $checked[0] eq 'HASH';
my $out = $opt{'out'};
if (!defined $out || !length $out) {
	$out = $apply
		? "$root/kernel/target/j-reload-slot-$slot_name.slot"
		: "$root/.shots/j-reload/slot-$slot_name.jslot";
}
fail_with($action, 'JRELOAD_BAD_PATH', 'slot path is not allowed', $json)
	if length($out) > 512 || $out !~ /\A[A-Za-z0-9._\/-]+\z/ || $out =~ /(?:^|\/)\.\.(?:\/|$)/;
write_binary($out, $slot_bytes);
my $written = read_binary($out);
my @rechecked = verify_slot_bytes($written);
fail_with($action, $rechecked[0], $rechecked[1], $json) unless ref $rechecked[0] eq 'HASH';
my $result = $rechecked[0];
$result->{ok} = JSON::PP::true;
$result->{action} = $apply ? 'apply' : 'stage';
$result->{staged} = JSON::PP::true;
$result->{slot_file} = $out;
$result->{image_source} = $built_efi ? 'cargo:j-boot' : $image_path;
$result->{image_file} = $image_path;
if ($apply) {
	my $record_path = $opt{'record'};
	$record_path = $ENV{'JAWNOS_KERNEL_RELOAD_RECORD'} || '' unless length $record_path;
	$record_path = "$root/kernel/target/kernel-reload.json" unless length $record_path;
	fail_with('apply', 'JRELOAD_BAD_PATH', 'record path is not allowed', $json)
		if length($record_path) > 512 || $record_path !~ /\A[A-Za-z0-9._\/-]+\z/ || $record_path =~ /(?:^|\/)\.\.(?:\/|$)/;
	my ($rc, $stdout, $stderr) = run_capture($timeout + 20,
		$^X, "$root/scripts/j_kernel.pl", '--handoff', $out, '--expect', $expect, '--timeout', $timeout);
	my $combined = $stdout . $stderr;
	my ($warm_build) = $combined =~ /^J: warm boot build ([0-9a-f]{16})$/m;
	my ($refused_code) = $combined =~ /^J: handoff refused (\S+)$/m;
	my ($svc_a_re, $svc_a_rs) = $combined =~ /^J: services reconnected=(\d+) restarted=(\d+)$/m;
	my ($svc_w_re, $svc_w_rs) = $combined =~ /^J: warm services reconnected=([0-9a-f]{16}) restarted=([0-9a-f]{16})$/m;
	my $observed = 'failed';
	if ($combined =~ /^J: warm ready$/m && $combined =~ /^J: swap ok$/m && $combined =~ /^J: handoff ok$/m) {
		$observed = 'ready';
	}
	elsif ($combined =~ /^J: swap rolled back$/m) {
		$observed = 'rolled-back';
	}
	elsif (defined $refused_code) {
		$observed = 'refused';
	}
	my $ok = ($rc == 0 && $observed eq $expect) ? 1 : 0;
	my $services_reconnected = defined $svc_a_re ? $svc_a_re + 0 : (defined $svc_w_re ? hex($svc_w_re) : 0);
	my $services_restarted = defined $svc_a_rs ? $svc_a_rs + 0 : (defined $svc_w_rs ? hex($svc_w_rs) : 0);
	my %record = (
		at => int(time() * 1000),
		build_id => $result->{'build_id'},
		version => $result->{'version'},
		slot => $result->{'slot'},
		result => $observed,
		expected => $expect,
		refusal => defined $refused_code ? $refused_code : '',
		warm_build_id => defined $warm_build ? $warm_build : '',
		services_reconnected => $services_reconnected,
		services_restarted => $services_restarted,
	);
	eval { write_binary($record_path, JSON::PP->new->canonical(1)->encode(\%record)) };
	$result->{ok} = $ok ? JSON::PP::true : JSON::PP::false;
	$result->{expected} = $expect;
	$result->{observed} = $observed;
	$result->{warm_build_id} = defined $warm_build ? $warm_build : '';
	$result->{refusal} = defined $refused_code ? $refused_code : '';
	$result->{services} = { reconnected => $services_reconnected, restarted => $services_restarted };
	$result->{record} = $record_path;
	$result->{kernel_exit} = $rc;
	if ($json) {
		print JSON::PP->new->canonical(1)->encode($result), "\n";
	}
	elsif ($ok) {
		print "j_kernel_reload: applied $out build_id=$result->{'build_id'} result=$observed warm_build=$result->{'warm_build_id'} services=reconnected:$services_reconnected,restarted:$services_restarted record=$record_path\n";
	}
	else {
		print STDERR "j_kernel_reload: apply expected $expect but observed $observed (build_id=$result->{'build_id'} exit=$rc)\n";
	}
	exit($ok ? 0 : 1);
}
if ($json) { print JSON::PP->new->canonical(1)->encode($result), "\n"; }
else {
	print "j_kernel_reload: staged $out slot=$result->{'slot'} version=$result->{'version'} build_id=$result->{'build_id'} checksum=$result->{'checksum'} image_bytes=$result->{'image_len'} slot_bytes=$result->{'slot_bytes'} from=$result->{'image_source'}\n";
}
exit 0;
