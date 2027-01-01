#!/usr/bin/perl

# Bump the JawnOS version in ./VERSION (patch by default: 0.1.1 -> 0.1.2).
#
#   perl scripts/version_bump.pl            # patch
#   perl scripts/version_bump.pl --minor    # 0.1.2281 -> 0.2.0
#   perl scripts/version_bump.pl --major    # 0.2.4    -> 1.0.0
#
# The lander runs this without arguments on every landing, which is why the
# patch counter is its job. A minor or major move is a deliberate one: make it,
# then run `perl scripts/fw_bump.pl --sync` so every board follows the new
# scheme (<major>.<minor>.0), and land. The lander discards VERSION hunks from a
# branch (the counter belongs to the trunk) and bumps the trunk's own VERSION,
# so a cut that must survive landing is recorded in this script (the one-shot
# 0.2 line cut below): the first landing of the 0.1.<8000+> counter lands
# 0.2.1 and later landings patch-bump the 0.2 line.

use strict;
use warnings;
use Cwd qw(abs_path);
use Fcntl qw(:flock);
use File::Slurp qw(read_file write_file);

# Concurrent agents bump this same counter from their own worktrees, which share
# one .git, and an unlocked read-modify-write is a lost update: two of them read
# 0.1.9 and both write 0.1.10, so two commits claim one version and a number is
# skipped. The lock lives in the git common dir precisely so it spans every
# worktree of this repo; outside a repo there is nobody to race with.
sub common_dir {
	for my $args ('--path-format=absolute --git-common-dir', '--git-common-dir') {
		my $out = qx{git rev-parse $args 2>/dev/null};
		next unless defined $out && $out =~ /\S/;
		$out =~ s/\s+$//;
		return $out if $out =~ m{^/};
		my $abs = abs_path($out);
		return $abs if defined $abs && length $abs;
	}
	return '';
}

my $lock;
my $common = common_dir();
if (length $common) {
	if (open(my $fh, '>>', "$common/jawnos-version.lock")) {
		flock($fh, LOCK_EX) or undef $fh;
		$lock = $fh;
	}
}

my $level = 'patch';
foreach my $arg (@ARGV) {
	$level = 'minor' if $arg eq '--minor';
	$level = 'major' if $arg eq '--major';
}

my $file = './VERSION';
my $v = eval { read_file($file) } || '0.1.0';
$v =~ s/\s+$//;
$v = '0.1.0' unless $v =~ /^\d+\.\d+\.\d+$/;

my ($major, $minor, $patch) = split /\./, $v;
if    ($level eq 'major') { $v = ($major + 1) . '.0.0' }
elsif ($level eq 'minor') { $v = "$major." . ($minor + 1) . '.0' }
elsif ($major == 0 && $minor == 1 && $patch >= 8000) {
	# The 0.2 line cut (job 00001349): the lander drops branch VERSION hunks
	# (the counter belongs to the lander), so the deliberate move off 0.1 is
	# here: the first landing of the 0.1.<8000+> counter lands v0.2.1, and
	# every later landing patch-bumps the 0.2 line (0.2.2, ...).
	$v = '0.2.1';
}
else                      { $v = "$major.$minor." . ($patch + 1) }
write_file($file, "$v\n");

if ($lock) {
	flock($lock, LOCK_UN);
	close($lock);
}

print "$v\n";
