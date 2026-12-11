#!/usr/bin/perl

# Build, inspect or query the Coding agent's code index.
#
#   perl scripts/code_index.pl --build [--model M] [--paths a,b] [--root DIR]
#   perl scripts/code_index.pl --report [--root DIR]
#   perl scripts/code_index.pl --query "where is the home spot chosen" [--limit N]
#
# The index lives at run/code_index.db (machine-local SQLite) and covers the
# coding agent's surface by default. --build embeds only changed chunks, so a
# second run after one edit is cheap. --root runs against another checkout while
# the script itself lives in a worktree.

use strict;
use warnings;
use utf8;

use FindBin;
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
my ($build, $report, $query, $model, $paths, $limit, $help);
GetOptions(
	'build'     => \$build,
	'report'    => \$report,
	'query=s'   => \$query,
	'model=s'   => \$model,
	'paths=s'   => \$paths,
	'limit=i'   => \$limit,
	'root=s'    => \$root,
	'help|h'    => \$help,
) or exit 2;

if ($help || !($build || $report || (defined $query && length $query))) {
	print "usage: $0 --build [--model M] [--paths a,b] | --report | --query TEXT [--limit N] [--root DIR]\n";
	exit 0;
}

chdir $root or die "code_index: cannot chdir to $root: $!\n";
unshift @INC, "$root/lib";
require JawnOS;
my $app = JawnOS->new;

my $json = JSON::PP->new->canonical;

if ($build) {
	my @list = (defined $paths && length $paths) ? split(/,/, $paths) : ();
	my %opt;
	$opt{'model'} = $model if defined $model && length $model;
	$opt{'paths'} = \@list if @list;
	my $r = subs::code_index_build(\%opt);
	print $json->encode($r), "\n";
	exit($r->{'ok'} ? 0 : 1);
}

if ($report) {
	my $r = subs::code_index_report();
	print $json->encode($r), "\n";
	exit($r->{'ok'} ? 0 : 1);
}

my $r = subs::code_index_query($query, { limit => $limit });
print $json->encode($r), "\n";
exit($r->{'ok'} ? 0 : 1);
