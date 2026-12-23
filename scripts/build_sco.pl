#!/usr/bin/perl
# Build perl/sco/sco_helper, the Bluetooth SCO audio half of the phone gateway.
#
# The helper is checked in as C because it is the one part of the house that
# has to survive outside Perl: it holds the eSCO socket for the length of a
# call. Build it on the machine that has the adapter (the laptop now, the
# Odroid Go when it is charged); perl/Sco.pl only starts when the binary is
# here and executable, so a machine without BlueZ dev headers simply has no
# gateway.
#
#   perl scripts/build_sco.pl            # build in place
#   perl scripts/build_sco.pl --if-stale # build only when the C source moved
#   perl scripts/build_sco.pl --check    # report whether it is built, change nothing
use strict;
use warnings;
use File::Basename qw(dirname);
use File::Temp qw(tempfile);
use FindBin;
use File::Spec;

my $root = File::Spec->rel2abs("$FindBin::Bin/..");
my $src = "$root/perl/sco/sco_helper.c";
my $out = "$root/perl/sco/sco_helper";
my $check = grep { $_ eq '--check' } @ARGV;
my $if_stale = grep { $_ eq '--if-stale' } @ARGV;

if ($check) {
	if (-x $out) {
		print "built: $out\n";
		exit 0;
	}
	print "missing: $out\n";
	exit 1;
}

die "no $src\n" unless -e $src;

# The newest file that can change the staged helper: the C source and any
# header beside it. A missing source is 0, which makes --if-stale build.
sub newest_source_mtime {
	my $newest = 0;
	my $dir = dirname($src);
	opendir(my $dh, $dir) or return 0;
	for my $name (readdir $dh) {
		next unless $name =~ /\.(?:c|h)$/;
		my $path = File::Spec->catfile($dir, $name);
		my $mtime = (stat($path))[9];
		$newest = $mtime if defined $mtime && $mtime > $newest;
	}
	closedir $dh;
	return $newest;
}

if ($if_stale) {
	my $source = newest_source_mtime();
	if (-x $out) {
		my $staged = (stat($out))[9] || 0;
		if (!$source || $staged >= $source) {
			print "fresh: $out\n";
			exit 0;
		}
	}
}

# -lbluetooth is BlueZ; -lm is the tone generator; -lasound is the BlueALSA
# PCM path the gateway uses when a Hands-Free stack owns the link. -O2 keeps the 7.5 ms frame
# loop well inside a frame on the Odroid's Cortex-A35.
#
# Stage into a temp file in the same directory and rename it over the
# destination: a helper already holding a call keeps its old inode, and a
# reader never sees a half-written binary (the Rust engines stage the same way).
my ($tmp_fh, $tmp) = tempfile('sco_helper.XXXXXX', DIR => dirname($out), UNLINK => 0);
close $tmp_fh;
my @cmd = ('cc', '-O2', '-Wall', '-Wextra', '-o', $tmp, $src, '-lbluetooth', '-lm', '-lasound');
print "+ @cmd\n";
my $status = system(@cmd);
if ($status != 0) {
	unlink $tmp;
	die "build failed\n";
}
if (!chmod(0755, $tmp) || !rename($tmp, $out)) {
	my $err = $!;
	unlink $tmp if -e $tmp;
	die "cannot stage $out: $err\n";
}
print "built: $out\n";
