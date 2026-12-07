# tests-for: scripts/data_questions_eval.pl perl/help.pl lib/JawnOS/Domain/DataQuery.pm lib/JawnOS/Domain/DataCatalog.pm
# covers:    the golden data-question eval harness. Its fixture mode builds an
#           in-memory SQLite database with known rows, runs the deterministic
#           planner (help::data_plan_question) and the typed executor
#           (subs::data_query_run), and asserts the plan shape, the answer and
#           the latency. A count, an app filter, a `per app` group and a summed
#           total_ms over the daily rollup pass; the two deliberate gaps (a start
#           time question and a write) are reported as gaps and exit zero. The
#           test drives the real script so the harness itself stays honest.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

sub run_eval {
	my (@args) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err,
		$^X, "$root/scripts/data_questions_eval.pl", @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return (($? >> 8), $stdout, $stderr);
}

my ($exit, $stdout, $stderr) = run_eval('--json');
is($exit, 0, 'the fixture eval exits zero (only known gaps remain)')
	or diag("stderr:\n$stderr\nstdout:\n$stdout");

my $report = eval { JSON::PP->new->decode($stdout) };
ok(ref $report eq 'HASH', 'the eval prints one JSON report')
	or diag("stdout:\n$stdout\nstderr:\n$stderr");
is($report->{'mode'}, 'fixture', 'it ran the fixture mode');
is($report->{'read_only'}, 1, 'the report says it was read-only');

my %by_id = map { $_->{'id'} => $_ } @{ $report->{'results'} || [] };

# ---- the duration question: the daily rollup, summed and spoken ------------
my $duration = $by_id{'duration-this-week'};
ok($duration, 'the duration question is in the report');
is($duration->{'status'}, 'pass', 'the duration question passes');
ok(!$duration->{'actual'}{'plan'}, 'a duration answer is said, not sent as a plan');
is($duration->{'actual'}{'say'}, 'You spent 1h 30m on music this week.',
	'it sums the daily rollup and says the span');

# ---- the live transcript's cigarette and vape questions --------------------
my $since = $by_id{'count-cigarettes-since-christmas'};
ok($since, 'the since-christmas count is in the report');
is($since->{'status'}, 'pass', 'a cigarette count since last christmas passes');
is_deeply($since->{'actual'}{'plan'}{'range'},
	{ column => 'timestamp', from => '2025-12-25', to => '2026-12-07' },
	'since last christmas starts on 25 December of the most recent past Christmas');
is_deeply($since->{'actual'}{'plan'}{'filters'},
	[ { column => 'app', op => '=', value => 'cigarette' } ],
	'cigarettes plural resolves to the cigarette app');
is_deeply($since->{'actual'}{'rows'}, [ { count => 2 } ],
	'two cigarettes fall between last christmas and today');

my $this_year = $by_id{'count-cigarettes-this-year'};
is($this_year->{'status'}, 'pass', 'a cigarette count this year passes');
is_deeply($this_year->{'actual'}{'rows'}, [ { count => 1 } ],
	'only the 2026 cigarette falls in this year');

my $zero = $by_id{'zero-vapes-yesterday'};
is($zero->{'status'}, 'pass', 'a zero-count vape question passes');
is_deeply($zero->{'actual'}{'rows'}, [ { count => 0 } ],
	'a fixture day with no vape answers zero, not a failure');

my $last = $by_id{'last-cigarette'};
is($last->{'status'}, 'pass', 'the last cigarette question passes');
is($last->{'actual'}{'say'}, 'You last had cigarette on December 03, 2026.',
	'the latest past cigarette is spoken in the house zone');

my $vape = $by_id{'vape-since-christmas'};
is($vape->{'status'}, 'pass', 'the vape since christmas span passes');
is($vape->{'actual'}{'say'}, 'You spent 1h 30m on vape since christmas.',
	'the daily rollup total is spoken as Xh Ym');

my $dinner = $by_id{'programming-since-dinner'};
is($dinner->{'status'}, 'pass', 'the programming since dinner span passes');
is($dinner->{'actual'}{'say'}, 'You spent 2h 0m on programming since dinner.',
	'the raw-log duration from dinner to now is spoken');

my $followup = $by_id{'followup-since-dinner'};
is($followup->{'status'}, 'pass', 'a bare since-dinner follow-up passes');
is($followup->{'actual'}{'say'}, 'You spent 2h 0m on programming since dinner.',
	'it reuses the previous question\'s app');

# ---- a count, an app filter and a per-app group -----------------------------
is($by_id{'count-last-week'}{'status'}, 'pass', 'a plain appointment count passes');
is_deeply($by_id{'count-last-week'}{'actual'}{'rows'}, [ { count => 1 } ],
	'the count is the fixture row');
is($by_id{'count-last-week'}{'actual'}{'plan'}{'table'}, 'appointments',
	'the count picks the exact table, not the rollup or the FTS shadow table');
is_deeply(
	[ sort @{ $by_id{'count-last-week'}{'expected'}{'tables'} || [] } ],
	[ sort qw(appointments appointments_daily appointments_fts) ],
	'the count fixture carries the rollup and the FTS shadow table together'
);
is($by_id{'app-filter-this-month'}{'status'}, 'pass', 'an app-filtered count passes');
is_deeply($by_id{'app-filter-this-month'}{'actual'}{'plan'}{'filters'},
	[ { column => 'app', op => '=', value => 'music' } ],
	'music filters the app column');
is($by_id{'group-per-app-last-week'}{'status'}, 'pass', 'a per-app group passes');
is_deeply($by_id{'group-per-app-last-week'}{'actual'}{'plan'}{'group'}, ['app'],
	'per app groups by app');

# ---- the two deliberate gaps are named, not failed --------------------------
my $start = $by_id{'gap-start-dinner'};
ok($start, 'the start-time question is in the report');
is($start->{'status'}, 'gap', 'a known gap is reported as a gap, not a hard failure');
is($start->{'actual'}{'plan'}, undef, 'the start-time gap really has no plan');

my $write = $by_id{'gap-write'};
ok($write, 'the write question is in the report');
is($write->{'status'}, 'gap', 'a write stays a known gap');

my %planned = map { ($_->{'actual'}{'plan'}{'table'} // '') => 1 }
	grep { $_->{'actual'}{'plan'} } values %by_id;
ok(!$planned{'appointments_fts'}, 'an FTS shadow name is never chosen');

is($report->{'summary'}{'failed'}, 0, 'no question is a real failure');
is($report->{'summary'}{'gaps'}, 2, 'exactly the two expected gaps remain');
is($report->{'summary'}{'passed'}, 11, 'the eleven planned and said questions pass');

done_testing();
