# tests-for: perl/help.pl lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/DataQuery.pm scripts/data_questions_eval.pl
# covers:    the second round of live data intents. The planner reads "how many
#           <app> <period>" through the appointment layer (singular and plural),
#           including since last christmas and since a bare date; it answers
#           "when was the last time ..." and "how long ... since <event>" itself
#           with a said line, formats a span as Xh Ym, and reuses the previous
#           question's app for a bare "since dinner?". The act route returns such
#           a say as a final line without a model turn, and the verb route treats
#           a read whose speech says it could not answer as a failure that is
#           neither terminal nor cached.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Time::Local qw(timegm);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

require './perl/help.pl';

subs::preload($_) for qw(
	guide_turn_open guide_turn_result guide_turn_prune
	cache_get cache_set cache_delete
	db_select_simple db_query update_database
	setting_setter rightNow device_setter
	voice_funnel_resolve clock_zone_house clock_zone_text
	ai_role_thinking_effective render_in_subprocess
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'data-intents-2-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::db_query('delete from cache where app = ? and context = ?', '__president', 'guide_answer');

my $DEVICE = 'data-intents-2-test';

# ---- the catalog and appointment layer as this test knows them --------------
my %CATALOG_SEARCH = (
	appointments => [
		{ table => 'appointments',       column => undef, match => 'table', score => 100 },
		{ table => 'appointments_daily', column => undef, match => 'table', score => 90 },
	],
);
my %CATALOG_TABLE = (
	appointments => {
		name    => 'appointments',
		columns => [
			{ name => 'app' }, { name => 'timestamp' },
			{ name => 'stop_timestamp' }, { name => 'data' },
		],
	},
	appointments_daily => {
		name    => 'appointments_daily',
		columns => [ { name => 'day' }, { name => 'app' }, { name => 'total_ms' } ],
	},
);

# 2026-12-06 is a Sunday, so this week opens on 2026-11-30 and this year on
# 2026-01-01; last christmas is 2025-12-25.
sub fake_bounds {
	my ($unit, $now, $week_start) = @_;
	$now = ts(2026, 12, 6, 12, 0, 0) unless defined $now;
	$week_start = 0 unless defined $week_start;
	my @t = gmtime(int($now / 1000));
	my $day = 86_400_000;
	my $base = timegm(0, 0, 0, $t[3], $t[4], $t[5]) * 1000;
	return ($base, $base + $day, 0) if $unit eq 'day';
	if ($unit eq 'week') {
		my $back = ($t[6] - $week_start + 7) % 7;
		my $begin = $base - $back * $day;
		return ($begin, $begin + 7 * $day, 0);
	}
	return (timegm(0, 0, 0, 1, $t[4], $t[5]) * 1000,
		(timegm(0, 0, 0, 1, 0, $t[5] + 1) * 1000), 0) if $unit eq 'month' && $t[4] == 11;
	return (timegm(0, 0, 0, 1, $t[4], $t[5]) * 1000,
		timegm(0, 0, 0, 1, $t[4] + 1, $t[5]) * 1000, 0) if $unit eq 'month';
	return (timegm(0, 0, 0, 1, 0, $t[5]) * 1000,
		timegm(0, 0, 0, 1, 0, $t[5] + 1) * 1000, 0) if $unit eq 'year';
	return ($base, $base + $day, 0);
}

my @MONTH = qw(January February March April May June July August September October November December);

# A fake typed engine: it answers the shapes the planner runs, so a last-time or
# a span can be formatted without a real database.
our $LAST_QUERY_PLAN;
sub fake_query {
	my ($plan) = @_;
	$LAST_QUERY_PLAN = $plan;
	my $table = $plan->{'table'} // '';
	my $metric = $plan->{'metric'} // '';
	if ($table eq 'appointments_daily' && ref $plan->{'group'} eq 'ARRAY' && @{$plan->{'group'}}) {
		return { ok => 1, columns => ['app', 'sum_total_ms'], rows => [], row_count => 0 }
			if $main::DAILY_EMPTY;
		return { ok => 1, columns => ['app', 'sum_total_ms'], rows => [
			{ app => 'programming', sum_total_ms => 334620000 },
			{ app => 'music', sum_total_ms => 36000000 },
		], row_count => 2 };
	}
	if ($table eq 'appointments' && $metric eq 'duration'
		&& ref $plan->{'group'} eq 'ARRAY' && @{$plan->{'group'}}) {
		return { ok => 1, columns => ['app', 'duration_ms'], rows => [
			{ app => 'programming', duration_ms => 334620000 },
			{ app => 'music', duration_ms => 36000000 },
		], row_count => 2 };
	}
	if ($table eq 'appointments' && $metric eq 'rows') {
		my ($app) = map { $_->{'value'} } grep { ($_->{'column'} // '') eq 'app' } @{ $plan->{'filters'} || [] };
		my $asc = (($plan->{'order'} || {})->{'dir'} // '') eq 'asc';
		my $stamp = $asc ? ts(2026, 12, 20, 15, 0, 0)
			: (($app // '') eq 'dinner' ? ts(2026, 12, 5, 18, 0, 0) : ts(2026, 12, 3, 9, 0, 0));
		if (defined $plan->{'range'} && defined $plan->{'range'}{'from'} && $stamp < $plan->{'range'}{'from'}) {
			return { ok => 1, columns => ['app', 'timestamp', 'stop_timestamp'], rows => [], row_count => 0 };
		}
		my %row = (app => $app, timestamp => $stamp);
		$row{'stop_timestamp'} = ts(2026, 12, 5, 18, 30, 0) if ($app // '') eq 'dinner';
		return { ok => 1, columns => [ 'app', 'timestamp', 'stop_timestamp' ], rows => [ \%row ], row_count => 1 };
	}
	if ($table eq 'appointments' && $metric eq 'duration') {
		return { ok => 1, columns => ['duration_ms'], rows => [ { duration_ms => 7_200_000 } ], row_count => 1 };
	}
	if ($table eq 'appointments_daily') {
		return { ok => 1, columns => ['sum_total_ms'], rows => [ { sum_total_ms => 5_400_000 } ], row_count => 1 };
	}
	return { ok => 0, error => 'unexpected plan' };
}

sub plan {
	my ($question, %opts) = @_;
	local *subs::rightNow = sub { ts(2026, 12, 6, 12, 0, 0) };
	local *subs::period_bounds = sub { return fake_bounds(@_) };
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_text = sub {
		my ($ms, $zone, $format) = @_;
		my @t = gmtime(int($ms / 1000));
		return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3])
			if !defined $format || $format eq '%Y-%m-%d';
		return sprintf('%s %02d, %04d', $MONTH[$t[4]], $t[3], $t[5] + 1900);
	};
	local *subs::data_query_run = sub { return fake_query(@_) };
	local *subs::data_catalog_search = sub {
		my ($word) = @_;
		return $CATALOG_SEARCH{ lc($word // '') } || [];
	};
	local *subs::data_catalog_table = sub {
		my ($table) = @_;
		return $CATALOG_TABLE{$table};
	};
	local *subs::data_catalog_column = sub {
		my ($table, $column) = @_;
		my $spec = $CATALOG_TABLE{$table} or return undef;
		my ($col) = grep { ($_->{'name'} // '') eq $column } @{ $spec->{'columns'} };
		return undef unless $col;
		return { %$col, table => $table };
	};
	local *subs::appointment_names = sub {
		return { music => 1, programming => 1, cigarette => 1, vape => 1, dinner => 1, walk => 1 };
	};
	local *subs::guide_resolve_target = sub {
		my ($text) = @_;
		return { ok => 1, target => { app => 'brian_coulbeck', name => 'Brian Coulbeck' } }
			if lc($text // '') eq 'brian';
		return { ok => 0, reason => 'none' };
	};
	local *subs::guide_aka_read = sub { {} };
	local *subs::guide_aliases_read = sub { {} };
	local *subs::guide_name_normalize = sub {
		my ($text) = @_;
		my $s = lc(defined $text ? "$text" : '');
		$s =~ s/[^\p{L}\p{N}]+//g;
		return $s;
	};
	local *subs::unformat_name = sub {
		my ($name) = @_;
		my $s = lc(defined $name ? "$name" : '');
		$s =~ s/\s+/_/g;
		$s =~ s/_+/_/g;
		$s =~ s/^_+|_+$//g;
		return $s;
	};
	return help::data_plan_question($question, %opts);
}

# ---- a count on an appointment app, singular or plural ---------------------
{
	my $got = plan('how many cigarettes have I had since last christmas?');
	ok($got, 'a plural app noun plans a count');
	my $p = $got->{'plan'} || {};
	is($p->{'table'}, 'appointments', 'the count reads appointments, never an invented table');
	is($p->{'metric'}, 'count', 'the metric is count');
	is_deeply($p->{'filters'}, [ { column => 'app', op => '=', value => 'cigarette' } ],
		'cigarettes resolves to the cigarette app');
	is_deeply($p->{'range'}, { column => 'timestamp', from => '2025-12-25', to => '2026-12-07' },
		'since last christmas starts on the most recent past 25 December');
}
{
	my $got = plan('how many cigarettes have I had this year?');
	is_deeply($got->{'plan'}{'range'}, {
		column => 'timestamp',
		from   => '' . timegm(0, 0, 0, 1, 0, 2026) * 1000,
		to     => '' . ts(2026, 12, 6, 12, 0, 0),
	}, 'this year runs from 1 January to now, not to next January');
}

# A future-dated appointment is not already "this year": the running period
# ends now, while the trailing year still reaches back into December 2025.
my @CIGARETTE_ROWS = (
	{ app => 'cigarette', date => '2025-12-15' },
	{ app => 'cigarette', date => '2026-06-01' },
	{ app => 'cigarette', date => '2026-12-20' },
);
# A plan bound is an exact instant for a running period and an ISO date for a
# whole calendar period; compare the fixture's days against the bound's day.
sub bound_day {
	my ($value) = @_;
	return $value if $value =~ /^\d{4}-\d{2}-\d{2}$/;
	my @t = gmtime(int($value / 1000));
	return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
}
sub rows_in_range {
	my ($got, $app) = @_;
	my $range = ($got->{'plan'} || {})->{'range'} || {};
	return 0 unless defined $range->{'from'} && defined $range->{'to'};
	my $from = bound_day($range->{'from'});
	my $to = bound_day($range->{'to'});
	return scalar grep {
		$_->{'app'} eq $app
			&& $_->{'date'} ge $from
			&& $_->{'date'} le $to
	} @CIGARETTE_ROWS;
}
{
	my $this = plan('how many cigarettes have I had this year?');
	is(rows_in_range($this, 'cigarette'), 1,
		'a future appointment is excluded from this year');
}
{
	my $trail = plan('how many cigarettes have I had in the last year?');
	ok($trail, 'the trailing-year question plans');
	is(rows_in_range($trail, 'cigarette'), 2,
		'the trailing year includes the December 2025 row and the past 2026 row, not the future one');
}
{
	my $got = plan('how many vapes did I have this month?');
	is_deeply($got->{'plan'}{'filters'}, [ { column => 'app', op => '=', value => 'vape' } ],
		'vapes plural resolves to the vape app');
}
{
	my $got = plan('how many cigarettes have I had since 2025-11-01?');
	is_deeply($got->{'plan'}{'range'}, { column => 'timestamp', from => '2025-11-01', to => '2026-12-07' },
		'a bare since date starts the range at that date');
}
is(plan('how many laundry items since last christmas?'), undef,
	'a noun that names no app stays with the model');

# ---- the last time an app ran ----------------------------------------------
{
	my $got = plan('when is the last time I had a cigarette?');
	is($got->{'action'}, 'say', 'the last time is a said answer');
	is($got->{'text'}, 'You last had cigarette on December 03, 2026.',
		'the latest past row is spoken in the house zone');
	is($LAST_QUERY_PLAN->{'metric'}, 'rows', 'the last-time read is a rows plan');
	is($LAST_QUERY_PLAN->{'limit'}, 1, 'it reads one row');
	is_deeply($LAST_QUERY_PLAN->{'order'}, { column => 'timestamp', dir => 'desc' },
		'newest first');
	is_deeply($LAST_QUERY_PLAN->{'filters'}, [ { column => 'app', op => '=', value => 'cigarette' } ],
		'the app filters the read');
}
{
	my $got = plan('when did I last smoke a cigarette?');
	is($got->{'text'}, 'You last had cigarette on December 03, 2026.',
		'when did I last <verb> <app> is the same read');
}
is(plan('when did I last use a thingamajig?'), undef,
	'a last-time question naming no known app stays with the model');
is(plan('when is the last time dorinda hoornweg smoked a cigarette?'), undef,
	'a last-time question naming a person stays with the model: the app-only read would drop her');
{
	my $got = plan('when was the last cigarette?');
	is($got && $got->{'text'}, 'You last had cigarette on December 03, 2026.',
		'the bare "when was the last <app>" shape reads the same row');
}

# ---- the next time -------------------------------------------------------------
{
	my $got = plan('how long do I have til seeing Brian?');
	is($got && $got->{'action'}, 'say', 'the next-appointment count is a said answer');
	like($got && $got->{'text'}, qr/^Your next appointment with Brian Coulbeck is /,
		'...naming the person it resolved');
	like($got && $got->{'text'}, qr/in 14 days\.$/,
		'...with the wait computed (Dec 6 noon to Dec 20 3pm)');
	is($LAST_QUERY_PLAN->{'order'}{'dir'}, 'asc', 'the next read is soonest first');
}
{
	my $got = plan('when is my next dinner?');
	like($got && $got->{'text'}, qr/^Your next appointment for dinner is /, 'an app tail reads by app');
}
{
	my $got = plan('how long til i see brian?');
	like($got && $got->{'text'}, qr/^Your next appointment with Brian Coulbeck is /,
		'the i-see shape strips before resolving');
	like($got && $got->{'text'}, qr/in 14 days\.$/, '...with the same computed wait');
}
is(plan('how long until I see Brian and Carol?'), undef,
	'a tail naming two people stays with the model');

# ---- a period summary ------------------------------------------------------------
{
	my $got = plan('how would you summarize this week?');
	is($got && $got->{'action'}, 'say', 'a summary is a said answer, not four failed data plans');
	is($got && $got->{'text'},
		'This week you spent most time on programming (92h 57m), then music (10h 0m).',
		'the week grouped per app from the day rollup');
}
{
	# The rollup is per-machine and never syncs: a machine whose rollup was
	# never built (the laptop's is empty) groups the raw log instead of
	# reporting an empty week.
	local $main::DAILY_EMPTY = 1;
	my $got = plan('how would you summarize this week?');
	is($got && $got->{'text'},
		'This week you spent most time on programming (92h 57m), then music (10h 0m).',
		'an empty day rollup falls back to the raw grouped log');
}

# ---- a span: the whole-day rollup and a since-event raw read ---------------
{
	my $got = plan('how long have I spent programming this week?');
	is($got->{'action'}, 'say', 'a whole-day span is a said answer');
	is($got->{'text'}, 'You spent 1h 30m on programming this week.',
		'the daily rollup sums to Xh Ym');
	is($LAST_QUERY_PLAN->{'table'}, 'appointments_daily', 'a whole-day span reads the rollup');
	is($LAST_QUERY_PLAN->{'metric'}, 'sum', 'the rollup is summed');
	is($LAST_QUERY_PLAN->{'column'}, 'total_ms', 'the summed column is total_ms');
}
{
	my $got = plan('how long have I been programming for since dinner?');
	is($got->{'action'}, 'say', 'a since-event span is a said answer');
	is($got->{'text'}, 'You spent 2h 0m on programming since dinner.',
		'the raw-log span from dinner to now is spoken');
	is($LAST_QUERY_PLAN->{'table'}, 'appointments', 'a since-event span reads the raw log');
	is($LAST_QUERY_PLAN->{'metric'}, 'duration', 'it uses the duration metric');
	is_deeply($LAST_QUERY_PLAN->{'filters'}, [ { column => 'app', op => '=', value => 'programming' } ],
		'the target app filters the raw read');
	is($LAST_QUERY_PLAN->{'range'}{'from'}, ts(2026, 12, 5, 18, 30, 0),
		'a closed dinner anchors at its stop');
	is($LAST_QUERY_PLAN->{'range'}{'to'}, ts(2026, 12, 6, 12, 0, 0),
		'and closes at now');
}
{
	my $got = plan('how long have I vaped since christmas?');
	is($got->{'text'}, 'You spent 1h 30m on vape since christmas.',
		'a gerund resolves to the app and the calendar period is used');
}
is(plan('how long have I been programming since laundry?'), undef,
	'a since-event naming no known app stays with the model');

{
	my $got = plan('how long have I been programming since dinner ended?');
	is($got->{'action'}, 'say', 'a since-an-event-ended span is a said answer');
	is($got->{'text'}, 'You spent 2h 0m on programming since dinner ended.',
		'the span is spoken from the dinner stop');
	is($LAST_QUERY_PLAN->{'range'}{'from'}, ts(2026, 12, 5, 18, 30, 0),
		'the range opens at the latest dinner stop, not its start');
}
{
	my $got = plan('just since dinner ended please',
		previous_question => 'how long have I spent programming this year?');
	is($got->{'text'}, 'You spent 2h 0m on programming since dinner ended.',
		'a just-since-ended follow-up reuses the previous app and the stop anchor');
	is($LAST_QUERY_PLAN->{'range'}{'from'}, ts(2026, 12, 5, 18, 30, 0),
		'and opens at the dinner stop');
}

# ---- a bare follow-up reuses the previous question -------------------------
{
	my $got = plan('since dinner?',
		previous_question => 'how long have I spent programming this year?');
	is($got->{'action'}, 'say', 'a bare since-event follow-up is a said answer');
	is($got->{'text'}, 'You spent 2h 0m on programming since dinner.',
		'it reuses the previous question\'s app');
	is_deeply($LAST_QUERY_PLAN->{'filters'}, [ { column => 'app', op => '=', value => 'programming' } ],
		'and measures that app from the event');
}
is(plan('since dinner?'), undef, 'a follow-up with no previous question is not planned');

# ---- "how much time was that?" repeats the previous span -----------------
{
	my $got = plan('how much time was that?',
		previous_question => 'how much time did I spend on a walk this month?');
	is($got->{'action'}, 'say', 'a bare duration follow-up is a said answer');
	is($got->{'text'}, 'You spent 1h 30m on walk this month.',
		'it reuses the previous app and period');
	is_deeply($LAST_QUERY_PLAN->{'filters'}, [ { column => 'app', op => '=', value => 'walk' } ],
		'the walk app filters the read');
}
{
	my $got = plan('how long was that?',
		previous_question => 'how long have I been programming since dinner?');
	is($got->{'text'}, 'You spent 2h 0m on programming since dinner.',
		'a duration follow-up after a since-span repeats the since answer');
}
{
	my $got = plan('what was the duration?',
		previous_question => 'how much time did I spend on a walk this month?');
	is($got->{'text'}, 'You spent 1h 30m on walk this month.',
		'the duration question is the same follow-up');
}
is(plan('how much time was that?'), undef,
	'a duration follow-up with no previous question is not planned');
is(plan('how much time was that?', previous_question => 'hello there'), undef,
	'a previous question with no app or period is not planned');

# ---- the span formatter ----------------------------------------------------
is(help::_data_plan_duration_text(0), '0h 0m', 'zero is 0h 0m');
is(help::_data_plan_duration_text(3_600_000), '1h 0m', 'a whole hour keeps its minutes');
is(help::_data_plan_duration_text(5_400_000), '1h 30m', 'a half hour reads as 1h 30m');
is(help::_data_plan_duration_text(90_000), '0h 1m', 'a short span reads as 0h 1m');

# ---- the act route: a said answer is final, a plan goes to the browser -----
{
	package DataIntentsTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

sub act {
	my ($question, $auto, $model_text) = @_;
	my $model_calls = 0;
	my $c = DataIntentsTestController->new(param => {
		model      => 'test-model',
		topic      => '',
		context    => '{}',
		page       => '',
		transcript => encode_json([ { role => 'user', content => $question } ]),
	});
	{
		local *subs::rightNow = sub { 1_800_000_000_000 };
		local *subs::device_setter = sub { $DEVICE };
		local *subs::setting_grabber = sub { undef };
		local *subs::ai_role_thinking_effective = sub { 0 };
		local *subs::guide_turn_prune = sub { 0 };
		local *subs::voice_funnel_resolve = sub { { ok => 0 } };
		local *subs::clock_zone_house = sub { 'UTC' };
		local *subs::clock_zone_text = sub { 'Sunday, December 06 2026, 12:00pm UTC' };
		local *help::actions_prompt = sub { '' };
		local *help::prompt_tool_set = sub { undef };
		local *help::live_verb_names = sub { { say => 1, data => 1 } };
		local *help::binding_verb_names = sub { [] };
		local *help::data_plan_question = sub { $auto };
		local *Manager::guide_resolve_action = sub { $_[0] };
		local *subs::render_in_subprocess = sub {
			my ($cc, $job, $cb) = @_;
			$model_calls++;
			$cb->($cc, { text => $model_text, thinking => '' });
		};
		Manager::action_34818($c);
	}
	return ($c->{'rendered'}, $model_calls);
}

{
	my $say = { action => 'say', text => 'You last had cigarette on December 03, 2026.', final => 1 };
	my ($out, $calls) = act('when is the last time I had a cigarette?', $say,
		'{"action":"say","text":"the model answered"}');
	is($out->{'action'}{'action'}, 'say', 'a said planner answer is a say');
	is($out->{'action'}{'text'}, $say->{'text'}, 'the planner text reaches the browser');
	is($out->{'final'}, 1, 'and is marked final');
	is($calls, 0, 'the model is not called');
	my $row = subs::db_query('select * from guide_turn where uuid = ?', $out->{'turn'})->hashes->[0];
	is($row->{'path'}, 'intent', 'the said turn records path intent');
	is($row->{'action'}, 'say', 'it records the say action');
	is($row->{'action_ok'}, '1', 'a said answer is recorded ok');
	is($row->{'answer'}, $say->{'text'}, 'the said text is on the turn');
}
{
	my $plan = {
		table  => 'appointments', metric => 'count',
		filters => [ { column => 'app', op => '=', value => 'cigarette' } ],
		range  => { column => 'timestamp', from => '2025-12-25', to => '2026-12-07' },
	};
	my ($out, $calls) = act('how many cigarettes since last christmas?',
		{ plan => $plan, confidence => 0.85 },
		'{"action":"say","text":"the model answered"}');
	is($out->{'action'}{'action'}, 'data', 'a count plan goes to the browser as data');
	is($out->{'action'}{'table'}, 'appointments', 'the count plan reaches the browser');
	is($calls, 0, 'a confident plan does not call the model');
}

# ---- the failure guard and the cache --------------------------------------
ok(Manager::_guide_observation_failed('I could not read the accounts.'),
	'a could-not line is a failure');
ok(Manager::_guide_observation_failed("Your records don't show a cigarette."),
	'a no-record line is a failure');
ok(Manager::_guide_observation_failed('Nothing found.'), 'nothing found is a failure');
ok(Manager::_guide_observation_failed('No such command.'), 'no such is a failure');
ok(!Manager::_guide_observation_failed('You have $42.00 available.'),
	'a real answer is not a failure');
ok(!Manager::_guide_observation_failed('Read the appointments table: 1 row.'),
	'a data observation is not a failure');
ok(!Manager::_guide_observation_failed('Read the appointments table: 1 row. count | 0'),
	'a zero count is an answer, not a no-record failure');

sub clear_cache {
	subs::db_query('delete from cache where app = ? and context = ?', '__president', 'guide_answer');
}

{
	package DataIntentsVerbController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

sub run_verb {
	my ($action, $turn, $reply) = @_;
	my $c = DataIntentsVerbController->new(param => {
		action => encode_json($action),
		turn   => defined $turn ? $turn : '',
		app    => '',
	});
	{
		local $subs::device = $DEVICE;
		local *subs::rightNow = sub { 1_800_000_000_000 };
		local *subs::device_setter = sub { $DEVICE };
		local *Manager::guide_verb_execute = sub { return $reply };
		local *Manager::app_action_execute = sub { return $reply };
		Manager::action_36856($c);
	}
	return $c->{'rendered'} || {};
}

{
	clear_cache();
	my $question = 'how much did I spend on cigarettes in 2026?';
	my $turn = subs::guide_turn_open({
		surface => 'act',
		device  => $DEVICE,
		question => $question,
	});
	my $ckey = Manager::_guide_answer_key($question, 'act', '', $DEVICE);
	{
		local $subs::device = $DEVICE;
		local *subs::rightNow = sub { 1_800_000_000_000 };
		subs::cache_set(
			{
				app => '__president', context => 'guide_answer',
				subcontext => Manager::_guide_answer_subcontext($ckey),
			},
			{ answer => 'You spent $99.00.', question => $question, expires => 1_800_000_030_000 }
		);
	}
	my $verb = run_verb(
		{ action => 'money', mode => 'spend', period => 'year', vendor => 'cigarettes' },
		$turn,
		{ ok => 1, speech => 'I could not read the accounts.' },
	);
	is($verb->{'ok'}, 0, 'a read that says it could not answer is ok=0');
	ok(!$verb->{'terminal'}, 'and is not terminal, so the model can try again');
	{
		local $subs::device = $DEVICE;
		my $cached = subs::cache_get({
			app => '__president', context => 'guide_answer',
			subcontext => Manager::_guide_answer_subcontext($ckey),
		});
		ok(!defined $cached, 'the failure clears the cached answer for its key');
	}
	my $row = subs::db_query('select * from guide_turn where uuid = ?', $turn)->hashes->[0];
	is($row->{'action_ok'}, '0', 'the ledger records the failed read');
	is($row->{'outcome'}, 'failed', 'and its outcome');
}

done_testing();
