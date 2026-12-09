# tests-for: lib/JawnOS/Manager/Part29.pm lib/JawnOS/Manager/Part28.pm lib/JawnOS/Domain/Ai.pm perl/help.pl perl/gb/03_engines_and_tools.pl lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/CapabilityLang.pm
# covers:    A merged definition is listed to the model and executed by name.
#            Its body terms become action objects in order, its slots bind from
#            the model's args, a missing or unknown arg is refused, the surface
#            and voice gates apply per step, a write is held once as a whole
#            program, a compute or run-command definition needs the fingerprint
#            (and compute evaluates once unlocked), a drifted source is refused, and a
#            jawncode source on request_tool creates a definition rather than a
#            binding.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require 'JawnOS/Manager/Part29.pm';

subs::preload($_) for qw(
	agent_tool_active_definitions agent_tool_active_bindings
	agent_tool_definition_validate agent_tool_definition_source agent_tool_create
	agent_tool_reading_source agent_tool_reading_name
	capability_lang_hash
	setting_grabber setting_setter
	private_reachable_now private_revealed
	run_command rightNow unformat_name compute_eval
	db_insert device_setter random_string_creator
);

package FakeController;
sub new { return bless {}, shift }

package main;

my (@DEFS, @calls, @setter, @commands, @writer, @inserts);
my $stored;
my $reachable = 0;
my $revealed  = 0;
my $clock     = 1000;

# The executor's collaborators. A definition is data, so nothing here opens the
# live database or touches a running service.
{
	local *subs::agent_tool_active_definitions = sub { return [ @DEFS ] };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::setting_grabber = sub { return 'on' };
	local *subs::setting_setter = sub { push @setter, { %{ $_[0] || {} } }; return 1 };
	local *subs::private_reachable_now = sub { return $reachable ? 1 : 0 };
	local *subs::private_revealed = sub { return $revealed ? 1 : 0 };
	local *subs::run_command = sub { push @commands, [ @_ ]; return 1 };
	local *subs::unformat_name = sub { return defined $_[0] ? "$_[0]" : '' };
	local *subs::random_string_creator = sub { return 'uuid-' . (++$clock) };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::db_insert = sub {
		my ($table, $row) = @_;
		push @inserts, { table => $table, row => { %{ $row || {} } } };
		return 1;
	};
	local *subs::rightNow = sub { return ++$clock };
	local *Manager::appointment_writer = sub {
		my ($c, $row) = @_;
		push @writer, { %{ $row || {} } };
		return 1;
	};
	local *Manager::guide_duration_ms = sub { return undef };
	local *Manager::guide_when_ms = sub { return 123456 };
	local *Manager::media_unlock_device = sub { return 'dev-12345678' };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		push @calls, { %{ $action || {} } };
		return { ok => 1, speech => 'did ' . (($action && $action->{'do'}) // 'it') };
	};
	local *Manager::app_action_pending_store = sub {
		my ($opts, $payload) = @_;
		$stored = { %{ $payload || {} } };
		return 'a' x 24;
	};
	local *Manager::help_search = sub { return { count => 1 } };
	local *Manager::help_search_summary = sub { return 'found it' };
	local *Websocket::console_command = sub { return 'console' };
	local *Websocket::send = sub { return 1 };

	my $c = FakeController->new;

	sub make_def {
		my ($source, %opts) = @_;
		my $v = subs::agent_tool_definition_validate($source, %opts);
		die 'validate failed: ' . join(', ', @{ $v->{'errors'} || [] }) unless $v->{'ok'};
		return {
			name => $v->{'name'}, source => $v->{'source'},
			compiled => $v->{'compiled'}, spec_hash => $v->{'hash'},
		};
	}

	# A read capability with two say terms around a declared read action whose
	# folder parameter is a required slot.
	my $read_source = '(define-capability (mail_count)'
		. ' (words "count a mail folder") (desc "count the threads in a folder")'
		. ' (surfaces :voice :guide)'
		. ' (slots (folder string required))'
		. ' (does (say "first") (app "email" "count" (folder $folder)) (say "last")))';
	my $read_def = make_def($read_source);

	# A write capability: the whole list is confirmed once, then resumes.
	my $write_source = '(define-capability (nudge_level)'
		. ' (words "nudge the volume") (desc "set the volume to a level")'
		. ' (surfaces :voice :guide)'
		. ' (slots (level string required))'
		. ' (does (say "okay") (app "sound" "set_target" (volume $level))))';
	my $write_def = make_def($write_source);

	# A program over two supporting capabilities: the steps run in order.
	my $program_source = '(define-capability (say_one) (words "one") (desc "say one")'
		. ' (surfaces :guide) (does (say "one")))'
		. '(define-capability (say_two) (words "two") (desc "say two")'
		. ' (surfaces :guide) (does (say "two")))'
		. '(program both (call "say_one") (call "say_two"))';
	my $program_def = make_def($program_source);

	# ---- the prompt lists a merged definition -----------------------------
	@DEFS = ($read_def, $write_def, $program_def);
	my $prompt = help::actions_prompt(undef, 0, '');
	like($prompt, qr/"action":"mail_count"/, 'the prompt lists the capability definition');
	like($prompt, qr/"folder":"\.\.\."/, 'and its declared slot');
	like($prompt, qr/count the threads in a folder/, 'and its description');
	like($prompt, qr/"action":"both"/, 'the prompt lists the program definition');
	like($prompt, qr/READY CAPABILITIES/, 'the live abilities block names definitions');
	like($prompt, qr/HOUSE MACROS/, 'the guide prompt lists the house macros');
	like($prompt, qr/\(nudge-volume by\)/, 'with a macro call shape and parameter');
	my $voice_prompt = help::actions_prompt(undef, 0, '', 1, 'voice');
	unlike($voice_prompt, qr/HOUSE MACROS/, 'the wrist prompt does not carry the macro shelf');
	my $verbs = help::live_verb_names();
	ok($verbs->{'mail_count'}, 'a definition is on the guide allow-list');
	ok($verbs->{'both'}, 'a program definition is on the allow-list');

	# ---- a single page read is handed to the browser as a gesture --------
	my $reading_source = subs::agent_tool_reading_source({
		name => 'programming_pace', target => 'time.pace.week', app => 'appointment',
		words => 'how much programming am I on pace to do this week',
		desc => 'read the Programming window reading',
	});
	like($reading_source, qr/\(define-capability \(programming_pace\)/,
		'a learned reading source names its capability');
	like($reading_source, qr/\(page "read" \(target "time\.pace\.week"\)/,
		'and compiles to one page read');
	my $reading_valid = subs::agent_tool_definition_validate($reading_source);
	ok($reading_valid->{'ok'}, 'the reading source validates')
		or diag explain $reading_valid->{'errors'};
	is($reading_valid->{'effect'}, 'read', 'a learned reading is a read');

	my $reading_def = make_def($reading_source);
	@DEFS = ($reading_def);
	my $gesture = Manager::guide_verb_execute($c, { action => 'programming_pace' });
	ok(ref $gesture eq 'HASH', 'a page reading returns a result');
	ok(ref $gesture->{'gesture'} eq 'HASH', 'a page reading is handed to the browser as a gesture');
	is($gesture->{'gesture'}{'do'}, 'read', 'the gesture is a read');
	is($gesture->{'gesture'}{'target'}, 'time.pace.week', 'it carries the stable target');
	is($gesture->{'gesture'}{'app'}, 'appointment', 'and the appointment scope');

	# ---- a read definition runs its terms in order; the slot binds --------
	@DEFS = ($read_def);
	@calls = ();
	my $ran = Manager::guide_verb_execute($c, { action => 'mail_count', folder => 'inbox' });
	ok(ref $ran eq 'HASH' ? $ran->{'ok'} : 1, 'a read definition runs') if ref $ran eq 'HASH';
	is(scalar @calls, 1, 'the app term ran once');
	is($calls[0]{'app'}, 'email', 'the app term names its app');
	is($calls[0]{'do'}, 'count', 'and its do');
	is($calls[0]{'params'}{'folder'}, 'inbox', 'the model arg fills the slot');
	like(ref $ran eq 'HASH' ? ($ran->{'speech'} // '') : "$ran",
		qr/first.*did count.*last/, 'the terms ran in order');

	# ---- a missing or unknown argument is refused ------------------------
	@calls = ();
	$stored = undef;
	my $missing = Manager::guide_verb_execute($c, { action => 'mail_count' });
	like(ref $missing eq 'HASH' ? ($missing->{'error'} // '') : "$missing",
		qr/folder/, 'a missing required slot is named');
	is(scalar @calls, 0, 'and nothing ran');
	is($stored, undef, 'and nothing was held');

	my $unknown = Manager::guide_verb_execute($c, { action => 'mail_count', folder => 'inbox', mystery => 'x' });
	like(ref $unknown eq 'HASH' ? ($unknown->{'error'} // '') : "$unknown",
		qr/mystery/, 'an unknown argument is refused');

	# ---- a write is held once as a whole program -------------------------
	@DEFS = ($write_def);
	@calls = ();
	$stored = undef;
	my $held = Manager::guide_verb_execute($c, { action => 'nudge_level', level => 'low' });
	ok(ref $held eq 'HASH' && $held->{'confirm'} && defined $held->{'staged'},
		'a write definition is proposed once');
	ok($stored && ($stored->{'kind'} // '') eq 'program', 'the held payload is a program');
	ok($stored && $stored->{'definition'}, 'the held payload keeps the definition flag');
	ok($stored && ($stored->{'steps'} || [])->[1], 'the expanded steps are held');
	is($stored->{'steps'}[1]{'params'}{'volume'}, 'low', 'the slot is bound in the held step');
	is(scalar @calls, 0, 'nothing ran before the confirmation');

	@calls = ();
	my $resumed = Manager::guide_verb_execute($c, {
		action => 'program', steps => $stored->{'steps'},
	}, { resume => 1, definition => 1 });
	ok(ref $resumed eq 'HASH' && $resumed->{'ok'}, 'the held definition resumes');
	is($calls[0]{'do'}, 'set_target', 'and its write step runs');
	is($calls[0]{'params'}{'volume'}, 'low', 'with the bound slot');

	# ---- per-step voice and surface gates --------------------------------
	@calls = ();
	my $answers = Manager::guide_verb_execute($c,
		{ action => 'nudge_level', level => 'low' },
		{ voice => 1, voice_controls => { level => 'answers', types => {} } });
	ok(ref $answers eq 'HASH' && !$answers->{'ok'}, 'a write definition is refused at answers');
	like($answers->{'error'} // '', qr/Step 2/, 'and the refusal names the step');
	is(scalar @calls, 0, 'and the write never ran');

	@DEFS = ($read_def);
	@calls = ();
	my $read_answers = Manager::guide_verb_execute($c,
		{ action => 'mail_count', folder => 'inbox' },
		{ voice => 1, voice_controls => { level => 'answers', types => {} } });
	ok(ref $read_answers eq 'HASH' && $read_answers->{'ok'},
		'a read definition still runs at answers (its own steps are gated)');

	my $guide_only = make_def('(define-capability (guide_only)'
		. ' (words "guide only") (desc "guide only") (surfaces :guide)'
		. ' (does (say "guide")))');
	@DEFS = ($guide_only);
	my $wrong_surface = Manager::guide_verb_execute($c,
		{ action => 'guide_only' }, { voice => 1, voice_controls => { level => 'full', types => {} } });
	ok(ref $wrong_surface eq 'HASH' && !$wrong_surface->{'ok'},
		'a guide-only definition is refused on the voice surface');
	like($wrong_surface->{'error'} // '', qr/available here/, 'and says it is not available here');

	# ---- a program definition runs its steps in order --------------------
	@DEFS = ($program_def);
	my $both = Manager::guide_verb_execute($c, { action => 'both' });
	like(ref $both eq 'HASH' ? ($both->{'speech'} // '') : "$both",
		qr/one.*two/, 'a program definition runs its steps in order');

	# ---- compute and run-command need the fingerprint -------------------
	my $compute_def = make_def('(define-capability (do_math)'
		. ' (words "do math") (desc "do math") (surfaces :guide)'
		. ' (does (compute "1+1")))', fingerprint => 1);
	@DEFS = ($compute_def);
	$reachable = 0;
	$revealed = 0;
	my $no_fp = Manager::guide_verb_execute($c, { action => 'do_math' });
	like(ref $no_fp eq 'HASH' ? ($no_fp->{'error'} // '') : "$no_fp",
		qr/fingerprint/, 'compute is refused without the fingerprint unlock');

	$reachable = 1;
	$revealed = 1;
	my $with_fp = Manager::guide_verb_execute($c, { action => 'do_math' });
	ok(ref $with_fp eq 'HASH' && $with_fp->{'ok'},
		'compute runs with the fingerprint unlock');
	is(ref $with_fp eq 'HASH' ? $with_fp->{'speech'} : $with_fp, '2',
		'and the computed value is spoken');

	my $run_def = make_def('(define-capability (run_it)'
		. ' (words "run it") (desc "run it") (surfaces :guide)'
		. ' (does (run-command "echo hi")))', fingerprint => 1);
	@DEFS = ($run_def);
	$reachable = 0;
	$revealed = 0;
	@commands = ();
	my $run_no_fp = Manager::guide_verb_execute($c, { action => 'run_it' });
	like(ref $run_no_fp eq 'HASH' ? ($run_no_fp->{'error'} // '') : "$run_no_fp",
		qr/fingerprint/, 'run-command is refused without the fingerprint unlock');
	is(scalar @commands, 0, 'and nothing ran');

	$reachable = 1;
	$revealed = 1;
	@commands = ();
	$stored = undef;
	my $run_held = Manager::guide_verb_execute($c, { action => 'run_it' });
	ok(ref $run_held eq 'HASH' && $run_held->{'confirm'}, 'a run-command definition is held as a write');
	my $run_resumed = Manager::guide_verb_execute($c, {
		action => 'program', steps => $stored->{'steps'},
	}, { resume => 1, definition => 1 });
	ok(ref $run_resumed eq 'HASH' && $run_resumed->{'ok'}, 'it resumes with the fingerprint granted');
	is(scalar @commands, 1, 'and the command runs');
	is($commands[0][1], 'echo hi', 'with the term\'s command');

	# ---- a drifted source is refused ------------------------------------
	my $drift = { %$read_def };
	$drift->{'source'} = '(define-capability (mail_count)'
		. ' (words "count a mail folder") (desc "count a different thing")'
		. ' (surfaces :voice :guide)'
		. ' (slots (folder string required))'
		. ' (does (say "different")))';
	@DEFS = ($drift);
	my $moved = Manager::guide_verb_execute($c, { action => 'mail_count', folder => 'inbox' });
	like(ref $moved eq 'HASH' ? ($moved->{'error'} // '') : "$moved",
		qr/changed since it was approved/, 'a compiled hash that no longer matches is refused');

	my $broken = { %$read_def };
	$broken->{'source'} = '(define-capability (mail_count)';
	@DEFS = ($broken);
	my $bad = Manager::guide_verb_execute($c, { action => 'mail_count', folder => 'inbox' });
	like(ref $bad eq 'HASH' ? ($bad->{'error'} // '') : "$bad",
		qr/no longer compiles/, 'a source that no longer compiles is refused');

	# ---- the term -> action mapping -------------------------------------
	my $mix = make_def('(define-capability (mix_reads)'
		. ' (words "mix reads") (desc "mix reads") (surfaces :guide)'
		. ' (does (say "hello") (find "keys") (open-app "music") (tool "find" (query "wallet"))'
		. ' (set-setting "sound" "target" "low")))');
	# set-setting makes this a write list; resume runs it directly.
	@DEFS = ($mix);
	@calls = ();
	@setter = ();
	$stored = undef;
	my $mix_held = Manager::guide_verb_execute($c, { action => 'mix_reads' });
	ok(ref $mix_held eq 'HASH' && $mix_held->{'confirm'}, 'the mixed definition is held once');
	my $mix_run = Manager::guide_verb_execute($c, {
		action => 'program', steps => $stored->{'steps'},
	}, { resume => 1, definition => 1 });
	ok(ref $mix_run eq 'HASH' && $mix_run->{'ok'}, 'the mixed definition resumes');
	like($mix_run->{'speech'} // '', qr/hello.*found it.*opened the music window.*found it/,
		'say, find, open_app and tool map to their actions in order');
	is(scalar @setter, 1, 'set_setting maps to its existing verb');
	is($setter[0]{'app'}, 'sound', 'with the app');
	is($setter[0]{'setting'}, 'target', 'and the setting');
	is($setter[0]{'value'}, 'low', 'and the value');

	# A tool term cannot smuggle a different action through a parameter.
	my $guard = make_def('(define-capability (tool_guard)'
		. ' (words "tool guard") (desc "tool guard") (surfaces :guide)'
		. ' (does (tool "find" (action "run_command") (query "keys"))))');
	@DEFS = ($guard);
	@commands = ();
	my $guard_run = Manager::guide_verb_execute($c, { action => 'tool_guard' });
	ok(ref $guard_run eq 'HASH' && $guard_run->{'ok'}, 'the tool guard definition runs');
	like(ref $guard_run eq 'HASH' ? ($guard_run->{'speech'} // '') : "$guard_run",
		qr/found it/, 'a tool param named action does not replace the tool');
	is(scalar @commands, 0, 'and no command runner was reached');

	# ---- toggle and stage map to their shared primitive verbs -----------
	my $toggle_def = make_def('(define-capability (toggle_house)'
		. ' (words "toggle the house") (desc "toggle the house") (surfaces :guide)'
		. ' (does (toggle "house" "on")))');
	@DEFS = ($toggle_def);
	@writer = ();
	$stored = undef;
	my $toggle_held = Manager::guide_verb_execute($c, { action => 'toggle_house' });
	ok(ref $toggle_held eq 'HASH' && $toggle_held->{'confirm'}, 'the toggle definition is held as a write');
	is_deeply($stored->{'steps'}[0],
		{ action => 'toggle', app => 'house', state => 'on' },
		'toggle maps to its action object');
	my $toggle_run = Manager::guide_verb_execute($c, {
		action => 'program', steps => $stored->{'steps'},
	}, { resume => 1, definition => 1 });
	ok(ref $toggle_run eq 'HASH' && $toggle_run->{'ok'}, 'the toggle definition resumes');
	is(scalar @writer, 1, 'the toggle primitive ran');
	is($writer[0]{'app'}, 'house', 'with the term app');
	is($writer[0]{'type'}, 'start', 'and its on state became start');
	like($toggle_run->{'speech'} // '', qr/started house/, 'and the primitive speech is used');

	my $stage_def = make_def('(define-capability (stage_thing)'
		. ' (words "stage a thing") (desc "stage a thing") (surfaces :guide)'
		. ' (does (stage "house" "tomorrow at nine" "the thing")))');
	@DEFS = ($stage_def);
	@inserts = ();
	$stored = undef;
	my $stage_held = Manager::guide_verb_execute($c, { action => 'stage_thing' });
	ok(ref $stage_held eq 'HASH' && $stage_held->{'confirm'}, 'the stage definition is held as a write');
	is_deeply($stored->{'steps'}[0],
		{ action => 'stage', app => 'house', when => 'tomorrow at nine', title => 'the thing' },
		'stage maps to its action object');
	my $stage_run = Manager::guide_verb_execute($c, {
		action => 'program', steps => $stored->{'steps'},
	}, { resume => 1, definition => 1 });
	ok(ref $stage_run eq 'HASH' && $stage_run->{'ok'}, 'the stage definition resumes');
	is(scalar @inserts, 1, 'the stage primitive ran');
	is($inserts[0]{'table'}, 'staged_appointments', 'and wrote the staged appointment table');
	is($inserts[0]{'row'}{'app'}, 'house', 'with the term app');
	is($inserts[0]{'row'}{'title'}, 'the thing', 'and its text as the title');
	is($inserts[0]{'row'}{'timestamp'}, 123456, 'and the resolved when');
	like($stage_run->{'speech'} // '', qr/staged a "the thing"/, 'and the primitive speech is used');

	# ---- slot specs: type, bounds, values and default -------------------
	# A compiled bundle may carry type/values/min/max/default. The compiler
	# changes land in parallel, so this bundle is hand-built and the recompile/
	# hash check is stubbed: what is tested is what the executor does with a spec.
	{
		local *subs::agent_tool_definition_validate = sub { return { ok => 1, hash => 'SLOT-HASH' } };
		local *subs::capability_lang_hash = sub { return 'SLOT-HASH' };

		my $level_cap = {
			name => 'set_level',
			surfaces => [ 'guide' ],
			body => [
				{ prim => 'say', text => 'set' },
				{ prim => 'app', app => 'market', do => 'list',
					params => { level => { slot => 'level' }, mode => { slot => 'mode' } } },
			],
			slots => {
				level => { type => 'number', min => 1, max => 10, required => 1 },
				mode  => { type => 'string', values => [ 'fast', 'slow' ], default => 'fast' },
			},
		};
		@DEFS = ({
			name => 'set_level', source => '(slot spec fixture)',
			compiled => { kind => 'capability', capability => $level_cap },
		});

		@calls = ();
		my $good = Manager::guide_verb_execute($c, { action => 'set_level', level => '5' });
		ok(ref $good eq 'HASH' && $good->{'ok'}, 'a bounded number slot with a default runs');
		is($calls[0]{'params'}{'level'}, '5', 'the number slot keeps its value');
		is($calls[0]{'params'}{'mode'}, 'fast', 'an absent non-required slot takes its default');

		@calls = ();
		my $slow = Manager::guide_verb_execute($c, { action => 'set_level', level => '5', mode => 'slow' });
		ok(ref $slow eq 'HASH' && $slow->{'ok'}, 'a value from the allowed set runs');
		is($calls[0]{'params'}{'mode'}, 'slow', 'and is passed through');

		@calls = ();
		my $not_number = Manager::guide_verb_execute($c, { action => 'set_level', level => 'many' });
		like(ref $not_number eq 'HASH' ? ($not_number->{'error'} // '') : "$not_number",
			qr/level.*number/, 'a non-numeric value is refused by name');
		is(scalar @calls, 0, 'and a non-numeric value runs nothing');

		@calls = ();
		my $too_low = Manager::guide_verb_execute($c, { action => 'set_level', level => '0' });
		like(ref $too_low eq 'HASH' ? ($too_low->{'error'} // '') : "$too_low",
			qr/level.*at least 1/, 'min is inclusive and names the bound');
		is(scalar @calls, 0, 'and a value below min runs nothing');

		@calls = ();
		my $too_high = Manager::guide_verb_execute($c, { action => 'set_level', level => '11' });
		like(ref $too_high eq 'HASH' ? ($too_high->{'error'} // '') : "$too_high",
			qr/level.*at most 10/, 'max is inclusive and names the bound');
		is(scalar @calls, 0, 'and a value above max runs nothing');

		@calls = ();
		my $not_allowed = Manager::guide_verb_execute($c,
			{ action => 'set_level', level => '5', mode => 'warp' });
		like(ref $not_allowed eq 'HASH' ? ($not_allowed->{'error'} // '') : "$not_allowed",
			qr/mode.*fast, slow/, 'a value outside the set is refused and names the allowed set');
		is(scalar @calls, 0, 'and an unlisted value runs nothing');

		# The program branch validates the slots of each step the same way.
		my $warm_cap = {
			name => 'warm',
			surfaces => [ 'guide' ],
			body => [ { prim => 'app', app => 'market', do => 'list',
				params => { temp => { slot => 'temp' }, room => { slot => 'room' } } } ],
			slots => {
				temp => { type => 'number', min => 10, max => 30 },
				room => { type => 'string', values => [ 'den', 'kitchen' ], default => 'den' },
			},
		};
		@DEFS = ({
			name => 'warm_house', source => '(program slot fixture)',
			compiled => {
				kind => 'program',
				capabilities => [ $warm_cap ],
				program => { steps => [ { capability => 'warm', args => {} } ] },
			},
		});

		@calls = ();
		my $warm = Manager::guide_verb_execute($c, { action => 'warm_house', temp => '20' });
		ok(ref $warm eq 'HASH' && $warm->{'ok'}, 'a program branch validates its slots and applies a default');
		is($calls[0]{'params'}{'temp'}, '20', 'the program step binds the number');
		is($calls[0]{'params'}{'room'}, 'den', 'and the absent non-required slot takes its default');

		@calls = ();
		my $warm_bad = Manager::guide_verb_execute($c, { action => 'warm_house', temp => '40' });
		like(ref $warm_bad eq 'HASH' ? ($warm_bad->{'error'} // '') : "$warm_bad",
			qr/temp.*at most 30/, 'the program branch enforces max and names the slot');
		is(scalar @calls, 0, 'and runs nothing');

		@calls = ();
		my $warm_mode = Manager::guide_verb_execute($c,
			{ action => 'warm_house', temp => '20', room => 'attic' });
		like(ref $warm_mode eq 'HASH' ? ($warm_mode->{'error'} // '') : "$warm_mode",
			qr/room.*den, kitchen/, 'the program branch enforces values and names the set');
		is(scalar @calls, 0, 'and an unlisted program value runs nothing');
	}

	# ---- request_tool with a source creates a definition -----------------
	my @created;
	local *subs::agent_tool_create = sub {
		my ($req) = @_;
		push @created, { %{ $req || {} } };
		return { ok => 1, uuid => 'tool-1' };
	};
	my $tool_source = '(define-capability (source_tool)'
		. ' (words "source tool") (desc "built from a source") (surfaces :guide)'
		. ' (does (say "source")))';
	@created = ();
	my $out = Manager::guide_verb_execute($c, {
		action => 'request_tool', words => 'source tool', effect => 'built from a source',
		source => $tool_source,
	});
	is(scalar @created, 1, 'request_tool files one request');
	is($created[0]{'kind'}, 'definition', 'a supplied source compiles to a definition');
	is($created[0]{'source'}, $tool_source, 'and the source rides on the request');
	like($out, qr/jawncode capability definition/i, 'the answer names a jawncode definition');
	like($out, qr/nothing has changed/i, 'and says nothing has changed yet');

	# A source supplied beside a declared app/do is still compiled, not
	# reclassified as a binding.
	@created = ();
	my $declared_source = '(define-capability (source_over_binding)'
		. ' (words "source over binding") (desc "source over binding") (surfaces :guide)'
		. ' (does (app "sound" "set_target" (volume "25"))))';
	Manager::guide_verb_execute($c, {
		action => 'request_tool', words => 'set the volume to 25', app => 'sound', do => 'set_target',
		params => { do => 'set_target', volume => '25' }, source => $declared_source,
	});
	is($created[0]{'kind'}, 'definition', 'a supplied source is not reclassified as a binding');
	is($created[0]{'name'}, 'source_over_binding', 'the compiler names the definition');

	# The declaration carries the source argument and describes it.
	my ($request_tool) = grep { ($_->{'name'} // '') eq 'request_tool' } @gb::guide_tools;
	ok(exists $request_tool->{'args'}{'source'}, 'request_tool takes a source');
	like($request_tool->{'desc'} // '', qr/jawncode/, 'and its description names jawncode');
}

done_testing();
