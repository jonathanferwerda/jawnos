# tests-for: lib/JawnOS/Domain/CodeIndex.pm lib/JawnOS/Domain/SemanticIndex.pm lib/JawnOS/Domain/Loader.pm perl/jobs.pl
# covers:    the slow-loop refresh: code_index_due compares the indexed commit to
#            the tracked trunk (the default checkout follows origin/working, a
#            model mismatch never re-embeds), code_index_tick builds under a
#            non-blocking lock, and semantic_index_due rebuilds the Guide index
#            when the help catalogue is stale.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Test::More;

my $root = "$FindBin::Bin/..";
require JawnOS::Domain::Loader;
require JawnOS::Domain::CodeIndex;
require JawnOS::Domain::SemanticIndex;

my @subs = qw(code_index_due code_index_tick code_index_tracked_commit);
is_deeply(
	[ grep { !subs::provides($_) } @subs ],
	[],
	'both tick subs are registered in the domain loader'
);

like(read_file("$root/perl/jobs.pl"), qr/&subs::code_index_tick\(\)/,
	'the slow loop calls the code-index tick');
like(read_file("$root/perl/jobs.pl"),
	qr/evaluation_dispatch_tick\(\);.*?subprocessor_heartbeat\(\);.*?code_index_tick\(\);.*?subprocessor_heartbeat\(\);.*?jawncode_tick_tick\(\);.*?subprocessor_heartbeat\(\);/s,
	'the evaluation loop renews its lease between ticks, not only once a minute');
like(read_file("$root/lib/JawnOS/Domain/CodeIndex.pm"),
	qr/for \(my \$i = 0;.*?subprocessor_keepalive\(\).*?&_semantic_embed.*?subprocessor_keepalive\(\)/s,
	'a long code-index build keeps its resident lease alive per embedding batch');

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
	is($built->{'indexed_commit'}, 'new', 'and the commit the tick followed');

	# The recorded commit already matches: nothing to do.
	$report = { ok => 1, model => 'm1', indexed_commit => 'new', chunker => $subs::CODE_INDEX_CHUNKER };
	$builds = 0;
	ok(!&subs::code_index_due({ repo => $tmp, path => $db }), 'a matching commit is not due');
	is(&subs::code_index_tick({ repo => $tmp, path => $db }), 0, 'and the tick does nothing');
	is($builds, 0, 'no build is started');

	# A matching source fingerprint skips even when the commit moved: a
	# docs-only landing does not rebuild the code index.
	{
		local *subs::code_index_source_fingerprint = sub { return 'fp-new' };
		$report = { ok => 1, model => 'm1', indexed_commit => 'old',
			chunker => $subs::CODE_INDEX_CHUNKER, source_fingerprint => 'fp-old' };
		ok(&subs::code_index_due({ repo => $tmp, path => $db }),
			'a changed source fingerprint makes the index due');
		$report = { %$report, source_fingerprint => 'fp-new' };
		ok(!&subs::code_index_due({ repo => $tmp, path => $db }),
			'a matching source fingerprint skips a moved commit');
	}

	# A chunker change re-chunks once even on the indexed commit: the stored
	# vectors are reused by their legacy hash, so it is not a re-embed.
	$report = { ok => 1, model => 'm1', indexed_commit => 'new', chunker => '1' };
	ok(&subs::code_index_due({ repo => $tmp, path => $db }), 'a chunker change is due');
	is(&subs::code_index_tick({ repo => $tmp, path => $db }), 1, 'and the tick rebuilds it');
	is($builds, 1, 'with one build');

	# A model mismatch would discard every vector; the slow loop never does it.
	$report = { ok => 1, model => 'old-model', indexed_commit => 'old' };
	$head   = 'new';
	ok(!&subs::code_index_due({ repo => $tmp, path => $db }), 'a model mismatch is not due');

	# A job on the claim board moves the jobs digest: an index built before the
	# job chunks existed (no jobs_hash) is due once, and a later post is due too.
	{
		make_path("$tmp/.git/agent-claims/jobs");
		write_file("$tmp/.git/agent-claims/jobs/00000001.json", '{"id":"00000001","title":"job one","status":"open"}');
		$report = { ok => 1, model => 'm1', indexed_commit => 'new',
			chunker => $subs::CODE_INDEX_CHUNKER, fts => 0 };
		$head = 'new';
		ok(&subs::code_index_due({ repo => $tmp, path => $db }),
			'an index with no jobs digest is due once a job board exists');
		$report = { %$report, jobs_hash => &subs::_code_index_jobs_sig($tmp) };
		ok(!&subs::code_index_due({ repo => $tmp, path => $db }),
			'a matching jobs digest is not due');
		write_file("$tmp/.git/agent-claims/jobs/00000002.json", '{"id":"00000002","title":"job two","status":"open"}');
		ok(&subs::code_index_due({ repo => $tmp, path => $db }),
			'a new job file makes the index due');
	}

	# A claim-board message moves the messages digest the same way.
	{
		make_path("$tmp/.git/agent-claims/messages");
		write_file("$tmp/.git/agent-claims/messages/00000001.json", '{"id":"00000001","from":"a","to":"b","text":"note one"}');
		$report = { ok => 1, model => 'm1', indexed_commit => 'new',
			chunker => $subs::CODE_INDEX_CHUNKER, fts => 0,
			jobs_hash => &subs::_code_index_jobs_sig($tmp) };
		ok(&subs::code_index_due({ repo => $tmp, path => $db }),
			'an index with no messages digest is due once a message board exists');
		$report = { %$report, messages_hash => &subs::_code_index_messages_sig($tmp) };
		ok(!&subs::code_index_due({ repo => $tmp, path => $db }),
			'a matching messages digest is not due');
		write_file("$tmp/.git/agent-claims/messages/00000002.json", '{"id":"00000002","from":"a","to":"b","text":"note two"}');
		ok(&subs::code_index_due({ repo => $tmp, path => $db }),
			'a new message file makes the index due');
	}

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

# --- the default checkout follows the landed trunk, not main -----------------
# The primary the app runs sits on main, but coding runs branch from
# origin/working. A wave that moves working must be due even when main's HEAD
# did not move, or the landing refresh and the slow loop fight over the index.
{
	my $repo = tempdir(CLEANUP => 1);
	local *subs::home = sub { return $repo };
	local *subs::_code_index_git_ref = sub {
		my ($r, $ref) = @_;
		return 'worktip' if defined $ref && $ref eq 'origin/working';
		return 'mainhead';
	};
	local *subs::code_index_model = sub { return 'm1' };
	my $report = { ok => 1, model => 'm1', indexed_commit => 'mainhead',
		chunker => $subs::CODE_INDEX_CHUNKER };
	local *subs::code_index_report = sub { return $report };

	is(&subs::code_index_tracked_commit($repo), 'worktip',
		'the default checkout tracks origin/working, not HEAD');
	ok(&subs::code_index_due({ repo => $repo }),
		'a moved working tip is due even when the checkout did not move');

	$report = { ok => 1, model => 'm1', indexed_commit => 'worktip',
		chunker => $subs::CODE_INDEX_CHUNKER };
	ok(!&subs::code_index_due({ repo => $repo }),
		'an index on the working tip is not due');

	# A repo that is not the default checkout has no trunk convention: HEAD.
	my $other = tempdir(CLEANUP => 1);
	is(&subs::code_index_tracked_commit($other), 'mainhead',
		'another repository follows its own HEAD');
}

# --- a tracked commit that is not HEAD gets its own tree --------------------
{
	local %ENV = %ENV;
	delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my $repo = tempdir(CLEANUP => 1);
	my $git = sub {
		return system('git', '-C', $repo,
			'-c', 'user.name=index test', '-c', 'user.email=index@example.test', @_);
	};
	$git->('init', '-q', '-b', 'main');
	write_file("$repo/file.txt", "one\n");
	$git->('add', 'file.txt');
	is($git->('commit', '-q', '-m', 'one'), 0, 'the fixture commits');
	my $first = `git -C "$repo" rev-parse HEAD`;
	chomp $first;
	write_file("$repo/file.txt", "two\n");
	$git->('commit', '-q', '-am', 'two');

	my ($tree, $done) = &subs::code_index_tree($repo, $first);
	isnt($tree, $repo, 'a commit that is not HEAD gets its own tree');
	is(read_file("$tree/file.txt"), "one\n", 'the tree is at the requested commit');
	$done->();
	ok(!-d $tree, 'and the tree is removed after the build');
}

# --- a killed build's stale detached worktree is pruned ---------------------
{
	local %ENV = %ENV;
	delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my $repo = tempdir(CLEANUP => 1);
	my $git = sub {
		return system('git', '-C', $repo, '-c', 'user.name=index test',
			'-c', 'user.email=email_test', @_);
	};
	$git->('init', '-q', '-b', 'main');
	write_file("$repo/f.txt", "one\n");
	$git->('add', 'f.txt');
	is($git->('commit', '-q', '-m', 'one'), 0, 'the prune fixture commits');
	my $stale = tempdir('jawn-code-index-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	$git->('worktree', 'add', '--quiet', '--detach', '--force', $stale, 'HEAD');
	utime(time() - 900, time() - 900, $stale);
	my $pruned = subs::_code_index_prune_temp_trees($repo);
	is($pruned, 1, 'a stale detached index tree is pruned');
	ok(!-d $stale, 'and its directory is removed');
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
	ok(!&subs::semantic_index_due(), 'the cached stale probe answers within its interval');

	$now += $subs::SEMANTIC_STALE_PROBE_EVERY + 1;
	local *subs::semantic_index_stale = sub { return 1 };
	ok(&subs::semantic_index_due(), 'a stale help catalogue is due before its cadence');

	# The 5-minute failure backoff still wins over staleness.
	$now = 2000;
	$report = { at => 1000, ok => 0, attempt => 1999 };
	ok(!&subs::semantic_index_due(), 'the failure backoff stops a stale rebuild retry');

	# Disabled pauses even a stale catalogue.
	$report = { at => 1000, ok => 1, attempt => 1000 };
	local *subs::semantic_index_enabled = sub { 0 };
	ok(!&subs::semantic_index_due(), 'disabled pauses a stale rebuild');
}

done_testing();
