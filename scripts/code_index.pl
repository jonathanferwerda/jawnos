#!/usr/bin/perl

# Build, inspect or query the Coding agent's code index.
#
#   perl scripts/code_index.pl --build [--repo DIR] [--if-due] [--model M]
#                               [--paths a,b] [--build-timeout N] [--connect-timeout N]
#   perl scripts/code_index.pl --report [--root DIR]
#   perl scripts/code_index.pl --query "where is the home spot chosen" [--limit N]
#                               [--paths a,b] [--root DIR]
#
# The index lives at run/code_index.db (machine-local SQLite) and covers the
# coding agent's surface by default. --build embeds only changed chunks, so a
# second run after one edit is cheap. --repo indexes another checkout (the
# landing coordinator hands it the train worktree). --if-due skips unless the
# tracked commit moved and the model still matches. --root runs the script's
# own code from another checkout while the script itself lives in a worktree.

use strict;
use warnings;
use utf8;

use FindBin;
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
my ($build, $report, $query, $model, $paths, $limit, $help, $repo, $if_due, $build_timeout, $connect_timeout);
GetOptions(
	'build'             => \$build,
	'report'            => \$report,
	'query=s'           => \$query,
	'model=s'           => \$model,
	'paths=s'           => \$paths,
	'limit=i'           => \$limit,
	'repo=s'            => \$repo,
	'if-due'            => \$if_due,
	'build-timeout=i'   => \$build_timeout,
	'connect-timeout=i' => \$connect_timeout,
	'root=s'            => \$root,
	'help|h'            => \$help,
) or exit 2;

if ($help || !($build || $report || (defined $query && length $query))) {
	print "usage: $0 --build [--repo DIR] [--if-due] [--model M] [--paths a,b]\n"
		. "       [--build-timeout N] [--connect-timeout N] | --report | --query TEXT [--limit N] [--paths a,b] [--root DIR]\n";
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
	$opt{'repo'} = $repo if defined $repo && length $repo;
	$opt{'model'} = $model if defined $model && length $model;
	$opt{'paths'} = \@list if @list;
	$opt{'request_timeout'} = $build_timeout if defined $build_timeout;
	$opt{'connect_timeout'} = $connect_timeout if defined $connect_timeout;
	# A landing asks for the delta only: the tick owns the non-blocking lock and
	# the tracked-commit tree, so a slow-loop build already running is left alone
	# and a model change never starts a full re-embed. With --repo at the landed
	# tip its tree is that checkout, so no second checkout is made.
	if ($if_due) {
		my $ok = subs::code_index_tick(\%opt);
		print $json->encode({ ok => $ok ? 1 : 0, ticked => 1 }), "\n";
		exit 0;
	}
	my $r = subs::code_index_build(\%opt);
	print $json->encode($r), "\n";
	exit($r->{'ok'} ? 0 : 1);
}

if ($report) {
	my $r = subs::code_index_report();
	print $json->encode($r), "\n";
	exit($r->{'ok'} ? 0 : 1);
}

my %qopt;
$qopt{'limit'} = $limit if defined $limit;
if (defined $paths && length $paths) {
	my @filter = grep { length } split(/,/, $paths);
	$qopt{'paths'} = \@filter if @filter;
}
my $r = subs::code_index_query($query, \%qopt);
print $json->encode($r), "\n";
exit($r->{'ok'} ? 0 : 1);
