# tests-for: lib/JawnOS/Domain/PinAction.pm lib/JawnOS/Domain/Edt.pm lib/JawnOS/Controller/manager_watch.pm
# covers:    A pin prompt compiles once into a stored Guide action with no model
#            and no DB write; an empty or unknown prompt is refused rather than
#            guessed. On press, a pin carrying that action runs the action and
#            writes no appointment row, while a pin with no action keeps the old
#            press path. The setting route stores the compiled JSON and clears it
#            on a failed compile; re-assigning a different app clears it too.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(decode_json encode_json);
use File::Slurp qw(read_file);
use JawnOSTest;

# The model path builds its prompt from the help registry, the same file the
# manager loads; JawnOSTest already loaded gb.pl, so this is only help.
require './perl/help.pl';

my $root = root();

subs::preload($_) for qw(
	pin_prompt_compile pin_action_run edt_button_presser
	guide_turn_action_rule guide_turn_action_fast guide_turn_open
);

# --- compile: the pin families, read as data with no model -------------------
# Volume and transport are the two shapes a pin is actually pointed at. The
# target is resolved against injected roster rows, so this needs no DB.
my @pin_rows = (
	{ signatorial => 'SELF', hostname => 'me', device => 'computer', connection => 'active' },
	{ signatorial => 'LAP', hostname => 'laptop', device => 'computer', connection => 'active' },
	{ signatorial => 'PHONE', hostname => 'phone', device => 'mobile', connection => 'active' },
);
{
	no warnings 'redefine';
	local *subs::guide_turn_action_rule = sub { undef };
	local *subs::guide_turn_action_fast = sub { undef };
	my $r = subs::pin_prompt_compile('volume down 10% on all computer devices', rows => \@pin_rows);
	ok($r->{'ok'}, 'a volume sentence compiles');
	is($r->{'source'}, 'builtin', 'from the pin family, not a model');
	is_deeply($r->{'action'}, {
		action => 'app', app => 'sound', do => 'set_volume',
		params => { delta => -10, target => 'computer' },
	}, 'it becomes the declared sound/set_volume action, narrowed to computers');

	my $play = subs::pin_prompt_compile('play', rows => \@pin_rows);
	is_deeply($play->{'action'}, {
		action => 'app', app => 'music', do => 'transport', params => { action => 'play' },
	}, 'a bare play is the music transport');

	my $pot = subs::pin_prompt_compile('set the volume to {value} on all computer devices', rows => \@pin_rows);
	is_deeply($pot->{'action'}->{'params'}, { volume => '{value}', target => 'computer' },
		'a pot prompt keeps {value} for the calibration to fill at press time');

	my $rew = subs::pin_prompt_compile('rewind 30', rows => \@pin_rows);
	is_deeply($rew->{'action'}->{'params'}, { action => 'seek_delta', delta => -30 },
		'rewind 30 seeks back thirty seconds');

	my $search = subs::pin_prompt_compile('play the beatles', rows => \@pin_rows);
	ok(!$search->{'ok'}, 'a play that names a song is not swallowed as a resume');
}

# --- compile: deterministic rule, no model ----------------------------------
# The learned fast path and the model compile are stubbed out so this is DB-free
# and never reaches a model; the clear-intent money rule is the real code here.
{
	no warnings 'redefine';
	local *subs::guide_turn_action_fast = sub { undef };
	my $r = subs::pin_prompt_compile('how much money do I have');
	ok($r->{'ok'}, 'a clear-intent prompt compiles');
	is($r->{'source'}, 'rule', 'it came from the deterministic rule, not a model');
	is($r->{'action'}->{'action'}, 'money', 'the compiled action is money');
	is($r->{'action'}->{'mode'}, 'available', 'its params are flattened beside the verb');
}

# The fast shape is { action, params }, stored as { action, %params }.
{
	no warnings 'redefine';
	local *subs::guide_turn_action_rule = sub { undef };
	local *subs::guide_turn_action_fast = sub {
		{ action => 'play_music', params => { query => 'jazz', shuffle => 1 } }
	};
	my $r = subs::pin_prompt_compile('play jazz');
	ok($r->{'ok'}, 'a learned fast action compiles');
	is($r->{'source'}, 'fast', 'and names the fast path');
	is_deeply($r->{'action'}, { action => 'play_music', query => 'jazz', shuffle => 1 },
		'params are flattened beside the verb');
}

# No deterministic match and no model: the save is refused rather than storing
# an action nobody reviewed.
{
	no warnings 'redefine';
	local *subs::guide_turn_action_rule = sub { undef };
	local *subs::guide_turn_action_fast = sub { undef };
	my $r = subs::pin_prompt_compile('frobnicate the widget', model => '');
	ok(!$r->{'ok'}, 'an unknown prompt is refused');
	is($r->{'error'}, 'no_model', 'with no_model when no model is selected');
	is($r->{'detail'}, 'no_model', 'and the detail says why');
}

{
	my $r = subs::pin_prompt_compile("  \n\t ");
	ok(!$r->{'ok'}, 'an empty prompt is refused');
	is($r->{'error'}, 'empty', 'for being empty');
}

# --- compile: the model fallback, checked against the closed registry --------
# No real model is called: model_call hands back the JSON a model would, so
# this pins the validation rather than a provider.
{
	no warnings 'redefine';
	local *subs::guide_turn_action_rule = sub { undef };
	local *subs::guide_turn_action_fast = sub { undef };

	my $good = { action => 'app', app => 'sound', do => 'set_volume', params => { volume => 50 } };
	my $r = subs::pin_prompt_compile('make it half as loud', app => 'sound', model => 'test-model',
		model_call => sub { encode_json($good) });
	ok($r->{'ok'}, 'an unmatched prompt compiles with the model');
	is($r->{'source'}, 'model', 'and names the model path');
	is_deeply($r->{'action'}, $good, 'the validated action is stored');

	my $page = subs::pin_prompt_compile('press the button on screen', app => 'sound', model => 'test-model',
		model_call => sub { encode_json({ action => 'page', do => 'press' }) });
	ok(!$page->{'ok'}, 'a screen verb is refused for a pin');
	like($page->{'detail'}, qr/^verb_not_allowed:page/, 'with the reason');

	my $unknown = subs::pin_prompt_compile('do the thing', app => 'sound', model => 'test-model',
		model_call => sub { encode_json({ action => 'app', app => 'sound', do => 'nope' }) });
	ok(!$unknown->{'ok'}, 'an undeclared app action is refused');
	like($unknown->{'detail'}, qr/^unknown_app_action:/, 'with the reason');

	my $create = subs::pin_prompt_compile('start the stereo', app => 'sound', model => 'test-model',
		model_call => sub { encode_json({ action => 'create', app => 'stereo', type => 'start' }) });
	ok(!$create->{'ok'}, 'a browser-side appointment plan is refused for a pin');
	like($create->{'detail'}, qr/^unknown_verb:create/, 'because the pin cannot run it');

	my $missing = subs::pin_prompt_compile('add it to the list', app => 'market', model => 'test-model',
		model_call => sub { encode_json({ action => 'app', app => 'market', do => 'add_item', params => {} }) });
	ok(!$missing->{'ok'}, 'a missing required value is refused');
	like($missing->{'detail'}, qr/^missing_param:text/, 'with the parameter named');

	my $none = subs::pin_prompt_compile('do the thing', model => '');
	ok(!$none->{'ok'}, 'with no model selected the prompt is refused');
	is($none->{'error'}, 'no_model', 'the error names the missing model');
	is($none->{'detail'}, 'no_model', 'and the detail agrees');

	my $program = subs::pin_prompt_compile('stereo on and play', app => 'sound', model => 'test-model',
		model_call => sub { encode_json({ action => 'program', steps => [
			{ action => 'app', app => 'sound', do => 'set_volume', params => { volume => 30 } },
			{ action => 'play_music', query => 'jazz' },
		] }) });
	ok($program->{'ok'}, 'a flat program of declared actions compiles');
	is(scalar @{ $program->{'action'}->{'steps'} || [] }, 2, 'with both steps kept');

	my $called = 0;
	subs::pin_prompt_compile('volume down 10% on all computer devices', rows => \@pin_rows,
		model => 'test-model', model_call => sub { $called++; encode_json($good) });
	is($called, 0, 'a prompt the pin families understand never calls the model');

	# The sentence's app is offered beside the pin's app, so a pin assigned to
	# sound can still say "pause the music".
	{
		my $system;
		no warnings 'redefine';
		local *subs::voice_funnel_resolve = sub { { ok => 1, app => 'music' } };
		my $r = subs::pin_prompt_compile('change the music', app => 'sound', model => 'test-model',
			model_call => sub {
				$system = $_[0];
				encode_json({ action => 'app', app => 'music', do => 'transport', params => { action => 'pause' } });
			});
		ok($r->{'ok'}, 'the sentence app is offered beside the pin app');
		like($system, qr/APP ACTIONS for sound/, 'the pin app is still offered');
		like($system, qr/APP ACTIONS for music/, 'and the app the sentence named');
	}

	{
		no warnings 'redefine';
		local *subs::voice_funnel_resolve = sub { { ok => 1, app => 'music' } };
		my $r = subs::pin_prompt_compile('flash the board', app => 'sound', model => 'test-model',
			model_call => sub { encode_json({ action => 'app', app => 'embedded', do => 'ota', params => { edt => 'microcontroller', chip_id => 'x' } }) });
		ok(!$r->{'ok'}, 'an app the model was not offered is refused');
		like($r->{'detail'}, qr/^app_not_offered:embedded/, 'with the reason');
	}

	{
		no warnings 'redefine';
		local *subs::device_setter = sub { 'microcontroller' };
		local *subs::voice_funnel_resolve = sub { { ok => 1, app => 'sound' } };
		my $r = subs::pin_prompt_compile('bring it down a touch', app => 'sound', model => 'test-model',
			model_call => sub { encode_json({ action => 'app', app => 'sound', do => 'set_volume', params => { volume => 45 } }) });
		ok(!$r->{'ok'}, 'an action whose applies excludes this machine is refused');
		is($r->{'detail'}, 'not_applicable', 'with not_applicable');
	}
}

# --- run: the executor is called as a confirmed embedded press ---------------
{
	no warnings 'redefine';
	my (@ran, @turns);
	my $fakec = bless {}, 'PinPromptFakeC';
	local *subs::controller_builder = sub { $fakec };
	local *Manager::guide_verb_execute = sub {
		push @ran, [@_];
		return 'Playing jazz.';
	};
	local *subs::guide_turn_open = sub {
		push @turns, $_[0];
		return 'turn-uuid';
	};

	my $r = subs::pin_action_run(
		undef,
		{ action => 'play_music', query => 'jazz' },
		{ device => 'watch', prompt => 'play jazz' }
	);
	ok($r->{'ok'}, 'the action ran');
	is($r->{'speech'}, 'Playing jazz.', 'its speech is returned');
	is(scalar @ran, 1, 'the executor ran once');
	is($ran[0]->[0], $fakec, 'a controller is built for a requestless press');
	is($ran[0]->[1]->{'action'}, 'play_music', 'running the stored action');
	is($ran[0]->[1]->{'confirmed'}, 1, 'the action is marked confirmed, not its options');
	is($ran[0]->[2]->{'embedded'}, 1, 'as embedded');
	is($ran[0]->[2]->{'surface'}, 'embedded', 'on the embedded surface');
	is(scalar @turns, 1, 'one guide turn is opened');
	is($turns[0]->{'surface'}, 'embedded', 'on the embedded surface');
	is($turns[0]->{'action'}, 'play_music', 'recording the verb');
	is($turns[0]->{'action_ok'}, 1, 'and its success');
}

# --- press: an action pin uses the runner; no action keeps the old path ------
# Stubbed here: pin_action_run, appointment_writer, database_grabber, rightNow,
# random_string_creator, settings_grabber, setting_grabber, setting_setter,
# time_abbrev_translator, ago_calc, signatorial_designer, controller_builder,
# embedded_operator_door, Websocket::send/console_command. Everything else
# (shorthand_name, JSON encode/decode, the branch under test) is real.
sub PinPromptFakeC::param { return undef }

my $bkey = subs::shorthand_name('button', 1) . '1';

my $press = sub {
	my ($watch_settings) = @_;
	my (@ran, @writes);
	no warnings 'redefine';
	local $subs::log = undef;
	local *subs::pin_action_run = sub {
		push @ran, [@_];
		return { ok => 1, speech => 'Playing jazz.' };
	};
	local *Manager::appointment_writer = sub { push @writes, [@_]; return {} };
	local *subs::database_grabber = sub { return (undef, undef) };
	local *subs::rightNow = sub { 1700000000000 };
	local *subs::random_string_creator = sub { 'stub-id' };
	local *subs::settings_grabber = sub { { toggle => '0', duration => '5m' } };
	local *subs::setting_grabber = sub { '' };
	local *subs::setting_setter = sub { };
	local *subs::time_abbrev_translator = sub { 300 };
	local *subs::ago_calc = sub { 0 };
	local *subs::signatorial_designer = sub { 'me' };
	local *subs::controller_builder = sub { bless {}, 'PinPromptFakeC' };
	local *subs::embedded_operator_door = sub { encode_json({ __shutup => { patience => 'keep-me' } }) };
	local *Websocket::send = sub { };
	local *Websocket::console_command = sub { '' };

	my $r = subs::edt_button_presser({
		timestamp => 1700000000000,
		room => 1,
		watch_settings => $watch_settings,
		button => 1,
		edt => 'watch',
		chip_id => 'chip',
		component => 'button',
		remote_address => '127.0.0.1',
	});
	return ($r, \@ran, \@writes);
};

my $action_door = {
	$bkey => {
		app => 'music',
		movement => 'command',
		numero => 1,
		shorthand_name => 'music',
		colour => 'abcdef',
		rgb => [171, 205, 239],
		toggle => 0,
		prompt => 'play jazz',
		action => encode_json({ action => 'play_music', query => 'jazz' }),
	},
	__specs => { room_count => 1, room_max => 1 },
	__shutup => { patience => 'keep-me' },
};

my ($r, $ran, $writes) = $press->($action_door);
ok($r->{'guide'}, 'an action pin marks the returner as a guide action');
is($r->{'app'}, 'music', 'the returner keeps the pin app');
	is($r->{'button'}, 1, 'and its button');
is($r->{'toggle'}, 0, 'and its stored toggle');
ok(!@$writes, 'no appointment row is written on the action path');
is(scalar @$ran, 1, 'the runner ran once');
is($ran->[0]->[0], undef, 'the press does not invent a browser controller');
is($ran->[0]->[1]->{'action'}, 'play_music', 'the stored action JSON is decoded and run');
is($ran->[0]->[1]->{'query'}, 'jazz', 'with its params');
is($ran->[0]->[2]->{'device'}, 'watch', 'the device is handed to the runner');
is($ran->[0]->[2]->{'chip_id'}, 'chip', 'the chip id is handed to the runner');
is($ran->[0]->[2]->{'prompt'}, 'play jazz', 'and the prompt');

my $plain_door = {
	$bkey => {
		app => 'music',
		movement => 'start',
		numero => 1,
		shorthand_name => 'music',
		colour => 'abcdef',
		rgb => [1, 2, 3],
		toggle => 0,
	},
	__specs => { room_count => 1, room_max => 1 },
	__shutup => { patience => 'keep-me' },
};

my ($r2, $ran2, $writes2) = $press->($plain_door);
ok(!$r2->{'guide'}, 'a pin with no compiled action keeps the old returner');
is($r2->{'app'}, 'music', 'with the pin app');
is($r2->{'movement'}, 'start', 'and its movement');
is(scalar @$ran2, 0, 'the runner is not used');
is(scalar @$writes2, 1, 'the old path still writes one appointment');

# --- the setting route and assign path carry the prompt ----------------------
my $watch_src = read_file("$root/lib/JawnOS/Controller/manager_watch.pm");
like($watch_src, qr/\$c->param\('setting'\) \/\/ ''\) eq 'prompt'/,
	'the setting route recognises a prompt');
like($watch_src, qr/&subs::pin_prompt_compile\(\$prompt\b/,
	'and compiles it with PinAction, scoped to the pin app');
like($watch_src, qr/delete \$entry->\{'prompt'\}/,
	'a failed or empty compile drops the prompt');
like($watch_src, qr/delete \$entry->\{'action'\}/,
	'and the stored action');

my ($assign_src) = $watch_src =~ /(sub action_43926 \{.*?\n\})/s;
ok($assign_src, 'the assign action is still one sub');
like($assign_src, qr/my \$same_app = .*\$existing->\{'app'\} eq \$app/s,
	'assign compares the old app');
like($assign_src, qr/\$same_app && defined \$existing->\{'prompt'\}/,
	'a same-app re-assign keeps the prompt');
like($assign_src, qr/\$same_app && defined \$existing->\{'action'\}/,
	'and the compiled action; a different app clears both');

my $edt_src = read_file("$root/lib/JawnOS/Domain/Edt.pm");
like($edt_src, qr/my \$stored_action;/,
	'the press reads a stored action');
like($edt_src, qr/&subs::pin_action_run\(undef, \$stored_action/,
	'and runs it through PinAction');
like($edt_src, qr/guide => 1,/,
	'marking the returner as a guide action');
like($edt_src, qr/my \$insert = &Manager::appointment_writer\(\$c,\$db_data\);/,
	'the old path still writes an appointment');

done_testing();
