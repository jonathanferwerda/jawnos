# tests-for: perl/help.pl lib/JawnOS/Controller/manager_help.pm public/js/manager/help.js lib/JawnOS/Domain/DataQuery.pm
# covers:    The Guide's general `data` action for counted, grouped and
#           time-ranged questions. An analytical question earns the action in
#           prompt_tool_set; a music question does not; the guide and voice
#           prompts carry the plan line and the "catalog is the authority" rule.
#           POST /manager/help/verb runs a data plan
#           through subs::data_query_run and answers with a terminal observation
#           naming the table and row count, recorded outcome verified (a
#           terminal read is its own read-back); a failed plan is ok=0 with the
#           named error and no terminal marker, so the model can correct it, and
#           the failed turn keeps that named refusal in guide_turn.error.
#           Before the
#           cells are spoken, the catalog's time/unit hint (or a name suffix)
#           turns a millisecond duration into Xh Ym and a money column into $X.XX;
#           counts and plain values stay raw. A bare period follow-up ("just this
#           week's") reuses the immediately previous data turn's plan and moves
#           only its range; after a non-data turn or a failed plan the model's
#           plan stands. The same formatter and plan normalizer are shared with
#           the voice through subs::data_action_execute. The typed engine is
#           stubbed here.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);

use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# The device is not what this test exercises; keep it off the database.
*subs::device_setter = sub { 'data-action-test' };

# A minimal controller: the route reads params and renders JSON, nothing more.
{
	package DataActionTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

# Run one data plan through the route with the typed engine stubbed.
my @DATA_CALLS;
sub run_data {
	my ($action, $reply, $opts) = @_;
	$opts ||= {};
	my $c = DataActionTestController->new(param => {
		action => encode_json($action),
		turn   => (defined $opts->{'turn'} ? $opts->{'turn'} : ''),
		app    => '',
	});
	local *subs::data_query_run = sub {
		my ($plan, $opts) = @_;
		push @DATA_CALLS, { plan => { %{ $plan || {} } }, opts => $opts || {} };
		return $reply;
	};
	Manager::action_36856($c);
	return $c->{'rendered'} || {};
}

# ---- a succeeded data read is the terminal answer --------------------------
{
	my $out = run_data(
		{
			action => 'data',
			table  => 'appointments',
			metric => 'count',
			group  => ['app'],
			range  => { column => 'timestamp', from => '2026-11-01', to => '2026-12-01' },
		},
		{ ok => 1, columns => ['app', 'n'], rows => [['music', 3]], row_count => 1 },
	);
	is($out->{'ok'}, 1, 'the data read succeeds');
	is($out->{'terminal'}, 1, 'a succeeded data read is terminal');
	is($out->{'outcome'}, 'verified', 'a terminal read is its own read-back, so it is verified');
	like($out->{'observation'}, qr/appointments/, 'the observation names the table');
	like($out->{'observation'}, qr/\b1 row\b/, 'and the row count');
	like($out->{'observation'}, qr/music/, 'and shows a returned row');
	like($out->{'observation'}, qr/2026-11-01.*2026-12-01/, 'and the time range');
}

# ---- a duration column is spoken, not a raw millisecond count --------------
{
	my $out = run_data(
		{
			action => 'data',
			table  => 'appointments_daily',
			metric => 'sum',
			column => 'total_ms',
			range  => { column => 'day', from => '2026-11-30', to => '2026-12-07' },
		},
		{
			ok => 1,
			columns => ['sum_total_ms'],
			rows => [ { sum_total_ms => 215329444 } ],
			row_count => 1,
		},
	);
	is($out->{'ok'}, 1, 'the duration read succeeds');
	like($out->{'observation'}, qr/59h 48m/, 'a millisecond duration is spoken as 59h 48m');
	unlike($out->{'observation'}, qr/215329444/, 'the raw millisecond value is not shown');
	like($out->{'observation'}, qr/appointments_daily/, 'the observation still names the table');
}

# ---- the duration metric alias is spoken as a span -------------------------
{
	my $out = run_data(
		{
			action => 'data',
			table  => 'appointments',
			metric => 'duration',
			range  => { column => 'timestamp', from => '2026-11-30', to => '2026-12-07' },
		},
		{
			ok => 1,
			columns => ['duration_ms'],
			rows => [ { duration_ms => 7_200_000 } ],
			row_count => 1,
		},
	);
	is($out->{'ok'}, 1, 'the duration metric read succeeds');
	like($out->{'observation'}, qr/2h 0m/, 'duration_ms is spoken as 2h 0m');
	unlike($out->{'observation'}, qr/7200000/, 'the raw millisecond value is not shown');
}

# ---- a money column carries a dollar sign ---------------------------------
{
	my $out = run_data(
		{ action => 'data', table => 'appointments', metric => 'sum', column => 'total' },
		{
			ok => 1,
			columns => ['sum_total'],
			rows => [ { sum_total => 42.5 } ],
			row_count => 1,
		},
	);
	is($out->{'ok'}, 1, 'the money read succeeds');
	like($out->{'observation'}, qr/\$42\.50/, 'a money column is formatted as $42.50');
}

# ---- an estimated value is spoken as an estimate, not a measured count -----
{
	my $out = run_data(
		{
			action => 'data', table => 'steps_per_session', metric => 'avg',
			column => 'steps_best',
			filters => [ { column => 'session_app', op => '=', value => 'walk' } ],
		},
		{
			ok => 1,
			columns => ['avg_steps_best'],
			rows => [ { avg_steps_best => 1500 } ],
			row_count => 1,
		},
	);
	is($out->{'ok'}, 1, 'the walk average succeeds');
	like($out->{'observation'}, qr/estimated/i,
		'an aggregate of steps_best tells the model it includes an estimate');
	like($out->{'observation'}, qr/about or estimated/i,
		'and says to speak it as about');
}
{
	my $out = run_data(
		{ action => 'data', table => 'steps_per_session', metric => 'rows' },
		{
			ok => 1,
			columns => [ 'session_uuid', 'steps_best', 'estimated' ],
			rows => [
				{ session_uuid => 'w1', steps_best => 1000, estimated => 0 },
				{ session_uuid => 'w2', steps_best => 2000, estimated => 1 },
			],
			row_count => 2,
		},
	);
	like($out->{'observation'}, qr/1000 \| measured/,
		'a measured row stays an exact count');
	like($out->{'observation'}, qr/~2000 \| estimated/,
		'an estimated row is marked ~N and carries the estimated flag');
}

# ---- a failed plan is not terminal, so the model can correct it ------------
{
	my $out = run_data(
		{ action => 'data', table => 'appointments', metric => 'count' },
		{ ok => 0, error => 'unknown_column:x' },
	);
	is($out->{'ok'}, 0, 'a failed data read fails');
	like($out->{'error'}, qr/unknown_column:x/, 'the failure carries the named error');
	ok(!exists $out->{'terminal'}, 'a failed data read carries no terminal marker');
}

# ---- a failed data turn keeps the named refusal on its ledger row ---------
# The audit used to reconstruct a cause from action_args. The verb route now
# passes the sentence it already returned into guide_turn.error, and the turn
# still records the failed outcome.
{
	subs::db_insert('guide_turn', {
		uuid => 'data-fail-error', timestamp => subs::rightNow(),
		conversation => 'data-fail-error', surface => 'act',
		device => 'data-action-test', question => 'how many widgets',
		action => 'data',
	});
	my $out = run_data(
		{ action => 'data', table => 'appointments', metric => 'count' },
		{ ok => 0, error => 'unknown_column:x' },
		{ turn => 'data-fail-error' },
	);
	is($out->{'ok'}, 0, 'the failed read still fails the turn');
	my $row = subs::db_query(
		'select error, outcome, action_ok from guide_turn where uuid = ?', 'data-fail-error'
	)->hashes->[0];
	is($row->{'error'}, 'Data query failed: unknown_column:x',
		'the named refusal lands in error');
	is($row->{'outcome'}, 'failed', 'the turn keeps the failed outcome');
	is($row->{'action_ok'}, '0', 'and is not ok');
}

# ---- a symbolic bound is resolved before the engine sees it ----------------
{
	@DATA_CALLS = ();
	my $out = run_data(
		{
			action => 'data', table => 'appointments', metric => 'count',
			range => { column => 'timestamp', from => 'this year', to => 'now' },
		},
		{ ok => 1, columns => ['count'], rows => [ { count => 1 } ], row_count => 1 },
	);
	is($out->{'ok'}, 1, 'a symbolic data plan runs');
	my $range = ($DATA_CALLS[0] || {})->{'plan'}{'range'} || {};
	like($range->{'to'} // '', qr/^\d{10,}$/, 'now reaches the engine as an instant');
	like($range->{'from'} // '', qr/^(?:\d{10,}|\d{4}-\d{2}-\d{2})$/,
		'this year reaches the engine as a date or instant');
}

# ---- the executor passes the app visibility gate --------------------------
{
	local *Manager::help_app_visible = sub {
		my ($app, $device) = @_;
		return $app eq 'private_app' ? 0 : 1;
	};
	@DATA_CALLS = ();
	run_data(
		{ action => 'data', table => 'appointments', metric => 'count' },
		{ ok => 1, columns => ['count'], rows => [ { count => 0 } ], row_count => 0 },
	);
	my $opts = ($DATA_CALLS[0] || {})->{'opts'} || {};
	is(ref $opts->{'visible_app'}, 'CODE', 'the executor passes visible_app');
	is($opts->{'visible_app'}->('music'), 1, 'a visible app is kept');
	is($opts->{'visible_app'}->('private_app'), 0, 'a private app is dropped');
}

# ---- volume is a deterministic intent, not a guess at an app named volume --
{
	is_deeply(
		help::media_intent_plan('turn the volume up'),
		{ action => 'app', app => 'sound', do => 'set_volume', params => { delta => '10', target => 'self' }, final => 1 },
		'turn the volume up sets a positive delta on this machine',
	);
	is_deeply(
		help::media_intent_plan('turn up the volume by 5'),
		{ action => 'app', app => 'sound', do => 'set_volume', params => { delta => '5', target => 'self' }, final => 1 },
		'turn up the volume by N is the step the person said',
	);
	is_deeply(
		help::media_intent_plan('set the volume to 20%'),
		{ action => 'app', app => 'sound', do => 'set_volume', params => { volume => '20', target => 'self' }, final => 1 },
		'set the volume to N percent sets the level',
	);
	is_deeply(
		help::media_intent_plan('volume down'),
		{ action => 'app', app => 'sound', do => 'set_volume', params => { delta => '-10', target => 'self' }, final => 1 },
		'volume down is a negative delta',
	);
	ok(!defined help::media_intent_plan('set the volume to 200%'),
		'an out-of-range level is left to the model/action');
}

# ---- prompt_tool_set: analytical earns data, music does not ----------------
{
	my $analytical = help::prompt_tool_set('how many appointments did i have this month', 'guide', '');
	ok($analytical, 'an analytical question narrows the tool list');
	ok($analytical && $analytical->{'data'}, 'and offers data');

	my $music = help::prompt_tool_set('play music', 'guide', '');
	ok($music, 'a music question narrows the tool list');
	ok(!$music->{'data'}, 'and does not offer data');

	# The model path hands this set to actions_prompt as $only.
	like(help::actions_prompt($analytical, 0, '', undef, 'guide'), qr/"action":"data"/,
		'an analytical set keeps the data plan line in the narrowed prompt');
	unlike(help::actions_prompt($music, 0, '', undef, 'guide'), qr/"action":"data"/,
		'a music set does not carry the data plan line');
}

# ---- the prompt line and rule are on guide and voice ----------------------
{
	my $guide = help::actions_prompt(undef, 0, '', undef, 'guide');
	like($guide, qr/"action":"data"/, 'the guide prompt carries the data plan line');
	like($guide, qr/never invent a table or column/i, 'and says the catalog is the authority');

	my $voice = help::actions_prompt(undef, 0, '', undef, 'voice');
	like($voice, qr/"action":"data"/, 'the voice prompt offers the same data read');
	like($voice, qr/never invent a table or column/i, 'with the same catalog rule');
}

# ---- the client labels a data read ----------------------------------------
{
	my $js = read_file(root() . '/public/js/manager/help.js');
	like($js, qr/a\.action === 'data'[\s\S]*?Reading your records/, 'the client labels a data read');
}

# ---- a near-miss plan is normalized before the engine ----------------------
{
	@DATA_CALLS = ();
	my $out = run_data(
		{
			action => 'data', table => 'appointments', metric => 'duration',
			column => 'duration',
			filters => { column => 'app', op => '=', value => 'music' },
			group => 'app',
			explain => 'not part of a plan',
		},
		{ ok => 1, columns => ['duration_ms'], rows => [ { duration_ms => 0 } ], row_count => 1 },
	);
	is($out->{'ok'}, 1, 'a near-miss data plan runs');
	my $plan = ($DATA_CALLS[0] || {})->{'plan'} || {};
	ok(!exists $plan->{'column'}, 'duration drops the column the metric already names');
	is_deeply($plan->{'filters'}, [ { column => 'app', op => '=', value => 'music' } ],
		'a single filter object becomes a list');
	is_deeply($plan->{'group'}, [ 'app' ], 'a single group name becomes a list');
	ok(!exists $plan->{'explain'}, 'a key that is not part of a plan is dropped');
}

# ---- the data line says duration takes no column --------------------------
{
	my $guide = help::actions_prompt(undef, 0, '', undef, 'guide');
	like($guide, qr/duration takes no column/i, 'the data line says duration takes no column');
	like(subs::data_query_prompt_facts(), qr/duration .* takes no column/i,
		'and the catalog facts repeat it');
	like(subs::data_query_prompt_facts(), qr/steps_per_session .*steps_best/i,
		'the facts name steps_best for a session question');
	like(subs::data_query_prompt_facts(), qr/say about/i,
		'and tell the model to speak an estimate as about');
}

# ---- a bare period follow-up refines the previous data plan ---------------
# The ledger redacts structured action args, so the previous plan lives in the
# conversation memory. A follow-up that only moves the period reuses it; a
# previous turn that was not `data`, or a plan that failed, is never reused.
{
	my $conv = 'data-follow-ok';
	my $previous_plan = {
		table  => 'appointments',
		metric => 'count',
		range  => { column => 'timestamp', from => '2026-11-01', to => '2026-12-01' },
	};
	subs::db_insert('guide_turn', {
		uuid => 'follow-turn-ok-1', timestamp => subs::rightNow(),
		conversation => $conv, surface => 'act', device => 'data-action-test',
		question => 'how many appointments last month', action => 'data',
		answer => '', outcome => 'verified', action_ok => 1,
	});
	my $memory = subs::memory_new('guide', $conv, subs::rightNow());
	$memory = subs::memory_focus_update($memory, {
		turn => 1, timestamp => subs::rightNow() - 60_000,
		question => 'how many appointments last month', app => 'calendar',
		action => 'data', action_ok => 1, uuid => 'follow-turn-ok-1',
		action_args => $previous_plan,
	});
	subs::guide_memory_save($conv, $memory);
	subs::guide_memory_result('follow-turn-ok-1', 1, 'calendar', undef, 'verified');

	$memory = subs::guide_memory_load($conv);
	$memory = subs::memory_focus_update($memory, {
		turn => 2, timestamp => subs::rightNow(),
		question => "just this week's", app => 'calendar',
		action => 'data', action_ok => 1, uuid => 'follow-turn-ok-2',
		action_args => {
			table => 'notes', metric => 'count',
			range => { column => 'timestamp', from => 'model-a', to => 'model-b' },
		},
	});
	subs::guide_memory_save($conv, $memory);
	subs::db_insert('guide_turn', {
		uuid => 'follow-turn-ok-2', timestamp => subs::rightNow(),
		conversation => $conv, surface => 'act', device => 'data-action-test',
		question => "just this week's", action => 'data',
	});

	@DATA_CALLS = ();
	my $out = run_data(
		{
			action => 'data', table => 'notes', metric => 'count',
			range => { column => 'timestamp', from => 'model-a', to => 'model-b' },
		},
		{ ok => 1, columns => ['count'], rows => [ { count => 1 } ], row_count => 1 },
		{ turn => 'follow-turn-ok-2' },
	);
	my $plan = ($DATA_CALLS[0] || {})->{'plan'} || {};
	is($plan->{'table'}, 'appointments',
		'a bare period follow-up reuses the previous table');
	is($plan->{'metric'}, 'count', 'and the previous metric');
	my $range = $plan->{'range'} || {};
	is($range->{'column'}, 'timestamp', 'the range stays on the plan\'s own time column');
	like($range->{'from'}, qr/^\d{10,}$/, 'the new period start is an instant');
	unlike(($range->{'from'} // ''), qr/^model-a$/, 'the model\'s guessed range is replaced');
	like($out->{'observation'}, qr/Read the appointments table/,
		'and the answer reads the previous plan\'s table');
}

# ---- a follow-up after a non-data turn is not a refinement ----------------
{
	my $conv = 'data-follow-say';
	subs::db_insert('guide_turn', {
		uuid => 'follow-turn-say-1', timestamp => subs::rightNow(),
		conversation => $conv, surface => 'act', device => 'data-action-test',
		question => 'how would you summarize this week?', action => 'ask',
	});
	my $memory = subs::memory_new('guide', $conv, subs::rightNow());
	$memory = subs::memory_focus_update($memory, {
		turn => 1, timestamp => subs::rightNow() - 60_000,
		question => 'how would you summarize this week?', app => 'calendar',
		action => 'ask', action_ok => 1, uuid => 'follow-turn-say-1',
	});
	subs::guide_memory_save($conv, $memory);

	$memory = subs::guide_memory_load($conv);
	$memory = subs::memory_focus_update($memory, {
		turn => 2, timestamp => subs::rightNow(),
		question => "just this week's", app => 'calendar',
		action => 'data', action_ok => 1, uuid => 'follow-turn-say-2',
		action_args => {
			table => 'notes', metric => 'count',
			range => { column => 'timestamp', from => 'model-a', to => 'model-b' },
		},
	});
	subs::guide_memory_save($conv, $memory);
	subs::db_insert('guide_turn', {
		uuid => 'follow-turn-say-2', timestamp => subs::rightNow(),
		conversation => $conv, surface => 'act', device => 'data-action-test',
		question => "just this week's", action => 'data',
	});

	@DATA_CALLS = ();
	run_data(
		{
			action => 'data', table => 'notes', metric => 'count',
			range => { column => 'timestamp', from => 'model-a', to => 'model-b' },
		},
		{ ok => 0, error => 'unknown column for the test' },
		{ turn => 'follow-turn-say-2' },
	);
	my $plan = ($DATA_CALLS[0] || {})->{'plan'} || {};
	is($plan->{'table'}, 'notes',
		'a period answer after a say/ask turn leaves the model plan alone');
	is(($plan->{'range'} || {})->{'from'}, 'model-a', 'and its range is untouched');
}

# ---- a failed previous plan is never refined ------------------------------
{
	my $conv = 'data-follow-failed';
	subs::db_insert('guide_turn', {
		uuid => 'follow-turn-failed-1', timestamp => subs::rightNow(),
		conversation => $conv, surface => 'act', device => 'data-action-test',
		question => 'how many steps on average do i record a day', action => 'data',
		outcome => 'failed',
	});
	my $memory = subs::memory_new('guide', $conv, subs::rightNow());
	$memory = subs::memory_focus_update($memory, {
		turn => 1, timestamp => subs::rightNow() - 60_000,
		question => 'how many steps on average do i record a day', app => 'calendar',
		action => 'data', action_ok => 1, uuid => 'follow-turn-failed-1',
		action_args => {
			table => 'appointments', metric => 'sum', column => 'amount',
		},
	});
	subs::guide_memory_save($conv, $memory);
	subs::guide_memory_result('follow-turn-failed-1', 0, undef, undef, 'failed');

	$memory = subs::guide_memory_load($conv);
	$memory = subs::memory_focus_update($memory, {
		turn => 2, timestamp => subs::rightNow(),
		question => "just this week's", app => 'calendar',
		action => 'data', action_ok => 1, uuid => 'follow-turn-failed-2',
		action_args => {
			table => 'notes', metric => 'count',
			range => { column => 'timestamp', from => 'model-a', to => 'model-b' },
		},
	});
	subs::guide_memory_save($conv, $memory);
	subs::db_insert('guide_turn', {
		uuid => 'follow-turn-failed-2', timestamp => subs::rightNow(),
		conversation => $conv, surface => 'act', device => 'data-action-test',
		question => "just this week's", action => 'data',
	});

	@DATA_CALLS = ();
	run_data(
		{
			action => 'data', table => 'notes', metric => 'count',
			range => { column => 'timestamp', from => 'model-a', to => 'model-b' },
		},
		{ ok => 0, error => 'unknown column for the test' },
		{ turn => 'follow-turn-failed-2' },
	);
	my $plan = ($DATA_CALLS[0] || {})->{'plan'} || {};
	is($plan->{'table'}, 'notes',
		'a failed previous plan is not refined');
	is(($plan->{'range'} || {})->{'from'}, 'model-a', 'and the model range is untouched');
}

# ---- the shared voice/Guide data executor -------------------------------
{
	local *subs::data_query_run = sub {
		return { ok => 1, columns => ['count'], rows => [ { count => 2 } ],
			row_count => 1, provenance => '' };
	};
	my $r = subs::data_action_execute({
		action => 'data', table => 'appointments', metric => 'count',
		filters => { column => 'app', op => '=', value => 'music' },
	});
	ok($r && $r->{'ok'}, 'the shared data executor runs a plan');
	is($r->{'outcome'}, 'ran', 'and reports the read outcome');
	is($r->{'terminal'}, 1, 'as a terminal read');
	like($r->{'observation'}, qr/Read the appointments table: 1 row/, 'with the observation');
	is(ref $r->{'plan'}{'filters'}, 'ARRAY', 'after normalizing a single filter to a list');

	local *subs::data_query_run = sub { return { ok => 0, error => 'unknown column' } };
	my $bad = subs::data_action_execute({ action => 'data', table => 'appointments', metric => 'count' });
	ok($bad && !$bad->{'ok'}, 'a failed shared data plan is not ok');
	is($bad->{'outcome'}, 'failed', 'and reports failed');
	like($bad->{'error'}, qr/unknown column/, 'with the named error');
}

done_testing();
