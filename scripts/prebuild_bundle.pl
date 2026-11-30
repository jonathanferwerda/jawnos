#!/usr/bin/perl
# Build the manager's core JavaScript bundle ahead of the first page load after
# a pull. The bundle, its two-line signature and its gzip sidecar are written
# to the same cache the route reads, so the first worker that serves the page
# does not concatenate and minify ~3 MB while a person waits. A no-op checkout
# (mtimes moved, bytes unchanged) keeps the content hash from the signature, so
# the browser's If-None-Match still gets a 304.
#
#   perl scripts/prebuild_bundle.pl --if-stale
#   perl scripts/prebuild_bundle.pl --root /path/to/tree --if-stale --quiet
#
# It loads the tree, which is what Manager.pl already does on boot; it does not
# start a server. --cache names the bundle directory (default ~/.president).
use strict;
use warnings;

use FindBin qw($RealBin);
use Getopt::Long qw(GetOptions);

my ($root, $cache, $if_stale, $quiet, $help);
GetOptions(
	'root=s'   => \$root,
	'cache=s'  => \$cache,
	'if-stale' => \$if_stale,
	'quiet'    => \$quiet,
	'help|h'   => \$help,
) or do {
	print STDERR "usage: prebuild_bundle.pl [--root DIR] [--cache DIR] [--if-stale] [--quiet]\n";
	exit 2;
};
if ($help) {
	print "usage: prebuild_bundle.pl [--root DIR] [--cache DIR] [--if-stale] [--quiet]\n";
	exit 0;
}

$root = "$RealBin/.." unless defined $root && length $root;
chdir $root or die "prebuild_bundle: cannot chdir to $root: $!\n";

# Manager.pl starts the app when PURPOSE names a worker; a script is not one.
$ENV{PURPOSE} = '';
eval { require './perl/Manager.pl'; 1 }
	or die "prebuild_bundle: cannot load the Manager: $@\n";

my ($sig, $files) = Manager::manager_bundle_signature();
my ($path, $sigpath) = Manager::manager_bundle_paths($cache);
my $gzpath = $path . '.gz';

if ($if_stale) {
	my ($stored_sig, $stored_hash) = Manager::manager_sig_read($sigpath);
	my ($gz_sig) = Manager::manager_sig_read($gzpath . '.sig');
	if ($stored_sig eq $sig && length $stored_hash
		&& $gz_sig eq $sig && -s $path && -s $gzpath) {
		print "bundle up to date: $path\n" unless $quiet;
		exit 0;
	}
}

my ($built, $built_sig, $hash) = Manager::manager_bundle_prepare({
	sig       => $sig,
	files     => $files,
	cache_dir => $cache,
});
die "prebuild_bundle: the bundle was not written\n" unless -s $path;

unless ($quiet) {
	my $gzbytes = -s $gzpath || 0;
	printf "built %s (%d bytes, gzip %d bytes, sig %s)\n",
		$path, length($built), $gzbytes, substr($hash // '', 0, 12);
}
exit 0;
