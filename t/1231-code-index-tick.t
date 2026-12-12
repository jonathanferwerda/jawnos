# tests-for: lib/JawnOS/Domain/CodeIndex.pm lib/JawnOS/Domain/SemanticIndex.pm lib/JawnOS/Domain/Loader.pm perl/jobs.pl
# covers:    the slow-loop refresh: code_index_due compares the indexed commit to
#            the working head (a model mismatch never re-embeds), code_index_tick
#            builds under a non-blocking lock, and semantic_index_due rebuilds the
#            Guide index when the help catalogue is stale.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Test::More;

my $root = "$FindBin::Bin/..";
require JawnOS::Domain::Loader;
require JawnOS::Domain::CodeIndex;
require JawnOS::Domain::SemanticIndex;

my @subs = qw(code_index_due code_index_tick);
is_deeply(
	[ grep { !subs::provides($_) } @subs ],
	[],
	'both tick subs are registered in the domain loader'
);

like(read_file("$root/perl/jobs.pl"), qr/&subs::code_index_tick\(\)/,
	'the slow loop calls the code-index tick');

# --- the code index follows the working head --------------------------------
{
	my $tmp = tempdir(CLEANUP => 1);
	my $db  = "$tmp/code_index.db";
	my ($report, $head, $built);
	my $builds = 0;
	local *subs::code_index_report  = sub { return $report };
	local *subs::code_index_model   = sub { return 'm1' };
	local *subs::_code_index_git_head = sub { return $head };
	local *subs::code_index_build   = sub { $builds++; $built = $_[0]; return { ok => 1 } };

	# A landed commit moved the head: a build is due and runs.
	$report = { ok => 1, model => 'm1', indexed_commit => 'old' };
	$head   = 'new';
	ok(&subs::code_index_due({ repo => $tmp, path => $db }), 'a stale commit is due');
	is(&subs::code_index_tick({ repo => $tmp, path => $db }), 1, 'the tick builds it');
	is($builds, 1, 'the build runs once');
	is($built->{'repo'}, $tmp, 'the build is handed the repo');
	is($built->{'model'}, 'm1', 'and the current model');

	# The recorded commit already matches: nothing to do.
	$report = { ok => 1, model => 'm1', indexed_commit => 'new' };
	$builds = 0;
	ok(!&subs::code_index_due({ repo => $tmp, path => $db }), 'a matching commit is not due');
	is(&subs::code_index_tick({ repo => $tmp, path => $db }), 0, 'and the tick does nothing');
	is($builds, 0, 'no build is started');

	# A model mismatch would discard every vector; the slow loop never does it.
	$report = { ok => 1, model => 'old-model', indexed_commit => 'old' };
	$head   = 'new';
	ok(!&subs::code_index_due({ repo => $tmp, path => $db }), 'a model mismatch is not due');

	# An index that is not built is not due either.
	$report = { ok => 0 };
	ok(!&subs::code_index_due({ repo => $tmp, path => $db }), 'an unbuilt index is not due');

	# A build already running holds the lock; the tick leaves it alone.
	$report = { ok => 1, model => 'm1', indexed_commit => 'old' };
	$head   = 'new';
	ok(&subs::code_index_due({ repo => $tmp, path => $db }), 'still due with a held lock');
	require Fcntl;
	my $lock_path = "$tmp/code_index.lock";
	open(my $held, '>>', $lock_path) or die "cannot open $lock_path: $!";
	flock($held, Fcntl::LOCK_EX() | Fcntl::LOCK_NB()) or die "cannot lock $lock_path: $!";
	$builds = 0;
	is(&subs::code_index_tick({ repo => $tmp, path => $db }), 0, 'a held lock skips the build');
	is($builds, 0, 'and starts nothing');
	flock($held, Fcntl::LOCK_UN());
	close($held);
}

# --- the Guide index rebuilds when its catalogue goes stale -----------------
{
	local *subs::semantic_index_enabled = sub { 1 };
	local *subs::semantic_index_cadence = sub { 'daily' };
	my $now = 2000;
	local *subs::rightNow = sub { $now };
	my $report = { at => 1000, ok => 1, attempt => 1000 };
	local *subs::semantic_index_report = sub { return $report };

	local *subs::semantic_index_stale = sub { return 0 };
	ok(!&subs::semantic_index_due(), 'a current index before its cadence is not due');

	local *subs::semantic_index_stale = sub { return 1 };
	ok(&subs::semantic_index_due(), 'a stale help catalogue is due before its cadence');

	# The 5-minute failure backoff still wins over staleness.
	$report = { at => 1000, ok => 0, attempt => 1999 };
	ok(!&subs::semantic_index_due(), 'the failure backoff stops a stale rebuild retry');

	# Disabled pauses even a stale catalogue.
	$report = { at => 1000, ok => 1, attempt => 1000 };
	local *subs::semantic_index_enabled = sub { 0 };
	ok(!&subs::semantic_index_due(), 'disabled pauses a stale rebuild');
}

done_testing();
