#!/usr/bin/perl
# jawnos-vfsd.pl — Linux FUSE 3 projection helper for the pooled VFS
# (docs/jawnql.md decision 25, phase-3 prep design job 00001139, phase-3
# implementation jobs 00001148, 00001170 and the FUSE session ring job
# 00001194).
#
# Read-only readiness check and mount plan for the rootless Linux FUSE 3
# projection: reports whether the dependency-free `fuse` feature session ring
# loop (`vfs_fuse::FuseSession`, `jawnos-vfsd`), /dev/fuse and the rootless
# fusermount3 helper are present, and the mount plan — the rootless
# fusermount3 mount at the VFS mount point plus the /local bind pass-through
# and the `/local` local-only rule. The helper never starts a detached process;
# `--session` execs the live FUSE session example in the foreground.
use strict;
use warnings;
use utf8;
use JSON::PP qw(encode_json);
use FindBin ();

my @FUSERMOUNT3 = ('/usr/bin/fusermount3', '/bin/fusermount3', '/usr/local/bin/fusermount3');
my $VFSD_VERSION = 2;
my $FUSE_MINOR = 31;
my $FUSE_MAX_WRITE = 1024 * 1024;

sub find_fusermount3 {
	foreach my $path (@FUSERMOUNT3) {
		return $path if -e $path;
	}
	return undef;
}

sub vfsd_check {
	my $helper = find_fusermount3();
	my $dev_fuse = -e '/dev/fuse' ? 1 : 0;
	return {
		version => $VFSD_VERSION,
		fuse_feature => 1,
		fuse_crate_dependency => 0,
		dev_fuse => $dev_fuse,
		fusermount3 => $helper,
		rootless => ($helper && $dev_fuse) ? 1 : 0,
		mount_point => '~/JawnOS',
		local_passthrough => '/local',
		session_ring => 'implemented',
		session_loop => 'vfs_fuse::FuseSession::run_loop',
		session_mount => 'vfs_fuse::mount_rootless_session',
		session_example => 'engine/crates/jawnql-chunk/examples/vfs_phase3_fuse.rs',
		fuse_protocol_major => 7,
		fuse_protocol_minor => $FUSE_MINOR,
		max_write => $FUSE_MAX_WRITE,
		status => ($helper && $dev_fuse) ? 'ready' : 'unavailable',
	};
}

sub mount_opts {
	return 'rw,nosuid,nodev,fsname=jawnos-vfs,subtype=jawnos';
}

sub fusermount3_cmd {
	my ($mount_point) = @_;
	my $helper = find_fusermount3() // 'fusermount3';
	return "$helper -o " . mount_opts() . " -- $mount_point";
}

sub local_passthrough_cmd {
	my ($mount_point, $local_dir) = @_;
	return "mount --bind $local_dir $mount_point/local";
}

my $command = shift @ARGV;
if (!defined $command || $command eq '--help' || $command eq '-h') {
	print "usage: jawnos-vfsd.pl --check | --plan | --session <mount_point> [local_dir]\n";
	print "  --check    report the rootless Linux FUSE 3 projection readiness and the FUSE session ring (JSON)\n";
	print "  --plan     print the rootless mount command, the /local pass-through and the session plan\n";
	print "  --session  exec the live FUSE session example in the foreground on a host with /dev/fuse\n";
	exit 0;
}
if ($command eq '--check') {
	print encode_json(vfsd_check()), "\n";
	exit 0;
}
if ($command eq '--plan') {
	my $c = vfsd_check();
	my $mount_point = $c->{mount_point};
	my $local_dir = $c->{local_passthrough};
	$local_dir = '/local' if $local_dir eq '/local';
	print "mount: $mount_point\n";
	print "fusermount3: ", fusermount3_cmd($mount_point), "\n";
	print "local: $c->{local_passthrough} bind pass-through\n";
	print "local_command: ", local_passthrough_cmd($mount_point, $local_dir), "\n";
	print "local_rule: /local paths stay on the host filesystem and never get a vfs_node\n";
	print "session_ring: $c->{session_ring} ($c->{session_loop})\n";
	print "session_mount: $c->{session_mount}\n";
	print "status: $c->{status} (session ring $c->{session_ring})\n";
	exit 0;
}
if ($command eq '--session') {
	my $mount_point = shift @ARGV;
	my $local_dir = shift @ARGV;
	if (!defined $mount_point || $mount_point eq '') {
		print STDERR "usage: jawnos-vfsd.pl --session <mount_point> [local_dir]\n";
		exit 2;
	}
	$local_dir = '/local' if !defined $local_dir || $local_dir eq '';
	my $c = vfsd_check();
	if (!$c->{rootless}) {
		print STDERR "rootless FUSE 3 mount unavailable: ", ($c->{fusermount3} ? "/dev/fuse is absent" : "fusermount3 not found"), "\n";
		exit 1;
	}
	my $root = $FindBin::Bin // '.';
	my $example = "$root/../engine/target/release/examples/vfs_phase3_fuse";
	if (!-x $example) {
		$example = "$root/../engine/target/debug/examples/vfs_phase3_fuse";
	}
	if (!-x $example) {
		print STDERR "vfs_phase3_fuse example is not built (cargo build --release -p jawnql-chunk --features fuse --example vfs_phase3_fuse)\n";
		exit 1;
	}
	exec($example, '--mount', $mount_point, '--local', $local_dir);
	print STDERR "exec failed: $!\n";
	exit 1;
}
print STDERR "unknown command: $command (try --help)\n";
exit 2;
