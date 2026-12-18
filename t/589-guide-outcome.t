# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Routes.pm public/js/manager/help.js public/js/manager/help/02_converse_coding_wiring.js public/js/chunks/assistant.js
# covers:    The browser executor reports a write back onto the Guide's turn
#           ledger. guide_turn_result sets action_ok/app/result_uuid and the
#           outcome (default worked/failed, an empty outcome refused); an
#           outcome only strengthens within one turn, so a later weak 'ran' never
#           replaces a verified/confirmed success or a failed/undone turn. A
#           failure may carry the named refusal it already spoke (bounded and
#           credential-redacted) in guide_turn.error, and the kept failed
#           outcome still wins over a later weak report. A missed read-back keeps
#           its sentence in guide_turn.verify_miss (bounded and redacted too), so
#           a later audit names the state instead of only the unverified outcome.
#           The
#           POST /manager/help/outcome route updates the named turn and answers
#           ok:0 for an unknown one. The act controller marks a read verb ok at
#           insert time and leaves a write verb null for the executor to fill.
#           helpDoAction takes the turn and its create/promote/undo branches post
#           the turn and result uuid to the outcome route. The verb fallback sends
#           its turn to /manager/help/verb, which records an app action's result
#           (or a learned verb's ran/failed) on that turn, and the assistant chat
#           threads the same turn into helpDoAction. The verb route's response
#           carries the outcome: a staged proposal names its staged id and confirm
#           flag so the browser stops, a proved write carries its read-back, and a
#           missed read-back appends the value it saw ("Observed: playing is 1").
#           Both answer surfaces carry the short Rate this label beside the
#           thumbs, and the verdict still lands on the two votes rather than the
#           label.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

local $ENV{HOME} = sandbox();

require './perl/help.pl';

# The domain layer is lazy: load the real definitions before anything stubs or
# calls them. The controller is a package Manager file like t/586's subject.
subs::preload($_) for qw(
	guide_turn_open guide_turn_result guide_turn_outcome update_database
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# The sandbox database is a snapshot, so force one schema pass: this both proves
# the commands are idempotent and guarantees guide_turn exists.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-outcome-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');

sub turn_by_uuid {
	my ($uuid) = @_;
	return subs::db_query('select * from guide_turn where uuid = ?', $uuid)->hashes->[0];
}

sub open_write_turn {
	my (%over) = @_;
	return subs::guide_turn_open({
		surface => 'act',
		path => 'model',
		action => 'create',
		question => 'add milk',
		%over,
	});
}

# ------------------------------------------------------------ guide_turn_result
my $uuid = open_write_turn();
my $row = turn_by_uuid($uuid);
	ok(!defined $row->{'action_ok'}, 'a write verb starts with a null action_ok');

is(subs::guide_turn_result($uuid, 1, 'market', 'result-7', 'confirmed'), 1,
	'a result updates the turn');
$row = turn_by_uuid($uuid);
is($row->{'action_ok'}, '1', 'a successful result stores action_ok 1');
is($row->{'action_app'}, 'market', 'the acted app is stored');
is($row->{'action_result_uuid'}, 'result-7', 'the result uuid is stored');
is($row->{'outcome'}, 'confirmed', 'the given outcome is stored');
ok(length($row->{'outcome_at'} // ''), 'the outcome time is stamped');

# Outcomes only strengthen within one turn. The browser posts 'ran' when it
# shows a read answer and an old client re-posts 'ran' after the server already
# proved the write; neither may replace a verified/confirmed row.
is(subs::guide_turn_result($uuid, 1, 'market', 'result-7b', 'ran'), 1,
	'a later weak result still updates the turn');
$row = turn_by_uuid($uuid);
is($row->{'outcome'}, 'confirmed', 'a confirmed outcome is not downgraded to ran');
is($row->{'action_ok'}, '1', 'and the turn stays ok');

my $failed_uuid = open_write_turn();
is(subs::guide_turn_result($failed_uuid, 0, undef, undef, 'failed'), 1,
	'a failure is recorded');
is(subs::guide_turn_result($failed_uuid, 1, undef, undef, 'ran'), 1,
	'a later ran still answers ok');
$row = turn_by_uuid($failed_uuid);
is($row->{'outcome'}, 'failed', 'a terminal failure is not upgraded by a weak ran');
is($row->{'action_ok'}, '0', 'and action_ok stays 0');
ok(!defined $row->{'error'}, 'a failure with no named error leaves the column null');

# A failed turn keeps the refusal its caller already spoke, so the next audit
# reads the cause instead of reconstructing it from action_args.
my $error_uuid = open_write_turn();
my $named_refusal = "unknown table 'steps' ; valid tables: appointments, notes";
is(subs::guide_turn_result($error_uuid, 0, undef, undef, 'failed', undef, $named_refusal), 1,
	'a failure with a named error is recorded');
$row = turn_by_uuid($error_uuid);
is($row->{'error'}, $named_refusal, 'the named refusal lands in the error column');
is($row->{'outcome'}, 'failed', 'and the outcome stays failed');
is(subs::guide_turn_result($error_uuid, 1, undef, undef, 'ran', undef, undef), 1,
	'a later weak report still updates the row');
$row = turn_by_uuid($error_uuid);
is($row->{'outcome'}, 'failed', 'the monotonic rule still keeps the failure');
is($row->{'action_ok'}, '0', 'and action_ok stays 0');
is($row->{'error'}, $named_refusal, 'while the recorded error is kept');

# The ledger is not a place for a secret: the same discipline action_args gets
# replaces a credential-shaped assignment, and the text is bounded.
my $redact_uuid = open_write_turn();
is(subs::guide_turn_result($redact_uuid, 0, undef, undef, 'failed', undef,
	"login failed for password=hunter2 and token: abc123 at /tmp/x.pm line 9"), 1,
	'a failure with an error is recorded');
$row = turn_by_uuid($redact_uuid);
like($row->{'error'}, qr/password=\[redacted\]/, 'a password assignment is redacted');
like($row->{'error'}, qr/token=\[redacted\]/, 'a token assignment is redacted');
unlike($row->{'error'}, qr/hunter2|abc123/, 'the secret values never reach the ledger');

my $long_uuid = open_write_turn();
subs::guide_turn_result($long_uuid, 0, undef, undef, 'failed', undef, 'x' x 900);
$row = turn_by_uuid($long_uuid);
cmp_ok(length($row->{'error'} // ''), '<=', 500, 'a long error is bounded');
like($row->{'error'}, qr/\.\.\.\z/, 'and the cut is marked');

# A verify miss is bounded to its own column and carries the same redaction.
my $miss_uuid = open_write_turn();
is(subs::guide_turn_result($miss_uuid, 1, 'music', undef, 'unverified', undef, undef,
	'the player did not resume'), 1, 'an unverified write is recorded');
$row = turn_by_uuid($miss_uuid);
is($row->{'verify_miss'}, 'the player did not resume',
	'the read-back miss lands in verify_miss');
is($row->{'action_ok'}, '1', 'and the write itself stays ok');
subs::guide_turn_result($miss_uuid, 1, 'music', undef, 'unverified', undef, undef, 'x' x 400);
$row = turn_by_uuid($miss_uuid);
cmp_ok(length($row->{'verify_miss'} // ''), '<=', 255, 'a long verify miss is bounded');
like($row->{'verify_miss'}, qr/\.\.\.\z/, 'and the cut is marked');

my $staged_uuid = open_write_turn();
is(subs::guide_turn_result($staged_uuid, 1, 'market', 'st-1', 'staged'), 1,
	'a staged proposal is recorded');
is(subs::guide_turn_result($staged_uuid, 1, 'market', 'st-1', 'confirmed'), 1,
	'a confirmation still upgrades it');
$row = turn_by_uuid($staged_uuid);
is($row->{'outcome'}, 'confirmed', 'staged upgrades to confirmed');

# guide_turn_outcome keeps the same rule.
is(subs::guide_turn_outcome($uuid, 'ran'), 1, 'guide_turn_outcome answers ok on a proven turn');
$row = turn_by_uuid($uuid);
is($row->{'outcome'}, 'confirmed', 'and leaves the confirmed outcome intact');

my $default_uuid = open_write_turn();
is(subs::guide_turn_result($default_uuid, 1, '', '', undef), 1,
	'an omitted outcome still updates the turn');
$row = turn_by_uuid($default_uuid);
is($row->{'outcome'}, 'worked', 'an ok result defaults to worked');
ok(!defined $row->{'action_app'}, 'an empty app leaves action_app null');
ok(!defined $row->{'action_result_uuid'}, 'an empty result uuid leaves the column null');

my $fail_uuid = open_write_turn();
is(subs::guide_turn_result($fail_uuid, 0, undef, undef, undef), 1,
	'a failed result updates the turn');
$row = turn_by_uuid($fail_uuid);
is($row->{'action_ok'}, '0', 'a failed result stores action_ok 0');
is($row->{'outcome'}, 'failed', 'a failed result defaults to failed');

is(subs::guide_turn_result('', 1, 'market', 'x', 'ran'), 0,
	'an empty turn uuid is refused');
is(subs::guide_turn_result($fail_uuid, 1, '', '', ''), 0,
	'an empty outcome is refused as guide_turn_outcome refuses one');
is(subs::guide_turn_result('no-such-turn', 1, '', '', 'ran'), 0,
	'an unknown turn updates nothing');

my $loader = read_file(root() . '/lib/JawnOS/Domain/Loader.pm');
like($loader, qr/\bguide_turn_result\b/, 'the domain loader exposes guide_turn_result');

# ------------------------------------------------------------ the outcome route
{
	package GuideOutcomeTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

my $route_uuid = open_write_turn();
my $c = GuideOutcomeTestController->new(param => {
	turn => $route_uuid, ok => 1, app => 'market', result_uuid => 'r-9', outcome => 'confirmed',
});
Manager::action_37715($c);
is($c->{'rendered'}->{'ok'}, 1, 'the outcome route answers ok for a known turn');
is($c->{'rendered'}->{'turn'}, $route_uuid, 'and echoes the turn');
$row = turn_by_uuid($route_uuid);
is($row->{'action_ok'}, '1', 'the route stores the result');
is($row->{'action_app'}, 'market', 'the route stores the app');
is($row->{'action_result_uuid'}, 'r-9', 'the route stores the result uuid');
is($row->{'outcome'}, 'confirmed', 'the route stores the outcome');

my $unknown = GuideOutcomeTestController->new(param => {
	turn => 'unknown-turn', ok => 1, outcome => 'ran',
});
Manager::action_37715($unknown);
is($unknown->{'rendered'}->{'ok'}, 0, 'an unknown turn answers ok:0');
ok(!exists $unknown->{'rendered'}->{'turn'}, 'and names no turn');

my $no_outcome = GuideOutcomeTestController->new(param => {
	turn => $route_uuid, ok => 0, outcome => '',
});
Manager::action_37715($no_outcome);
is($no_outcome->{'rendered'}->{'ok'}, 0, 'an empty outcome is refused by the route');

{
	require 'JawnOS/Routes.pm';
	my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
	is($route{'post /manager/help/outcome'}, 'action_37715', 'the outcome route names its action');
	ok(defined &Manager::action_37715, 'the outcome action exists');
}

# ------------------------------------------------------------ the act controller
# A read verb is finished when the browser has it; a write stays open for the
# executor's report. The model's own response carries neither.
{
	local *subs::rightNow = sub { 1800000000000 };
	local *subs::device_setter = sub { 'computer' };
	local *subs::setting_grabber = sub { undef };
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::voice_funnel_scope = sub { { ok => 0 } };
	local *subs::guide_turn_prune = sub { 0 };
	local *help::actions_prompt = sub { '' };
	local *help::live_verb_names = sub { { records => 1, create => 1 } };
	local *Manager::guide_resolve_action = sub { $_[0] };
	my $model_text = '';
	local *subs::render_in_subprocess = sub {
		my ($cc, $job, $cb) = @_;
		$cb->($cc, { text => $model_text, thinking => '' });
	};

	my $act = sub {
		my ($text) = @_;
		$model_text = $text;
		my $ctrl = GuideOutcomeTestController->new(param => {
			model => 'qwen3:8b',
			context => '{}',
			transcript => encode_json([ { role => 'user', content => 'do it' } ]),
			page => '',
		});
		Manager::action_34818($ctrl);
		return ($ctrl->{'rendered'}, $ctrl->{'rendered'}->{'turn'});
	};

	my ($read_out, $read_turn) = $act->(encode_json({ action => 'records', kind => 'appointment' }));
	is($read_out->{'action'}->{'action'}, 'records', 'the read action is returned');
	$row = turn_by_uuid($read_turn);
	is($row->{'action'}, 'records', 'the read verb is on the turn');
	is($row->{'action_ok'}, '1', 'a read verb is marked ok at insert time');
	ok(!defined $row->{'action_app'}, 'a read needs no app');
	ok(!defined $row->{'action_result_uuid'}, 'a read needs no result uuid');

	my ($write_out, $write_turn) = $act->(encode_json({ action => 'create', app => 'market', title => 'milk' }));
	is($write_out->{'action'}->{'action'}, 'create', 'the write action is returned');
	$row = turn_by_uuid($write_turn);
	is($row->{'action'}, 'create', 'the write verb is on the turn');
	ok(!defined $row->{'action_ok'}, 'a write verb stays null for the executor');
	ok(!defined $row->{'action_app'}, 'a write verb records no app yet');
	ok(!defined $row->{'action_result_uuid'}, 'a write verb records no result yet');

	# The program branch runs server-side, so it must record its own result;
	# otherwise the write verb's null action_ok would stay null forever.
	{
		local *Manager::guide_verb_execute = sub {
			return { ok => 1, speech => 'Program built.', app => 'program', uuid => 'prog-1' };
		};
		my ($prog_out, $prog_turn) = $act->(encode_json({ action => 'program', do => 'build' }));
		is($prog_out->{'action'}->{'action'}, 'say', 'a program turn answers with speech');
		$row = turn_by_uuid($prog_turn);
		is($row->{'action'}, 'program', 'the program verb is on the turn');
		is($row->{'action_ok'}, '1', 'a program turn records its result');
		is($row->{'action_app'}, 'program', 'and the app it touched');
		is($row->{'action_result_uuid'}, 'prog-1', 'and the result uuid');
		is($row->{'outcome'}, 'ran', 'and its ran outcome');
	}
	{
		local *Manager::guide_verb_execute = sub { return 'no such command: program' };
		my ($bad_out, $bad_turn) = $act->(encode_json({ action => 'program', do => 'build' }));
		$row = turn_by_uuid($bad_turn);
		is($row->{'action_ok'}, '0', 'a failed program turn records a failure');
		is($row->{'outcome'}, 'failed', 'with the failed outcome');
	}
}

# ------------------------------------------------------------ the verb fallback
# The browser has no local branch for an app action or a learned verb, so it
# posts the turn to /manager/help/verb and the route records what ran.
{
	my $app_turn = open_write_turn({ action => 'app' });
	local *Manager::app_action_execute = sub {
		return { ok => 1, speech => 'Added it to Market.', app => 'market', data => { uuid => 'appt-42' } };
	};
	my $vc = GuideOutcomeTestController->new(param => {
		action => encode_json({ action => 'app', app => 'market', do => 'add' }),
		turn => $app_turn, app => 'market',
	});
	Manager::action_36856($vc);
	is($vc->{'rendered'}->{'ok'}, 1, 'the app action answers ok');
	is($vc->{'rendered'}->{'observation'}, 'Added it to Market.', 'and carries the speech');
	is($vc->{'rendered'}->{'outcome'}, 'ran', 'and reports its ran outcome');
	$row = turn_by_uuid($app_turn);
	is($row->{'action_ok'}, '1', 'the app action is recorded as run');
	is($row->{'action_app'}, 'market', 'the app action records its app');
	is($row->{'action_result_uuid'}, 'appt-42', 'the result uuid is taken from the route data');
	is($row->{'outcome'}, 'ran', 'the app action outcome is ran');

	my $proposal_turn = open_write_turn({ action => 'app' });
	local *Manager::app_action_execute = sub {
		return { ok => 0, confirm => 1, speech => 'Confirm adding it.', staged => 'stage-9', app => 'market' };
	};
	$vc = GuideOutcomeTestController->new(param => {
		action => encode_json({ action => 'app', app => 'market', do => 'add' }),
		turn => $proposal_turn, app => 'market',
	});
	Manager::action_36856($vc);
	is($vc->{'rendered'}->{'ok'}, 1, 'a confirm proposal answers ok');
	is($vc->{'rendered'}->{'observation'}, 'Confirm adding it.', 'and carries the question');
	is($vc->{'rendered'}->{'outcome'}, 'staged', 'and reports the staged outcome');
	is($vc->{'rendered'}->{'staged'}, 'stage-9', 'and carries the staged id');
	is($vc->{'rendered'}->{'confirm'}, 1, 'and the confirmation flag');
	$row = turn_by_uuid($proposal_turn);
	is($row->{'action_ok'}, '1', 'a confirm proposal is recorded as ok');
	is($row->{'outcome'}, 'staged', 'with the staged outcome');
	is($row->{'action_result_uuid'}, 'stage-9', 'and keeps the staged id');

	my $verified_turn = open_write_turn({ action => 'app' });
	local *Manager::app_action_execute = sub {
		return { ok => 1, speech => 'Paused.', verified => 1, observed => { playing => 0 } };
	};
	$vc = GuideOutcomeTestController->new(param => {
		action => encode_json({ action => 'app', app => 'music', do => 'pause' }),
		turn => $verified_turn, app => 'music',
	});
	Manager::action_36856($vc);
	is($vc->{'rendered'}->{'ok'}, 1, 'a verified app action answers ok');
	is($vc->{'rendered'}->{'outcome'}, 'verified', 'a read-back match reports verified');
	is($vc->{'rendered'}->{'verified'}, 1, 'and sets the verified flag');
	is($vc->{'rendered'}->{'observed'}->{'playing'}, 0, 'and carries the observed data');
	$row = turn_by_uuid($verified_turn);
	is($row->{'outcome'}, 'verified', 'the verified outcome is recorded on the turn');

	my $miss_turn = open_write_turn({ action => 'app' });
	local *Manager::app_action_execute = sub {
		return {
			ok => 1, speech => 'Pressed stop. But the player is still playing.',
			verified => 0, observed => { ok => 1, playing => 1 },
			verify_miss => 'the player is still playing', verify_seen => 'playing is 1',
		};
	};
	$vc = GuideOutcomeTestController->new(param => {
		action => encode_json({ action => 'app', app => 'music', do => 'transport' }),
		turn => $miss_turn, app => 'music',
	});
	Manager::action_36856($vc);
	is($vc->{'rendered'}->{'outcome'}, 'unverified', 'a missed read-back reports unverified');
	is($vc->{'rendered'}->{'observation'},
		'Pressed stop. But the player is still playing. Observed: playing is 1.',
		'a missed read-back names the value it saw for the next step');
	is($vc->{'rendered'}->{'verify_miss'}, 'the player is still playing',
		'and still carries the plain miss');
	$row = turn_by_uuid($miss_turn);
	is($row->{'outcome'}, 'unverified', 'the turn records the unverified outcome');
	is($row->{'verify_miss'}, 'the player is still playing',
		'and keeps the sentence the read-back missed on for the audit');

	my $learned_turn = open_write_turn({ action => 'learned_thing' });
	local *Manager::guide_verb_execute = sub { return 'no such command: learned_thing' };
	$vc = GuideOutcomeTestController->new(param => {
		action => encode_json({ action => 'learned_thing' }),
		turn => $learned_turn,
	});
	Manager::action_36856($vc);
	is($vc->{'rendered'}->{'ok'}, 0, 'an unknown learned verb answers ok:0');
	$row = turn_by_uuid($learned_turn);
	is($row->{'action_ok'}, '0', 'an unknown learned verb is recorded as failed');
	ok(!defined $row->{'action_result_uuid'}, 'with no result uuid');
	is($row->{'outcome'}, 'failed', 'and the failed outcome');

	my $ran_turn = open_write_turn({ action => 'learned_ok' });
	local *Manager::guide_verb_execute = sub { return 'ran the thing' };
	$vc = GuideOutcomeTestController->new(param => {
		action => encode_json({ action => 'learned_ok' }),
		turn => $ran_turn, app => 'market',
	});
	Manager::action_36856($vc);
	is($vc->{'rendered'}->{'ok'}, 1, 'a learned verb answers ok');
	$row = turn_by_uuid($ran_turn);
	is($row->{'action_ok'}, '1', 'a learned verb is recorded as run');
	is($row->{'action_app'}, 'market', 'the learned verb records the app it names');
	is($row->{'outcome'}, 'ran', 'and the ran outcome');
}

# ------------------------------------------------------------ the browser wiring
{
	my $js = read_file(root() . '/public/js/manager/help.js');
	like($js, qr/function helpDoAction\(a, cb, turn, panel\)/, 'helpDoAction takes the turn and the page panel');
	like($js, qr/function helpTurnOutcome\(turn, payload\)/, 'the outcome helper takes the turn');
	like($js, qr{\$\.post\('/manager/help/outcome'}, 'the helper posts the outcome route');
	like($js, qr{/manager/help/verb', \{ action: JSON\.stringify\(a\), turn: turn, app: a\.app \|\| \(typeof pageAgentApp === 'function' \? pageAgentApp\(panel\) : ''\)}, 'the verb fallback sends the turn and the window app');
	like($js, qr/turn: turn, ok: payload\.ok \? 1 : 0/, 'the helper passes the turn and ok');
	like($js, qr/result_uuid: r\.staged, outcome: 'staged'/, 'create reports the staged uuid');
	like($js, qr/result_uuid: p\.uuid, outcome: 'confirmed'/, 'create reports the promoted uuid');
	like($js, qr/result_uuid: \(r\.uuid \|\| id\), outcome: 'confirmed'/, 'promote reports the real appointment');
	like($js, qr/helpTurnOutcome\(turn, \{ ok: 1, outcome: 'undone' \}\)/, 'undo reports the undone outcome');
	like($js, qr/helpTurnOutcome\(turn, \{ ok: 1, result_uuid: drop, outcome: 'discarded' \}\)/, 'discard reports the discarded outcome');
	my $part = read_file(root() . '/public/js/manager/help/02_converse_coding_wiring.js');
	like($part, qr/\}, r && r\.turn, null\);/, 'the browser passes the turn and names no page panel');
	my $manager = read_file(root() . '/public/js/chunks/assistant.js');
	like($manager, qr/\}, r && r\.turn, panel\);/, 'the assistant chat passes the turn and its own panel to helpDoAction');
	my $controller = read_file(root() . '/lib/JawnOS/Controller/manager_help.pm');
	like($controller, qr/my %GUIDE_READ_VERB = map \{ \$_ => 1 \} qw\(/, 'the read verbs live in one place');
	like($controller, qr/my %GUIDE_WRITE_VERB = map \{ \$_ => 1 \} qw\(/, 'the write verbs live beside them');
	like($controller, qr/action_ok => \(defined \$verb_kind && \$verb_kind eq 'read'\) \? 1 : undef/,
		'only a read verb is marked ok at insert time');
	unlike($controller, qr/action_result_uuid => \(\$action && ref \$action/, 'the model no longer supplies the result');
}

# ---- the rate nudge -------------------------------------------------------
# A short label beside the thumbs makes the feedback the ledger learns from
# visible, on both surfaces, without turning the answer into a survey. The
# verdict still lands on the two votes, not on the label.
{
	my $help = read_file(root() . '/public/js/manager/help.js');
	like($help, qr/class="help_chat_rate"/, 'the Help answer carries a Rate this label');
	like($help, qr/jawnosHelpTourText\('Rate this'\)/, 'the Help label is translated on demand');
	like($help, qr/\.help_chat_vote'\)\.first\(\)\.attr\('verdict', 'good'\)/, 'the good verdict stays on the first vote');
	like($help, qr/\.help_chat_vote'\)\.last\(\)\.attr\('verdict', 'bad'\)/, 'the bad verdict stays on the last vote');

	my $assistant = read_file(root() . '/public/js/chunks/assistant.js');
	like($assistant, qr/class="assistant_rate"/, 'the associate answer carries a Rate this label');
	like($assistant, qr/jawnosT\('Rate this'\)/, 'the associate label is translated on demand');
	like($assistant, qr/\.assistant_vote'\)\.first\(\)\.attr\('verdict', 'good'\)/, 'the associate good verdict stays on the first vote');
	like($assistant, qr/\.assistant_vote'\)\.last\(\)\.attr\('verdict', 'bad'\)/, 'the associate bad verdict stays on the last vote');
}

done_testing();
