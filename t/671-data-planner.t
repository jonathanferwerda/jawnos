# tests-for: perl/help.pl lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/DataQuery.pm lib/JawnOS/Domain/DataCatalog.pm
# covers:    The deterministic question->plan planner and the fast path that uses
#           it. data_plan_question turns a clear analytical question into the
#           plan DataQuery accepts - a count on appointments with a period range
#           and an optional app filter or app grouping, a summed total_ms on the
#           daily rollup when that table exists, and a plain count on another
#           catalogued table that carries a time column. It refuses a write, an
#           unclear or tied entity, a question with no period or two periods,
#           and a duration question whose rollup is absent. A steps question
#           reads schema.sql's steps_daily view (an average of a day's summed
#           readings, or a period's total) for the whole person, and
#           steps_per_session filtered by the session app when it names an
#           activity ("on my walk", "per walk"); an unknown activity is refused.
#           Neither view is invented when absent. The act controller
#           answers a confident plan with the `data` action and writes one
#           surface act / path data turn; a low-confidence result still reaches
#           the model.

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
	guide_turn_open update_database
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'data-planner-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');

# ---- the catalog as this test knows it -------------------------------------
# The planner only ever consumes what DataCatalog says, so a small stub is the
# whole authority here: no database, no PRAGMA, no invented name.
my $DAILY_PRESENT = 1;
my %CATALOG_SEARCH = (
	# The live schema has the rollup and the FTS shadow tables, so a search for
	# "appointments" returns them too. The planner must still pick the exact name.
	appointments => [
		{ table => 'appointments',       column => undef, match => 'table', score => 100 },
		{ table => 'appointments_daily', column => undef, match => 'table', score => 90 },
		{ table => 'appointments_fts',   column => undef, match => 'table', score => 90 },
	],
	appointment  => [ { table => 'appointments', column => undef, match => 'synonym', score => 85 } ],
	music        => [ { table => 'websockets',   column => undef, match => 'synonym', score => 85 } ],
	notes        => [ { table => 'notes',        column => undef, match => 'table',   score => 100 } ],
	fts          => [ { table => 'appointments_fts', column => undef, match => 'table', score => 90 } ],
);
my %CATALOG_TABLE = (
	appointments => {
		name => 'appointments',
		columns => [ { name => 'app' }, { name => 'timestamp' }, { name => 'data' } ],
	},
	notes => {
		name => 'notes',
		columns => [ { name => 'timestamp' }, { name => 'text' } ],
	},
	appointments_daily => {
		name => 'appointments_daily',
		columns => [ { name => 'day' }, { name => 'app' }, { name => 'total_ms' } ],
	},
	steps_daily => {
		name => 'steps_daily',
		columns => [ { name => 'day' }, { name => 'steps' }, { name => 'readings' }, { name => 'last_ts' } ],
	},
	steps_per_session => {
		name => 'steps_per_session',
		columns => [
			{ name => 'session_app' }, { name => 'session_uuid' },
			{ name => 'session_start' }, { name => 'session_stop' },
			{ name => 'session_day' }, { name => 'steps' }, { name => 'readings' },
			{ name => 'duration_ms' }, { name => 'rate_per_min' },
			{ name => 'estimated_steps' }, { name => 'steps_best' },
			{ name => 'estimated' },
		],
	},
);

# The duration branch now runs its own query and says the span, so the stub in
# plan() returns whatever the current test sets here.
my $STEPS_PRESENT = 1;
our $DATA_QUERY_REPLY = { ok => 0, error => 'no query reply set' };
our $LAST_QUERY_PLAN;

# A fixed, UTC calendar for the stubbed period_bounds: 2026-12-06 is a Sunday,
# so "this week" (Monday start) opens on 2026-11-30 and "last week" on
# 2026-11-23.
sub fake_bounds {
	my ($unit, $now, $week_start) = @_;
	$now = ts(2026, 12, 6, 12, 0, 0) unless defined $now;
	$week_start = 0 unless defined $week_start;
	my @t = gmtime(int($now / 1000));
	my $day = 86400 * 1000;
	my $base = timegm(0, 0, 0, $t[3], $t[4], $t[5]) * 1000;
	return ($base, $base + $day, 0) if $unit eq 'day';
	if ($unit eq 'week') {
		my $back = ($t[6] - $week_start + 7) % 7;   # gmtime wday: 0 Sunday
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

sub plan {
	my ($question, %opts) = @_;
	local *subs::rightNow = sub { ts(2026, 12, 6, 12, 0, 0) };
	local *subs::period_bounds = sub { return fake_bounds(@_) };
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_text = sub {
		my ($ms) = @_;
		my @t = gmtime(int($ms / 1000));
		return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
	};
	local *subs::data_query_run = sub {
		my ($plan) = @_;
		$LAST_QUERY_PLAN = $plan;
		return $DATA_QUERY_REPLY;
	};
	local *subs::data_catalog_search = sub {
		my ($word) = @_;
		return $CATALOG_SEARCH{ lc($word // '') } || [];
	};
	local *subs::data_catalog_table = sub {
		my ($table) = @_;
		return undef if !$DAILY_PRESENT && $table eq 'appointments_daily';
		return undef if !$STEPS_PRESENT && ($table eq 'steps_daily' || $table eq 'steps_per_session');
		my $spec = $CATALOG_TABLE{$table} or return undef;
		return $spec;
	};
	# The appointment layer's own membership and the Guide's name comparison,
	# stubbed so the planner test does not read the live settings table.
	local *subs::appointment_names = sub { { music => 1, programming => 1 } };
	local *subs::guide_aka_read = sub { { programming => [ 'code', 'prog' ] } };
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

# ---- a count on appointments over a period ---------------------------------
{
	my $got = plan('how many appointments did I have last week');
	ok($got, 'a clear appointment count gets a plan');
	is($got->{'confidence'}, 0.9, 'an exact table, count metric and period are high confidence');
	my $p = $got->{'plan'} || {};
	is($p->{'table'}, 'appointments', 'the table is appointments');
	is($p->{'metric'}, 'count', 'the metric is count');
	is_deeply($p->{'range'}, { column => 'timestamp', from => '2026-11-23', to => '2026-11-30' },
		'last week is a timestamp range of ISO dates');
	ok(!$p->{'filters'}, 'no app is named');
	ok(!$p->{'group'}, 'no grouping is asked for');
}

# ---- the rollup and FTS furniture do not steal an exact table name ---------
# The live schema has appointments_daily and the appointments_fts shadow tables,
# so the search for "appointments" returns all three. The exact name must win,
# the FTS names must be ignored, and a duration question must still read the
# rollup (the duration block below).
{
	my $got = plan('how many appointments did I have last week');
	is($got->{'plan'}{'table'}, 'appointments',
		'an exact table name beats the rollup and the FTS shadow tables');
	isnt($got->{'plan'}{'table'}, 'appointments_fts',
		'an FTS shadow name is never chosen');
}
{
	local *subs::data_catalog_search = sub {
		my ($word) = @_;
		return $CATALOG_SEARCH{ lc($word // '') } || [];
	};
	is_deeply([ help::_data_plan_entity('fts') ], [],
		'an FTS-only token names no entity');
}

# ---- a named app becomes a filter ------------------------------------------
{
	my $got = plan('how many music appointments this month');
	ok($got, 'a named app still plans');
	my $p = $got->{'plan'} || {};
	is($p->{'table'}, 'appointments', 'the entity is still appointments');
	is_deeply($p->{'filters'}, [ { column => 'app', op => '=', value => 'music' } ],
		'music filters the app column');
	is_deeply($p->{'range'}, {
		column => 'timestamp',
		from   => '' . timegm(0, 0, 0, 1, 11, 2026) * 1000,
		to     => '' . ts(2026, 12, 6, 12, 0, 0),
	}, 'this month runs from the 1st to now, not to the next month');
}

# A future-dated appointment is not already "this year": the running period
# ends now, while the trailing year still reaches back into December 2025.
my @MUSIC_ROWS = (
	{ app => 'music', date => '2025-12-15' },
	{ app => 'music', date => '2026-06-01' },
	{ app => 'music', date => '2026-12-20' },
);
# A running period's bound is an exact instant; compare on its day.
sub bound_day {
	my ($value) = @_;
	return $value if $value =~ /^\d{4}-\d{2}-\d{2}$/;
	my @t = gmtime(int($value / 1000));
	return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
}
sub music_rows_in_range {
	my ($got) = @_;
	my $range = ($got->{'plan'} || {})->{'range'} || {};
	return 0 unless defined $range->{'from'} && defined $range->{'to'};
	my $from = bound_day($range->{'from'});
	my $to = bound_day($range->{'to'});
	return scalar grep {
		$_->{'app'} eq 'music'
			&& $_->{'date'} ge $from
			&& $_->{'date'} le $to
	} @MUSIC_ROWS;
}
{
	my $this = plan('how many music appointments this year');
	ok($this, 'a this-year count plans');
	is(music_rows_in_range($this), 1,
		'a future appointment is excluded from this year');
}
{
	my $trail = plan('how many music appointments in the last year');
	ok($trail, 'a trailing-year count plans');
	is(music_rows_in_range($trail), 2,
		'the trailing year includes the December 2025 row and the past 2026 row, not the future one');
}

# ---- an unknown app is left to the model -----------------------------------
# A filter naming no appointment/app the house knows can only read zero rows,
# so the planner refuses the whole question rather than answer it confidently.
is(plan('how many laundry appointments this month'), undef,
	'an app the house does not know is not planned');
is(plan('how much time laundry this week'), undef,
	'an unknown duration app is not planned');

# ---- an aka resolves to the app it names -----------------------------------
{
	$DATA_QUERY_REPLY = {
		ok => 1, columns => ['sum_total_ms'],
		rows => [ { sum_total_ms => 3_600_000 } ], row_count => 1,
	};
	my $got = plan('how much time code this week');
	ok($got, 'an aka for a real app is answered');
	like($got->{'text'}, qr/\bon programming\b/, 'code resolves to programming');
}

# ---- per app asks for the app grouping -------------------------------------
{
	my $got = plan('how many appointments per app last week');
	ok($got, 'a per-app count plans');
	is_deeply($got->{'plan'}{'group'}, ['app'], 'per app groups by app');
}

# ---- an explicit "here"/"this app" uses the window app ---------------------
{
	my $got = plan('how many appointments here last week', app => 'music');
	ok($got, 'a window-scoped count plans');
	is_deeply($got->{'plan'}{'filters'}, [ { column => 'app', op => '=', value => 'music' } ],
		'here means the window app');
}

# ---- a duration question maps to the daily rollup --------------------------
{
	$DAILY_PRESENT = 1;
	$DATA_QUERY_REPLY = {
		ok => 1, columns => ['sum_total_ms'],
		rows => [ { sum_total_ms => 5_400_000 } ], row_count => 1,
	};
	$LAST_QUERY_PLAN = undef;
	my $got = plan('how much time programming this week');
	ok($got, 'a duration question is answered when the rollup exists');
	is($got->{'action'}, 'say', 'a duration answer is a said line, not a plan');
	is($got->{'text'}, 'You spent 1h 30m on programming this week.',
		'the summed span is formatted as Xh Ym');
	my $plan = $LAST_QUERY_PLAN || {};
	is($plan->{'table'}, 'appointments_daily', 'the table is the daily rollup');
	is($plan->{'metric'}, 'sum', 'the metric is sum');
	is($plan->{'column'}, 'total_ms', 'the column is total_ms');
	is_deeply($plan->{'range'}, { column => 'day', from => '2026-11-30', to => '2026-12-06' },
		'this week is a day range on the rollup, ending today');
	is_deeply($plan->{'filters'}, [ { column => 'app', op => '=', value => 'programming' } ],
		'programming filters the rollup app');
}

# ---- the rollup is optional: absent means the model takes the turn ---------
{
	$DAILY_PRESENT = 0;
	is(plan('how much time programming this week'), undef,
		'a duration question with no rollup table is not planned');
	$DAILY_PRESENT = 1;
}

# ---- a steps question reads the daily steps view ---------------------------
# The steps readings live inside appointments.measures (JSON), which no column
# sum can total, so schema.sql's steps_daily view is the typed source: one row a
# day. An average word asks the mean of a day's total; a period with a count word
# asks that period's total.
{
	$STEPS_PRESENT = 1;
	my $got = plan('how many steps on average do I record a day?');
	ok($got, 'an average steps question gets a plan');
	is($got->{'confidence'}, 0.9, 'the steps view is a clear source');
	my $p = $got->{'plan'} || {};
	is($p->{'table'}, 'steps_daily', 'the table is the steps view');
	is($p->{'metric'}, 'avg', 'an average asks the mean of a day');
	is($p->{'column'}, 'steps', 'the column is steps');
	ok(!$p->{'range'}, 'a question naming no period averages every recorded day');
}
{
	my $got = plan('how many steps did I walk last week');
	ok($got, 'a period steps count plans');
	my $p = $got->{'plan'} || {};
	is($p->{'table'}, 'steps_daily', 'it still reads the steps view');
	is($p->{'metric'}, 'sum', 'a period count asks the total');
	is_deeply($p->{'range'}, { column => 'day', from => '2026-11-23', to => '2026-11-30' },
		'last week is a day range, the same shape the duration rollup reads');
}
{
	my $got = plan('average steps per day this week');
	ok($got, 'an average with a period plans');
	my $p = $got->{'plan'} || {};
	is($p->{'metric'}, 'avg', 'the average word wins over the period');
	is_deeply($p->{'range'}, { column => 'day', from => '2026-11-30', to => '2026-12-06' },
		'this week runs from Monday through today');
}
{
	$STEPS_PRESENT = 0;
	is(plan('how many steps on average do I record a day?'), undef,
		'without the view the question is not planned into an invented table');
	$STEPS_PRESENT = 1;
}
is(plan('how many steps are in this process'), undef,
	'a bare how-many-steps question with no period is not read as a step count');

# ---- a walk or drive is a session, not the reading owner -------------------
# The person owns the readings; a walk is a time window. "steps on my walk" reads
# the per-session rollup filtered by the SESSION app, while "steps today" still
# reads the whole-person daily total (house walking included).
{
	my $got = plan('average steps per walk');
	ok($got, 'an average per walk gets a plan');
	is($got->{'confidence'}, 0.9, 'the session rollup is a clear source');
	my $p = $got->{'plan'} || {};
	is($p->{'table'}, 'steps_per_session', 'the walk question reads the session rollup');
	is($p->{'metric'}, 'avg', 'the metric is avg');
	is($p->{'column'}, 'steps_best',
		'the column is steps_best, so an unmeasured walk is estimated rather than dropped');
	is_deeply($p->{'filters'}, [ { column => 'session_app', op => '=', value => 'walk' } ],
		'the activity resolves to the session app, never the reading owner');
	ok(!$p->{'range'}, 'a question naming no period averages every walk');
}
{
	my $got = plan('how many steps on my walk yesterday');
	ok($got, 'a period walk count plans');
	my $p = $got->{'plan'} || {};
	is($p->{'table'}, 'steps_per_session', 'it still reads the session rollup');
	is($p->{'metric'}, 'sum', 'a count word asks the total');
	is($p->{'column'}, 'steps_best', 'a walk total reads the measured-or-estimated steps');
	is_deeply($p->{'filters'}, [ { column => 'session_app', op => '=', value => 'walk' } ],
		'and filters walk sessions');
	is_deeply($p->{'range'}, { column => 'session_day', from => '2026-12-05', to => '2026-12-06' },
		'yesterday applies to the session start day');
}
{
	my $got = plan('how many steps during my drive last week');
	ok($got, 'a drive count plans');
	my $p = $got->{'plan'} || {};
	is($p->{'table'}, 'steps_per_session', 'a drive reads the session rollup too');
	is_deeply($p->{'filters'}, [ { column => 'session_app', op => '=', value => 'driving' } ],
		'drive resolves to the driving session app');
	is_deeply($p->{'range'}, { column => 'session_day', from => '2026-11-23', to => '2026-11-30' },
		'last week applies to the session start day');
}
{
	my $got = plan('how many steps did I take today');
	ok($got, 'a daily steps count still plans');
	is($got->{'plan'}{'table'}, 'steps_daily',
		'a question naming no activity reads the whole person\'s day');
	ok(!$got->{'plan'}{'filters'}, 'with no session filter');
}
is(plan('how many steps during my swim last week'), undef,
	'an unknown activity is refused rather than widened into every reading');
{
	$STEPS_PRESENT = 0;
	is(plan('average steps per walk'), undef,
		'without the session rollup the walk question is not planned');
	$STEPS_PRESENT = 1;
}

# ---- another catalogued table counts over its own time column --------------
{
	my $got = plan('how many notes this week');
	ok($got, 'a count on another clear table plans');
	is($got->{'confidence'}, 0.8, 'a general table count is still confident');
	is($got->{'plan'}{'table'}, 'notes', 'the table is notes');
	is($got->{'plan'}{'range'}{'column'}, 'timestamp', 'its timestamp carries the range');
	is($got->{'plan'}{'range'}{'from'}, '' . timegm(0, 0, 0, 30, 10, 2026) * 1000,
		'the period opens on Monday');
}

# ---- writes are never planned ----------------------------------------------
is(plan('play music'), undef, 'play is a write and is not planned');
is(plan('set the volume'), undef, 'set is a write and is not planned');
is(plan('add coffee appointments this week'), undef,
	'a write intent cancels a question that would otherwise plan');

# ---- ambiguity is left to the model ----------------------------------------
is(plan('how many appointments and notes last week'), undef,
	'two equally clear tables are ambiguous');
is(plan('how many things last week'), undef, 'an entity the catalog does not know is not guessed');
is(plan('how many appointments'), undef, 'a count with no period is not planned');
is(plan('how many appointments last week and last month'), undef,
	'two periods are ambiguous');

# ---- the act controller's fast path --------------------------------------
{
	package DataPlannerTestController;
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
	my $c = DataPlannerTestController->new(param => {
		model => 'test-model',
		topic => '',
		context => '{}',
		page => '',
		transcript => encode_json([ { role => 'user', content => $question } ]),
	});
	{
		local *subs::rightNow = sub { 1800000000000 };
		local *subs::device_setter = sub { 'data-planner-test' };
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

my $confident_plan = {
	table  => 'appointments',
	metric => 'count',
	range  => { column => 'timestamp', from => '2026-11-23', to => '2026-11-30' },
};

{
	my ($out, $calls) = act(
		'how many appointments did I have last week',
		{ plan => $confident_plan, confidence => 0.9 },
		'{"action":"say","text":"the model answered"}',
	);
	is($out->{'action'}{'action'}, 'data', 'a confident plan answers with the data action');
	is($out->{'action'}{'table'}, 'appointments', 'the plan table reaches the browser');
	is($out->{'action'}{'metric'}, 'count', 'the plan metric reaches the browser');
	is_deeply($out->{'action'}{'range'}, $confident_plan->{'range'}, 'the plan range reaches the browser');
	is($calls, 0, 'the model is not called');
	ok($out->{'turn'}, 'the reply names its turn');
	my $row = subs::db_query('select * from guide_turn where uuid = ?', $out->{'turn'})->hashes->[0];
	is($row->{'surface'}, 'act', 'the planned turn is an act turn');
	is($row->{'path'}, 'data', 'the planned turn names path data');
	is($row->{'action'}, 'data', 'the planned turn records the data action');
	is($row->{'action_ok'}, '1', 'a planned read is recorded ok');
	is($row->{'model'}, 'planner', 'the planned turn records the planner');
	my $args = decode_json($row->{'action_args'} || '{}');
	is($args->{'table'}, 'appointments', 'the plan rides as action_args');
	is($args->{'metric'}, 'count', 'and keeps its metric');
}

# A plan that came from an approved rule records the rule in the turn model, so
# the audit can count a hit from the ledger without a second write.
{
	my ($out, $calls) = act(
		'how many cigarettes this year',
		{ plan => $confident_plan, confidence => 0.9, rule => 'count_cigarettes' },
		'{"action":"say","text":"the model answered"}',
	);
	is($calls, 0, 'a rule-driven plan needs no model');
	my $row = subs::db_query('select * from guide_turn where uuid = ?', $out->{'turn'})->hashes->[0];
	is($row->{'model'}, 'rule:count_cigarettes', 'the turn model names the rule');
	is($row->{'path'}, 'data', 'the rule turn still names path data');
}

{
	my ($out, $calls) = act(
		'how many appointments did I have last week',
		{ plan => $confident_plan, confidence => 0.5 },
		'{"action":"say","text":"the model answered"}',
	);
	is($out->{'action'}{'action'}, 'say', 'a low-confidence plan still reaches the model');
	is($out->{'action'}{'text'}, 'the model answered', 'and the model speaks');
	is($calls, 1, 'the model is called once');
	my $row = subs::db_query('select * from guide_turn where uuid = ?', $out->{'turn'})->hashes->[0];
	is($row->{'path'}, 'model', 'the turn is a model turn');
}

{
	my ($out, $calls) = act(
		'how many appointments did I have last week',
		undef,
		'{"action":"say","text":"the model answered"}',
	);
	is($out->{'action'}{'action'}, 'say', 'an undecided planner leaves the model path unchanged');
	is($calls, 1, 'the model still runs');
}

# ---- a failed program keeps the refusal the act route spoke ----------------
# The program branch runs its steps here rather than in the browser, so no
# /manager/help/verb call follows; it must record the named refusal itself or the
# turn keeps a null error and the next audit reconstructs the cause from args.
{
	local *Manager::guide_verb_execute = sub {
		return { ok => 0, error => 'no such command: widget', speech => 'No such command: widget.' };
	};
	my ($out) = act(
		'do the widget thing then answer',
		undef,
		'{"action":"program","steps":[{"action":"widget"}]}',
	);
	is($out->{'action'}{'action'}, 'say', 'a failed program answers in words');
	is($out->{'action'}{'text'}, 'No such command: widget.', 'with the refusal it spoke');
	my $row = subs::db_query('select * from guide_turn where uuid = ?', $out->{'turn'})->hashes->[0];
	is($row->{'outcome'}, 'failed', 'the program turn records failed');
	is($row->{'action_ok'}, '0', 'and is not ok');
	is($row->{'error'}, 'No such command: widget.', 'and keeps the named refusal in error');
}

done_testing();
