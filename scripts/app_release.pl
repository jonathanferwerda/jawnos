#!/usr/bin/perl
# Stage built JawnOS APKs into the project's releases/ dir.
#
#   perl scripts/app_release.pl <apk> [<apk> ...] [--dir DIR] [--product stable|working]
#   perl scripts/app_release.pl --version-code=1003 --version-name=0.119.0 <apk>
#
# Each APK is copied to releases/jawnos-app-<versionCode>-<versionName>.apk on the
# stable channel (the default) and releases/jawnos-working-<versionCode>-<versionName>.apk
# on the working channel. The newest build replaces older ones of its own
# product; the other channel's staged APK is never touched, so publishing a
# working build cannot take the stable one away from a phone. (The retired API
# app is not a product any more; the device bridge lives in the main APK.) This
# is the "copies it into the jawnos project directory" step: run it on whichever
# machine built the APK, and the file is a normal part of the tree from then on.
#
# The file is gitignored on purpose - it rides the mesh as a blob (every device
# replicates it) rather than through git history, which would carry ~35 MB per
# version forever. scripts/../releases/ is the conventional drop.
#
# versionCode/versionName come from `aapt dump badging`; override them with
# --version-code / --version-name when aapt is not at hand.

use strict;
use warnings;
use FindBin;
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Basename qw(basename);
use File::Slurp qw(read_file);
use Digest::SHA qw(sha256_hex);

# The two release channels, by the value --product/--channel takes. The product
# name is what a manifest and a phone's updater use; the prefix is what the
# staged file carries. Both channels hold the same applicationId and keystore -
# only the build type and the file name differ.
my %CHANNEL = (
	stable  => { product => 'app',     prefix => 'jawnos-app' },
	working => { product => 'working', prefix => 'jawnos-working' },
);

my $root = abs_path("$FindBin::Bin/..");
my $dir  = "$root/releases";
my $channel = 'stable';
my (@apks, %override);
while ( defined(my $arg = shift @ARGV) ) {
	if ($arg eq '--dir')                { $dir = shift @ARGV; next; }
	if ($arg eq '--product' || $arg eq '--channel') { $channel = shift @ARGV; next; }
	if ($arg =~ /^--version-code=(.+)/) { $override{'versionCode'} = $1; next; }
	if ($arg =~ /^--version-name=(.+)/) { $override{'versionName'} = $1; next; }
	push @apks, $arg;
}
$channel = 'stable' if $channel eq 'app';
my $spec = $CHANNEL{$channel}
	or die "unknown --product $channel (stable|working)\n";
my ($product, $prefix) = ($spec->{'product'}, $spec->{'prefix'});
die "usage: app_release.pl <apk> [...] [--dir DIR] [--product stable|working]\n" unless @apks;
mkdir $dir unless -d $dir;

my $aapt = find_aapt();

foreach my $apk (@apks) {
	die "$apk: no such file\n" unless -f $apk;
	my ($pkg, $vc, $vn) = apk_badging($aapt, $apk);
	$vc = $override{'versionCode'} || $vc || die "$apk: cannot read versionCode (no aapt; pass --version-code)\n";
	$vn = $override{'versionName'} || $vn || '0';
	$vn =~ s/[^0-9A-Za-z._-]/_/g;
	my $dest = "$dir/$prefix-$vc-$vn.apk";
	# A build must out-number the staged one or the in-app updater reads "up to
	# date": say so rather than silently replacing it. (Re-staging the same
	# number on purpose - a rebuild before anyone updated - is allowed.) The
	# comparison is per product: the working build is numbered on the same
	# counter, but only its own channel's staged file answers here.
	my ($staged_vc) = map { /-([0-9]+)-/ } glob("$dir/$prefix-*.apk");
	if (defined $staged_vc && $vc <= $staged_vc) {
		print "note: versionCode $vc does not out-number the staged $staged_vc; devices will not see an update\n";
	}
	# one build per product: drop whatever else this product staged, and leave
	# the other channel's APK alone
	unlink $_ for grep { $_ ne $dest } glob("$dir/$prefix-*.apk");
	copy($apk, $dest) or die "copy to $dest failed: $!\n";
	printf "%s v%-8s -> %s (%d bytes, sha256 %s...)\n",
		$product, $vn, $dest, (-s $dest), substr(sha256_hex(read_file($dest)), 0, 16);
}

sub find_aapt {
	my $sdk = $ENV{'ANDROID_SDK_ROOT'} || "$ENV{'HOME'}/android-sdk";
	my @found;
	foreach my $p ( glob("$sdk/build-tools/*/aapt") ) {
		my ($v) = $p =~ m{/build-tools/([^/]+)/aapt$};
		my @n = split /\./, ( $v || '0' );
		push @found, [ ($n[0] || 0) * 1_000_000 + ($n[1] || 0) * 1_000 + ($n[2] || 0), $p ];
	}
	if (@found) { @found = sort { $b->[0] <=> $a->[0] } @found; return $found[0][1]; }
	foreach my $p ( split /:/, $ENV{'PATH'} || '' ) { my $x = "$p/aapt"; return $x if -x $x; }
	return undef;
}

sub apk_badging {
	my ($aapt, $apk) = @_;
	return ('', '', '') unless $aapt && -x $aapt;
	my $out = `"$aapt" dump badging "$apk" 2>/dev/null`;
	my ($pkg) = $out =~ /package: name='([^']+)'/;
	my ($vc)  = $out =~ /versionCode='([^']+)'/;
	my ($vn)  = $out =~ /versionName='([^']+)'/;
	return ($pkg, $vc, $vn);
}
