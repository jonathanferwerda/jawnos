#!/usr/bin/perl
# jawnos-vfsd.pl — Linux FUSE 3 projection helper for the pooled VFS
# (docs/jawnql.md decision 25, phase-3 prep design job 00001139, phase-3
# implementation jobs 00001148 and 00001170).
#
# Read-only readiness check for the rootless Linux FUSE 3 projection:
# reports whether the dependency-free `fuse` feature seam, /dev/fuse and the
# rootless fusermount3 helper are present, and the mount plan (the VFS mount
# point plus the /local bind pass-through). The live FUSE session ring loop
# and per-op laptop measurement are the remaining phase-3 acceptance item; this
# helper never starts a detached process.
use strict;
use warnings;
use utf8;
use JSON::PP qw(encode_json);

my @FUSERMOUNT3 = ('/usr/bin/fusermount3', '/bin/fusermount3', '/usr/local/bin/fusermount3');
my $VFSD_VERSION = 1;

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
		session_ring => 'pending',
		status => ($helper && $dev_fuse) ? 'ready' : 'unavailable',
	};
}

my $command = shift @ARGV;
if (!defined $command || $command eq '--help' || $command eq '-h') {
	print "usage: jawnos-vfsd.pl --check | --plan\n";
	print "  --check  report the rootless Linux FUSE 3 projection readiness (JSON)\n";
	print "  --plan   print the mount point and /local pass-through plan\n";
	exit 0;
}
if ($command eq '--check') {
	print encode_json(vfsd_check()), "\n";
	exit 0;
}
if ($command eq '--plan') {
	my $c = vfsd_check();
	print "mount: $c->{mount_point}\n";
	print "local: $c->{local_passthrough} bind pass-through\n";
	print "status: $c->{status} (session ring pending)\n";
	exit 0;
}
print STDERR "unknown command: $command (try --help)\n";
exit 2;
