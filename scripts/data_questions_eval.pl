#!/usr/bin/env perl
# data_questions_eval.pl - a golden set for the deterministic data planner.
#
#   perl scripts/data_questions_eval.pl [--fixture|--live] [--json]
#                                       [--budget-ms N] [--help]
#
# The Guide can answer a clear analytical question without a model:
# help::data_plan_question() turns the words into a small plan and
# subs::data_query_run() executes it. This script is the honesty check for that
# path. It asks a fixed set of questions, compares the plan and the answer with
# what the house expects, and prints the latency of each turn.
#
#   --fixture   (default) build an in-memory SQLite fixture with known rows and
#               assert the planned answer
#   --live      run the same questions against ./database/jawnos.db with
#               PRAGMA query_only; report plans, answers and ms, never assert a
#               value (the live house changes) and never write
#   --budget-ms N  flag a question slower than N ms (default 500 fixture,
#                  2000 live); a slow question is a warning, not a failure
#   --json      print the same report as one JSON object
#
# Exit: 0 when every assertion holds (known gaps are allowed), 1 on a real
# failure, 2 on a usage or setup error.
#
# Read-only by construction: the fixture is in memory, the live database is
# opened with query_only, and the script never calls a write path. The planner is
# deterministic, so no model is needed.
#
# The full house schema also has `appointments_daily` and the FTS shadow tables
# (`appointments_fts*`). The count fixtures include all three on purpose: the
# planner must ignore the FTS furniture and let an exact table name
# ("appointments") beat a longer derived name ("appointments_daily"), while a
# duration question still selects the rollup. `--live` reports the same
# questions against the real schema without asserting a value.
use strict;
use warnings;
use utf8;

use FindBin qw($Bin);
use lib "$Bin/../lib";

use File::Spec ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use JawnOS::DB;
use Time::HiRes qw(time);
use Time::Local qw(timegm);

# CLI text is arbitrary Unicode (planner answers, decoded JSON questions, em
# dashes); the encoding layer encodes character strings on the way out instead
# of warning Wide character in print.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my $ROOT = File::Spec->rel2abs("$Bin/..");

# ---- command line -----------------------------------------------------------

my %opt;
GetOptions(
	\%opt, 'fixture', 'live', 'json', 'budget-ms=i', 'help|h',
) or usage(2);
usage(0) if $opt{'help'};
if ($opt{'live'} && $opt{'fixture'}) {
	print STDERR "data eval: --live and --fixture ask for different databases\n";
	exit 2;
}
my $LIVE = $opt{'live'} ? 1 : 0;
my $BUDGET_MS = defined $opt{'budget-ms'} ? $opt{'budget-ms'}
	: ($LIVE ? 2000 : 500);
if ($BUDGET_MS < 1) {
	print STDERR "data eval: --budget-ms wants a positive number of milliseconds\n";
	exit 2;
}

# ---- the code under test ----------------------------------------------------
# Load the real modules by name rather than subroutines.pl: the standalone module
# load needs no config.json, so the harness runs from a worktree or a clean
# checkout. Every planner dependency is loaded directly; the database helpers are
# overridden below, after the real ones exist, so nothing reaches the live house
# by accident.
eval {
	require JawnOS::Domain::Key;
	require JawnOS::Domain::Render;
	require JawnOS::Domain::Device2;
	require JawnOS::Domain::Clock;
	require JawnOS::Domain::Appointment2;
	require JawnOS::Domain::Format;
	require JawnOS::Domain::Guide;
	require JawnOS::Domain::Name;
	require JawnOS::Domain::DataCatalog;
	require JawnOS::Domain::DataQuery;
	# The registry is what makes the seeded rules answer, so the eval exercises
	# the real matcher/planner, not a stand-in.
	require JawnOS::Domain::DataPlanRegistry;
	require "$ROOT/perl/help.pl";
	1;
} or do {
	my $error = $@ || 'unknown load error';
	print STDERR "data eval: could not load the app modules: $error\n";
	exit 2;
};

# ---- the database -----------------------------------------------------------
# One handle at a time, reached through database_grabber so DataCatalog,
# DataQuery and the planner's own settings reads all see the same fixture (or
# the query_only live file). In fixture mode run_one() swaps it per question.
my $CURRENT_DB;
my $CURRENT_SQL;
my $DB_LABEL = 'fixture';

if ($LIVE) {
	my $path = "$ROOT/database/jawnos.db";
	unless (-e $path) {
		print STDERR "data eval: no live database at $path - run this from the house's own tree\n";
		exit 2;
	}
	my $live_adapter = JawnOS::DB->new(dbfile => $path);
	$CURRENT_SQL = $live_adapter->sqlite;
	$CURRENT_DB = $live_adapter;
	# The read-only gate the task asks for. A plan that tried to write would fail
	# at the database, not merely be discouraged by convention.
	$CURRENT_DB->query('PRAGMA query_only = 1');
	$DB_LABEL = $path;
}

# Silence the compile-time "used only once"/"redefined" notes a deliberate
# package-glob override produces.
no warnings 'once';
no warnings 'redefine';
*subs::database_grabber = sub { return ($CURRENT_DB, $DB_LABEL, $CURRENT_SQL) };
*subs::device_setter = sub { 'computer' } unless defined &subs::device_setter;

# A fixed instant and a UTC house zone make the fixture's period ranges
# reproducible. The calendar arithmetic is still the real period_bounds(); only
# "now" and the zone are pinned, exactly as a test would pin them.
if (!$LIVE) {
	my $now = timegm(0, 0, 12, 6, 11, 2026) * 1000;   # 2026-12-06T12:00:00Z
	*subs::rightNow = sub { $now };
	*subs::clock_zone_house = sub { 'UTC' };
}

# ---- the fixture ------------------------------------------------------------
# Rows are placed around the pinned 2026-12-06 (a Sunday). "last week" is
# 2026-11-23..11-30 and "this month" is December, so each question reads a known
# subset. Each question names the tables it needs; the count questions name the
# rollup and the FTS shadow table too, to prove they do not steal the entity.
my $TS = sub {
	my ($year, $month, $day, $hour, $minute, $second) = @_;
	return timegm($second // 0, $minute // 0, $hour // 0, $day, $month - 1, $year) * 1000;
};

sub build_fixture {
	my ($tables, $skip_rules) = @_;
	my %want = map { $_ => 1 } @{ $tables || [] };
	my $adapter = JawnOS::DB->new(dbfile => ':memory:');
	my $sql = $adapter->sqlite;
	my $db = $adapter;

	$db->query('create table settings (setting text, app text, value text, device text)');
	for my $app (qw(music programming cigarette vape dinner)) {
		$db->query(
			"insert into settings (setting, app, value) values ('pos', ?, '1')",
			$app
		);
	}
	# The approved plan rules live where the planner reads them. The throwaway
	# fixture used once to validate them skips this seed so it cannot recurse;
	# every real question's fixture carries the same canonical rules.
	if (!$skip_rules) {
		$db->query(
			"insert into settings (setting, app, value, device) values ('data_plan_rules', '__president', ?, 'all')",
			rule_seed_json()
		);
	}
	# The matcher also reads merged plan rows. An empty table keeps that read a
	# clean miss instead of a missing-table error in every fixture.
	$db->query('create table agent_tools (uuid text, updated_at text, kind text, status text, spec text, spec_hash text, note text)');

	if ($want{'appointments'}) {
		$db->query('create table appointments (app text, timestamp text, stop_timestamp text, duration text)');
		my @rows = (
			[ 'music',       $TS->(2026, 11, 25, 10), undef ],                    # last week
			[ 'music',       $TS->(2026, 12, 2, 9),   undef ],                    # this week / this month
			[ 'music',       $TS->(2026, 12, 3, 9),   undef ],                    # this week / this month
			[ 'programming', $TS->(2026, 12, 4, 9),   $TS->(2026, 12, 4, 11) ],   # 2h, before dinner
			[ 'cigarette',   $TS->(2026, 12, 3, 9),   $TS->(2026, 12, 3, 9, 5) ], # this year, since christmas
			[ 'cigarette',   $TS->(2025, 12, 26, 9),  $TS->(2025, 12, 26, 9, 10) ], # since christmas, last year
			[ 'cigarette',   $TS->(2025, 12, 20, 9),  $TS->(2025, 12, 20, 9, 10) ], # before last christmas
			[ 'vape',        $TS->(2026, 12, 2, 10),  $TS->(2026, 12, 2, 11) ],   # 1h
			[ 'vape',        $TS->(2026, 12, 4, 10),  $TS->(2026, 12, 4, 10, 30) ], # 30m
			[ 'dinner',      $TS->(2026, 12, 5, 18),  $TS->(2026, 12, 5, 19) ],   # anchor for "since dinner"
			[ 'programming', $TS->(2026, 12, 5, 19),  $TS->(2026, 12, 5, 21) ],   # 2h, since dinner
		);
		for my $row (@rows) {
			$db->query('insert into appointments (app, timestamp, stop_timestamp) values (?, ?, ?)',
				$row->[0], $row->[1], $row->[2]);
		}
	}

	if ($want{'appointments_daily'}) {
		$db->query(<<'SQL');
create table appointments_daily (
	day text, app text, type text, count integer, total_ms integer,
	first_ts text, last_ts text
)
SQL
		my @rows = (
			[ '2026-11-25', 'music',       1,       1_000 ],
			[ '2026-12-02', 'music',       1,   3_600_000 ],
			[ '2026-12-03', 'music',       1,   1_800_000 ],
			[ '2026-12-04', 'programming', 1,   7_200_000 ],
			[ '2026-12-02', 'vape',        1,   3_600_000 ],
			[ '2026-12-04', 'vape',        1,   1_800_000 ],
		);
		for my $row (@rows) {
			$db->query(
				q{insert into appointments_daily (day, app, type, count, total_ms) values (?, ?, 'session', ?, ?)},
				$row->[0], $row->[1], $row->[2], $row->[3]
			);
		}
	}

	if ($want{'appointments_fts'}) {
		$db->query('create table appointments_fts (app text, timestamp text, notes text)');
		$db->query('insert into appointments_fts (app, timestamp) values (?, ?)',
			'music', $TS->(2026, 11, 26, 10));
	}

	# DataCatalog caches the table list and column specs for the life of the
	# process; drop the caches so each fixture is seen as it is.
	$subs::DATA_CATALOG_TABLES = undef;
	%subs::DATA_CATALOG_TABLE_SET = ();
	%subs::DATA_CATALOG_COLUMNS = ();
	%subs::DATA_CATALOG_TABLE = ();

	return ($db, $sql);
}

# ---- the seeded plan rules --------------------------------------------------
# The fixture is the golden eval for the registry too: the settings row holds the
# two definition-of-done rules, and each rule is validated before it is seeded,
# so a table/column/period drift fails the eval loudly instead of quietly
# answering nothing. `over the past twelve months` is added to the money rule's
# phrases because the built-in planner does not read it: the golden case then
# proves the rule is the only thing that can answer.
sub plan_rules {
	return [
		{
			name    => 'spend_trailing_year',
			words   => [ 'in the last year', 'over the past year',
				'over the past twelve months', 'last 12 months' ],
			pattern => {
				all  => ['spend'],
				any  => [ 'in the last year', 'over the past year',
					'over the past twelve months', 'last 12 months' ],
				none => ['last calendar year'],
				slots => {
					vendor => { type => 'string', required => 0, from => 'vendor' },
				},
			},
			kind    => 'action',
			action  => {
				action => 'money', mode => 'spend', period => 'trailing_year',
				vendor => { slot => 'vendor' },
			},
			format   => 'money_speech',
			examples => [
				{
					question => 'how much did I spend on cigarettes over the past twelve months',
					expect   => {
						action => 'money', mode => 'spend',
						period => 'trailing_year', vendor => 'cigarettes',
					},
				},
			],
			priority   => 50,
			confidence => 0.9,
			read_only  => 1,
			source     => 'fixture',
		},
		{
			name    => 'app_count_this_year',
			words   => [ 'how many', 'this year' ],
			pattern => {
				all => ['how many'],
				any => ['this year'],
				slots => {
					app => { type => 'string', required => 1, from => 'app' },
				},
			},
			kind   => 'data',
			data   => {
				table   => 'appointments',
				metric  => 'count',
				filters => [ { column => 'app', op => '=', value => { slot => 'app' } } ],
				range   => {
					column => 'timestamp',
					from   => { period => 'this_year' },
					to     => 'now',
				},
			},
			format   => 'count',
			examples => [
				{
					question => 'how many cigarettes did I go through this year',
					expect   => {
						table   => 'appointments',
						metric  => 'count',
						filters => [ { column => 'app', op => '=', value => 'cigarette' } ],
					},
				},
			],
			priority   => 50,
			confidence => 0.9,
			read_only  => 1,
			source     => 'fixture',
		},
	];
}

# Validate the rules once, against a fixture that has the tables they name, and
# return the canonical JSON the settings row stores. A failure exits 2: the
# fixture is not a place to hide a drifted rule.
my $RULE_SEED_JSON;
sub rule_seed_json {
	return $RULE_SEED_JSON if defined $RULE_SEED_JSON;
	my ($db, $sql) = build_fixture([ 'appointments' ], 1);
	my ($old_db, $old_sql) = ($CURRENT_DB, $CURRENT_SQL);
	($CURRENT_DB, $CURRENT_SQL) = ($db, $sql);
	my @specs;
	for my $rule (@{ plan_rules() }) {
		my $check = eval { subs::data_plan_rule_validate($rule) };
		my $error = $@;
		$error = $check->{'error'} // 'invalid'
			if !$error && ref $check eq 'HASH' && !$check->{'ok'};
		$error = 'validation_died' unless defined $error && length $error;
		if (!ref $check || !$check->{'ok'}) {
			($CURRENT_DB, $CURRENT_SQL) = ($old_db, $old_sql);
			print STDERR "data eval: seeded rule '$rule->{'name'}' is invalid: "
				. ($error // 'unknown') . "\n";
			exit 2;
		}
		push @specs, $check->{'spec'};
	}
	($CURRENT_DB, $CURRENT_SQL) = ($old_db, $old_sql);
	$RULE_SEED_JSON = JSON::PP->new->canonical->encode(\@specs);
	return $RULE_SEED_JSON;
}

# ---- the golden set ---------------------------------------------------------
# Each entry is a question, the tables its fixture needs, the plan shape the
# planner must produce, and the rows the fixture must return. A `say` entry is a
# question the planner answers itself (a last time or a span) and is compared as
# the exact words. `opts` are extra planner options, such as the earlier user
# line a bare "since dinner?" follows. `gap => 1` is a question the
# deterministic planner is deliberately not allowed to answer yet: it must stay
# undef so the model takes the turn, and the report names it instead of failing.
sub golden_questions {
	return [
		{
			id       => 'count-last-week',
			question => 'how many appointments did I have last week',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			plan     => {
				table  => 'appointments',
				metric => 'count',
				range  => { column => 'timestamp', from => '2026-11-23', to => '2026-11-30' },
			},
			rows => [ { count => 1 } ],
		},
		{
			id       => 'app-filter-this-month',
			question => 'how many music appointments this month',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			plan     => {
				table   => 'appointments',
				metric  => 'count',
				range   => { column => 'timestamp', from => $TS->(2026, 12, 1), to => $TS->(2026, 12, 6, 12) },
				filters => [ { column => 'app', op => '=', value => 'music' } ],
			},
			rows => [ { count => 2 } ],
		},
		{
			id       => 'group-per-app-last-week',
			question => 'how many appointments per app last week',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			plan     => {
				table  => 'appointments',
				metric => 'count',
				range  => { column => 'timestamp', from => '2026-11-23', to => '2026-11-30' },
				group  => ['app'],
			},
			rows => [ { app => 'music', count => 1 } ],
		},
		{
			id       => 'duration-this-week',
			question => 'how much time music this week',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			say      => 'You spent 1h 30m on music this week.',
		},
		# The live transcript: "how many cigarettes have I had since last
		# christmas", "... this year", "when is the last time I had a
		# cigarette", "how long ... vape since christmas" and "how long ...
		# programming since dinner" (plus its follow-up "since dinner?").
		{
			id       => 'count-cigarettes-since-christmas',
			question => 'how many cigarettes have I had since last christmas?',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			plan     => {
				table   => 'appointments',
				metric  => 'count',
				range   => { column => 'timestamp', from => '2025-12-25', to => '2026-12-07' },
				filters => [ { column => 'app', op => '=', value => 'cigarette' } ],
			},
			rows => [ { count => 2 } ],
		},
		{
			id       => 'count-cigarettes-this-year',
			question => 'how many cigarettes have I had this year?',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			plan     => {
				table   => 'appointments',
				metric  => 'count',
				range   => { column => 'timestamp', from => $TS->(2026, 1, 1), to => $TS->(2026, 12, 6, 12) },
				filters => [ { column => 'app', op => '=', value => 'cigarette' } ],
			},
			rows => [ { count => 1 } ],
		},
		{
			id       => 'zero-vapes-yesterday',
			question => 'how many vapes did I have yesterday?',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			plan     => {
				table  => 'appointments',
				metric => 'count',
				range  => { column => 'timestamp', from => '2026-12-05', to => '2026-12-06' },
				filters => [ { column => 'app', op => '=', value => 'vape' } ],
			},
			rows => [ { count => 0 } ],
		},
		# The two seeded rules, each a phrase the built-in planner does not
		# answer: "over the past twelve months" is outside money_spend_plan's
		# own period list, and the two-token count leaves _data_plan_app_noun_count
		# alone. Only the fixture's settings row can produce these answers.
		{
			id       => 'rule-money-trailing-year',
			question => 'how much did I spend on cigarettes over the past twelve months',
			tables   => [],
			action   => 'money',
			expect   => {
				action => 'money',
				params => {
					mode => 'spend', period => 'trailing_year', vendor => 'cigarettes',
				},
			},
		},
		{
			id       => 'rule-count-cigarettes-this-year',
			question => 'how many cigarettes did I go through this year',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			plan     => {
				table   => 'appointments',
				metric  => 'count',
				filters => [ { column => 'app', op => '=', value => 'cigarette' } ],
			},
			rows => [ { count => 1 } ],
		},
		{
			id       => 'last-cigarette',
			question => 'when is the last time I had a cigarette?',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			say      => 'You last had cigarette on December 03, 2026.',
		},
		{
			id       => 'vape-since-christmas',
			question => 'how long have I vaped since christmas?',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			say      => 'You spent 1h 30m on vape since christmas.',
		},
		{
			id       => 'programming-since-dinner',
			question => 'how long have I been programming for since dinner?',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			say      => 'You spent 2h 0m on programming since dinner.',
		},
		{
			id       => 'followup-since-dinner',
			question => 'since dinner?',
			tables   => ['appointments', 'appointments_daily', 'appointments_fts'],
			opts     => { previous_question => 'how long have I spent programming this year?' },
			say      => 'You spent 2h 0m on programming since dinner.',
		},
		{
			id       => 'gap-start-dinner',
			question => 'what time do I usually start dinner?',
			tables   => [],
			gap      => 1,
		},
		{
			id       => 'gap-write',
			question => 'play music this week',
			tables   => [],
			gap      => 1,
		},
	];
}

# ---- running one question ---------------------------------------------------

sub run_one {
	my ($entry) = @_;

	if (!$LIVE) {
		($CURRENT_DB, $CURRENT_SQL) = build_fixture($entry->{'tables'});
	}

	my $t0 = time;
	my ($planned, $plan_error);
	my $money_entry = (($entry->{'action'} // '') eq 'money') ? 1 : 0;
	{
		local $@;
		$planned = eval {
			if ($money_entry) {
				help::money_spend_plan($entry->{'question'});
			}
			else {
				help::data_plan_question(
					$entry->{'question'},
					%{ ref $entry->{'opts'} eq 'HASH' ? $entry->{'opts'} : {} },
				);
			}
		};
		$plan_error = $@ if $@;
	}
	my $plan = (ref $planned eq 'HASH' && ref $planned->{'plan'} eq 'HASH')
		? $planned->{'plan'} : undef;
	my $said = (ref $planned eq 'HASH' && ($planned->{'action'} // '') eq 'say')
		? $planned->{'text'} : undef;
	my $money = (ref $planned eq 'HASH' && ($planned->{'action'} // '') eq 'money')
		? $planned : undef;

	my ($result, $run_error);
	if ($plan) {
		$result = eval { subs::data_query_run($plan) };
		$run_error = $@ if $@;
	}
	my $ms = (time - $t0) * 1000;

	my $actual = {
		plan       => $plan,
		action     => ($money ? 'money' : undef),
		params     => ($money ? $money->{'params'} : undef),
		confidence => (ref $planned eq 'HASH' ? $planned->{'confidence'} : undef),
		say        => $said,
		rows       => ($result && ref $result->{'rows'} eq 'ARRAY' ? $result->{'rows'} : undef),
		ok         => ($result ? 0 + ($result->{'ok'} ? 1 : 0) : undef),
		error      => ($run_error || ($result ? $result->{'error'} : $plan_error)),
	};

	my ($status, $detail);
	if ($LIVE) {
		if (defined $said) {
			$status = 'reported';
			$detail = 'said from the live house; words not asserted';
		}
		elsif ($money) {
			$status = 'reported';
			$detail = 'money action reported from the live house; params not asserted';
		}
		elsif (!$plan) {
			$status = 'gap';
			$detail = 'no plan: left to the model';
		}
		elsif (!$result || !$result->{'ok'}) {
			$status = 'fail';
			$detail = 'query failed: ' . ($actual->{'error'} // 'unknown error');
		}
		else {
			$status = 'reported';
			$detail = 'reported from the live house; value not asserted';
		}
	}
	elsif ($entry->{'gap'}) {
		if ($plan || defined $said) {
			# The gap closed: not a regression, but the report should say so.
			$status = 'gap-closed';
			$detail = 'the planner now answers a question that used to be left to the model';
		}
		else {
			$status = 'gap';
			$detail = 'no plan: left to the model (known gap)';
		}
	}
	elsif ($money_entry) {
		if (!$money) {
			$status = 'fail';
			$detail = $plan_error ? "planner died: $plan_error" : 'no money action';
		}
		else {
			my ($money_ok, $money_diff) = action_matches($entry->{'expect'}, $money);
			if (!$money_ok) {
				$status = 'fail';
				$detail = "money mismatch: $money_diff";
			}
			else {
				$status = 'pass';
				$detail = 'the rule action matches';
			}
		}
	}
	elsif (defined $entry->{'say'}) {
		if (!defined $said) {
			$status = 'fail';
			$detail = $plan_error ? "planner died: $plan_error" : 'no answer';
		}
		elsif ($said ne $entry->{'say'}) {
			$status = 'fail';
			$detail = "answer mismatch: got '$said'";
		}
		else {
			$status = 'pass';
			$detail = 'the said answer matches';
		}
	}
	elsif (!$plan) {
		$status = 'fail';
		$detail = $plan_error ? "planner died: $plan_error" : 'no plan';
	}
	else {
		my ($plan_ok, $plan_diff) = plan_matches($entry->{'plan'}, $plan);
		if (!$plan_ok) {
			$status = 'fail';
			$detail = "plan mismatch: $plan_diff";
		}
		elsif (!$result || !$result->{'ok'}) {
			$status = 'fail';
			$detail = 'query failed: ' . ($actual->{'error'} // 'unknown error');
		}
		else {
			my ($rows_ok, $rows_diff) = rows_match($entry->{'rows'}, $result->{'rows'});
			if (!$rows_ok) {
				$status = 'fail';
				$detail = "answer mismatch: $rows_diff";
			}
			else {
				$status = 'pass';
				$detail = 'plan and answer match';
			}
		}
	}

	return {
		id       => $entry->{'id'},
		question => $entry->{'question'},
		gap      => ($entry->{'gap'} ? 1 : 0),
		status   => $status,
		ms       => 0 + sprintf('%.2f', $ms),
		slow     => ($ms > $BUDGET_MS ? 1 : 0),
		expected => {
			plan   => $entry->{'plan'},
			say    => $entry->{'say'},
			rows   => $entry->{'rows'},
			action => $entry->{'action'},
			expect => $entry->{'expect'},
			gap    => ($entry->{'gap'} ? 1 : 0),
			tables => $entry->{'tables'},
		},
		actual   => $actual,
		detail   => $detail,
	};
}

# Every key the golden entry names must be present and equal. Absent optional
# keys (no filter, no group) are not required to be absent, so a harmless extra
# `filters => []` would still pass; a different value never does.
sub plan_matches {
	my ($expected, $got) = @_;
	return (0, 'the planner returned no plan') unless ref $got eq 'HASH';
	for my $key (sort keys %{ $expected || {} }) {
		my $want = $expected->{$key};
		my $have = $got->{$key};
		if (ref $want) {
			return (0, "$key differs") unless value_matches($want, $have);
		}
		else {
			return (0, "$key is '$have'") unless value_matches($want, $have);
		}
	}
	return (1);
}

# A money action is matched on the action name and every param the entry names.
sub action_matches {
	my ($expected, $got) = @_;
	return (0, 'the planner returned no money action')
		unless ref $got eq 'HASH' && ($got->{'action'} // '') eq 'money';
	my $want_action = $expected->{'action'} // 'money';
	return (0, 'action differs') unless $want_action eq ($got->{'action'} // '');
	my $want = ref $expected->{'params'} eq 'HASH' ? $expected->{'params'} : {};
	my $have = ref $got->{'params'} eq 'HASH' ? $got->{'params'} : {};
	for my $key (sort keys %{$want}) {
		return (0, "$key differs") unless value_matches($want->{$key}, $have->{$key});
	}
	return (1);
}

# Rows are compared as sets: each expected row must match one actual row on every
# key it names. Order is not asserted because a plan without an order clause has
# no promised order.
sub rows_match {
	my ($expected, $actual) = @_;
	return (0, 'the query returned no rows') unless ref $actual eq 'ARRAY';
	my @left = @$actual;
	for my $want (@{ $expected || [] }) {
		my $found;
		for my $i (0 .. $#left) {
			next unless ref $left[$i] eq 'HASH';
			my $ok = 1;
			for my $key (sort keys %$want) {
				unless (value_matches($want->{$key}, $left[$i]{$key})) {
					$ok = 0;
					last;
				}
			}
			if ($ok) {
				$found = $i;
				last;
			}
		}
		return (0, 'no row matches ' . row_text($want)) unless defined $found;
		splice(@left, $found, 1);
	}
	return (1);
}

# Recursive equality that treats a numeric string and a number as equal, which
# is what SQLite hands back for count/sum. A missing value never matches.
sub value_matches {
	my ($want, $have) = @_;
	if (ref $want eq 'HASH') {
		return 0 unless ref $have eq 'HASH';
		for my $key (keys %$want) {
			return 0 unless value_matches($want->{$key}, $have->{$key});
		}
		return 1;
	}
	if (ref $want eq 'ARRAY') {
		return 0 unless ref $have eq 'ARRAY' && @$want == @$have;
		for my $i (0 .. $#$want) {
			return 0 unless value_matches($want->[$i], $have->[$i]);
		}
		return 1;
	}
	return (defined $want ? 0 : 1) unless defined $have;
	return 0 if ref $have;
	if ($want =~ /\A-?\d+(?:\.\d+)?\z/ && $have =~ /\A-?\d+(?:\.\d+)?\z/) {
		return $want == $have ? 1 : 0;
	}
	return "$want" eq "$have" ? 1 : 0;
}

# ---- printing ---------------------------------------------------------------

sub plan_text {
	my ($plan) = @_;
	return 'undef' unless ref $plan eq 'HASH';
	my $text = ($plan->{'table'} // '?') . '/' . ($plan->{'metric'} // '?');
	$text .= '(' . $plan->{'column'} . ')' if defined $plan->{'column'} && length $plan->{'column'};
	if (ref $plan->{'range'} eq 'HASH') {
		my $r = $plan->{'range'};
		$text .= ' range=' . ($r->{'column'} // '?') . ':'
			. ($r->{'from'} // '') . '..' . ($r->{'to'} // '');
	}
	if (ref $plan->{'filters'} eq 'ARRAY' && @{ $plan->{'filters'} }) {
		$text .= ' filters=' . join(',', map {
			($_->{'column'} // '?') . ($_->{'op'} // '=') . ($_->{'value'} // '')
		} @{ $plan->{'filters'} });
	}
	if (ref $plan->{'group'} eq 'ARRAY' && @{ $plan->{'group'} }) {
		$text .= ' group=' . join(',', @{ $plan->{'group'} });
	}
	return $text;
}

sub action_text {
	my ($action) = @_;
	return 'undef' unless ref $action eq 'HASH' && ($action->{'action'} // '') eq 'money';
	my $params = ref $action->{'params'} eq 'HASH' ? $action->{'params'} : {};
	my @parts = map {
		$_ . '=' . (defined $params->{$_} ? $params->{$_} : '')
	} sort keys %{$params};
	return 'money' . (@parts ? '(' . join(',', @parts) . ')' : '');
}

sub row_text {
	my ($row) = @_;
	return 'undef' unless ref $row eq 'HASH';
	return join(' ', map { $_ . '=' . (defined $row->{$_} ? $row->{$_} : 'undef') } sort keys %$row);
}

sub rows_text {
	my ($rows) = @_;
	return 'undef' unless ref $rows eq 'ARRAY' && @$rows;
	return join('; ', map { '{' . row_text($_) . '}' } @$rows);
}

sub answer_text {
	my ($entry) = @_;
	my $actual = $entry->{'actual'} || {};
	if (($entry->{'status'} eq 'gap') || ($entry->{'status'} eq 'gap-closed')) {
		return plan_text($actual->{'plan'});
	}
	return 'say: ' . $actual->{'say'} if defined $actual->{'say'};
	return action_text($actual) if ($actual->{'action'} // '') eq 'money';
	return plan_text($actual->{'plan'}) . ' -> ' . rows_text($actual->{'rows'});
}

sub expected_text {
	my ($entry) = @_;
	return 'gap (undef)' if $entry->{'gap'};
	return 'say: ' . $entry->{'expected'}{'say'} if defined $entry->{'expected'}{'say'};
	return action_text($entry->{'expected'}{'expect'})
		if ($entry->{'expected'}{'action'} // '') eq 'money';
	return plan_text($entry->{'expected'}{'plan'}) . ' -> '
		. rows_text($entry->{'expected'}{'rows'});
}

sub print_table {
	my ($results) = @_;
	print 'DATA QUESTION EVAL (' . ($LIVE ? 'live' : 'fixture') . "), budget ${BUDGET_MS}ms\n";
	printf "%-10s %9s  %-26s %s\n", 'STATUS', 'MS', 'QUESTION', 'PLAN -> ANSWER';
	for my $r (@$results) {
		printf "%-10s %8.2fms  %-26s %s\n",
			$r->{'status'}, $r->{'ms'}, $r->{'id'}, answer_text($r);
		next if $r->{'status'} eq 'pass' || $r->{'status'} eq 'gap';
		print "    expected: ", expected_text($r), "\n"
			if $r->{'status'} ne 'reported' && $r->{'status'} ne 'gap-closed';
		print "    detail:   ", ($r->{'detail'} // ''), "\n";
	}
	my %count;
	$count{ $_->{'status'} }++ for @$results;
	my $slow = grep { $_->{'slow'} } @$results;
	printf "summary: %d questions, %d pass, %d gap, %d gap-closed, %d fail, %d slow\n",
		scalar @$results,
		($count{'pass'} || 0),
		($count{'gap'} || 0),
		($count{'gap-closed'} || 0),
		($count{'fail'} || 0),
		($slow || 0);
	print "note: a known gap is not a failure; it is a question the deterministic planner leaves to the model\n"
		if $count{'gap'};
	return;
}

# ---- main -------------------------------------------------------------------

my $questions = golden_questions();
my @results = map { run_one($_) } @$questions;

my %tally;
$tally{ $_->{'status'} }++ for @results;
my $ms_total = 0;
$ms_total += $_->{'ms'} for @results;
my $summary = {
	total      => scalar @results,
	passed     => ($tally{'pass'} || 0),
	failed     => ($tally{'fail'} || 0),
	gaps       => ($tally{'gap'} || 0),
	gap_closed => ($tally{'gap-closed'} || 0),
	reported   => ($tally{'reported'} || 0),
	slow       => scalar(grep { $_->{'slow'} } @results),
	budget_ms  => $BUDGET_MS,
	ms_total   => 0 + sprintf('%.2f', $ms_total),
};

if ($opt{'json'}) {
	my $json = JSON::PP->new->canonical->pretty->encode({
		generated_at => time,
		mode         => ($LIVE ? 'live' : 'fixture'),
		database     => $DB_LABEL,
		read_only    => 1,
		budget_ms    => $BUDGET_MS,
		summary      => $summary,
		results      => \@results,
	});
	print $json;
}
else {
	print_table(\@results);
}

# A real failure is a wrong plan, a failed query or a missing answer. A known gap
# is the planner's deliberate refusal, so it exits zero; a gap that closed is a
# success too. Live mode asserts nothing about values, only that a plan executes.
exit($summary->{'failed'} ? 1 : 0);

sub usage {
	my ($code) = @_;
	my $text = <<'USAGE';
data_questions_eval.pl - golden questions for the deterministic data planner

  perl scripts/data_questions_eval.pl [--fixture|--live] [--json]
                                      [--budget-ms N] [--help]

  --fixture     (default) build an in-memory fixture with known rows and assert
                the planned answer
  --live        read ./database/jawnos.db with PRAGMA query_only; report plans,
                answers and latency, assert no value, write nothing
  --budget-ms N flag a question slower than N ms (default 500 fixture, 2000 live)
  --json        print the report as one JSON object
  --help        this text

Exit 0 when the fixture assertions pass (known gaps allowed), 1 on a real
failure, 2 on a usage or setup error. Read-only: never writes a database.
USAGE
	my $fh = $code ? \*STDERR : \*STDOUT;
	print $fh $text;
	exit $code;
}
