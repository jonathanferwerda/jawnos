#!/usr/bin/perl

# Prune the shared cargo target cache, oldest crate directory first.
#
#   perl scripts/tools/cargo-cache.pl                  # cap the default cache at 6 GB
#   perl scripts/tools/cargo-cache.pl --max-mb 4096
#   perl scripts/tools/cargo-cache.pl --dir DIR --dry-run
#   perl scripts/tools/cargo-cache.pl --quiet
#
# The engine and remote-agent tests build into a stable cache
# (~/.cache/jawnos-cargo, or $JAWNOS_CARGO_TARGET_CACHE) so a landing wave does
# not start cold. Cargo keys its artifacts by source path, so temp fixtures and
# worktrees accumulate. This caps the directory: while it is over --max-mb it
# removes whole subdirectories, oldest first, and never touches a file at the
# root. The nightly full run calls it before l0; a smoke run does not.

use strict;
use warnings;

use File::Find qw(find);
use File::Path qw(remove_tree);
use Getopt::Long qw(GetOptions);

my %opt = (
	'max-mb'  => 6144,
	'dir'     => '',
	'dry-run' => 0,
	'quiet'   => 0,
	'force'   => 0,
);
GetOptions(
	'max-mb=s' => \$opt{'max-mb'},
	'dir=s'    => \$opt{'dir'},
	'dry-run'  => \$opt{'dry-run'},
	'quiet'    => \$opt{'quiet'},
	'force'   => \$opt{'force'},
	'help|h'   => sub { usage(); exit 0 },
) or do { usage(); exit 2 };
usage(2) unless $opt{'max-mb'} =~ /^\d+$/;

my $dir = $opt{'dir'};
if (!length $dir) {
	$dir = $ENV{'JAWNOS_CARGO_TARGET_CACHE'} // '';
}
if (!length $dir) {
	my $cache = $ENV{'XDG_CACHE_HOME'};
	$cache = (($ENV{'HOME'} || '') . '/.cache') unless defined $cache && length $cache;
	$dir = "$cache/jawnos-cargo";
}
$dir =~ s{/+}{/}g;
$dir =~ s{/$}{};

my ($base) = $dir =~ m{([^/]+)$};
if (!defined $base || $base ne 'jawnos-cargo' && !$opt{'force'}) {
	print STDERR "cargo-cache: refusing to prune '$dir' (its name is not jawnos-cargo; pass --force)\n";
	exit 2;
}
if ($dir eq '/' || $dir eq '.') {
	print STDERR "cargo-cache: refusing to prune '$dir'\n";
	exit 2;
}
exit 0 unless -d $dir;

sub size_kb {
	my ($path) = @_;
	my $bytes = 0;
	eval { find({ no_chdir => 1, wanted => sub { $bytes += -s $_ if -f $_ } }, $path); 1 }
		or return 0;
	return int(($bytes + 1023) / 1024);
}

my @subs;
if (opendir(my $dh, $dir)) {
	for my $name (sort readdir $dh) {
		next if $name eq '.' || $name eq '..';
		my $path = "$dir/$name";
		next if -l $path;
		next unless -d $path;
		my $mt = (stat $path)[9] // 0;
		push @subs, { name => $name, path => $path, kb => size_kb($path), mt => $mt };
	}
	closedir $dh;
}
else {
	print STDERR "cargo-cache: cannot read $dir: $!\n";
	exit 1;
}

my $total = 0;
$total += $_->{'kb'} for @subs;
my $cap = $opt{'max-mb'} * 1024;
my @removed;
for my $s (sort { $a->{'mt'} <=> $b->{'mt'} || $a->{'name'} cmp $b->{'name'} } @subs) {
	last if $total <= $cap;
	if ($opt{'dry-run'}) {
		push @removed, $s;
		$total -= $s->{'kb'};
		next;
	}
	eval { remove_tree($s->{'path'}); 1 };
	if (-e $s->{'path'}) {
		print STDERR "cargo-cache: could not remove $s->{'path'}\n";
		next;
	}
	push @removed, $s;
	$total -= $s->{'kb'};
}

if (!$opt{'quiet'}) {
	for my $s (@removed) {
		printf "%s %s (%.0f MB)\n",
			$opt{'dry-run'} ? 'would prune' : 'pruned', $s->{'path'}, $s->{'kb'} / 1024;
	}
	printf "%s: %d MB in %d crate dir(s), cap %d MB\n",
		$dir, $total, scalar(@subs) - scalar(@removed), $opt{'max-mb'}
		if @removed;
}
exit 0;

sub usage {
	print <<'USAGE';
Usage: perl scripts/tools/cargo-cache.pl [options]

  --max-mb N   keep the cache under N megabytes (default 6144)
  --dir DIR    the cache root (default $JAWNOS_CARGO_TARGET_CACHE or
               $XDG_CACHE_HOME/jawnos-cargo, else ~/.cache/jawnos-cargo)
  --dry-run    print what would be removed, delete nothing
  --quiet      no output unless a removal fails
  --force      allow a --dir whose basename is not jawnos-cargo

Removes whole subdirectories, oldest first, until the cache fits the cap. A
file at the root is never touched. Run it when no suite is building.
USAGE
}
