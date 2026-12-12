# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Controller/manager_help.pm public/js/manager/help/02_converse_coding_wiring.js perl/help/topics_functions.pl
# covers:    The Guide's working context. A turn is folded into a per-conversation
#           memory setting (focus, last action, bounded recent questions) after
#           its ledger row lands, and the browser executor's result refines the
#           last action. The act prompt is the memory block - CURRENT FOCUS,
#           LAST ACTION, RECENT and the final guard - not the whole transcript;
#           the client posts only the last twelve user lines. A topic switch
#           leaves the old subject out of an unqualified "it", a 120-turn thread
#           stays bounded, and an old turn is still reachable through RECALLED.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use File::Slurp qw(read_file);
use JawnOSTest;

local $ENV{HOME} = sandbox();

require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';

# The domain layer is lazy: load the real definitions before any local stub, or
# a later module load would replace the stub (t/660's rule).
subs::preload($_) for qw(
	guide_turn_open guide_turn_result guide_turn_prune
	guide_memory_load guide_memory_save guide_memory_note guide_memory_result
	guide_memory_pending_get guide_memory_pending_set guide_memory_pending_clear
	guide_memory_recall
	memory_new memory_normalize memory_focus_update memory_window
	memory_prompt_block memory_rank memory_recall_query memory_switch_detected
	memory_storage_form memory_focus_fresh memory_recall_bounds memory_recall_period
	db_query db_select_simple db_insert update_database
	setting_setter setting_grabber rightNow device_setter
	ai_role_thinking_effective ai_chat_parts_with_fallback ai_parts_text json_from_model
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# Force one schema pass: this guarantees guide_turn exists in the sandbox and
# leaves a clean ledger and no memory settings behind.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-context-memory-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::db_query("delete from settings where app = ? and setting like ?", '__president', 'guide_memory_%');

my $CLOCK = 1_800_000_000_000;
my $DEVICE = 'context-memory-test';

# ---------------------------------------------------------------- adapters
{
	my $m = subs::guide_memory_load('ctx-adapter');
	is($m->{'kind'}, 'guide', 'the memory names the guide kind');
	is($m->{'conversation'}, 'ctx-adapter', 'and its conversation');
	ok(!$m->{'focus'}, 'a new conversation has no focus');

	$m = subs::memory_focus_update($m, {
		turn => 1, timestamp => $CLOCK, question => 'play voyager',
		app => 'music', action => 'play_music', action_app => 'music', action_ok => 1,
	});
	ok(subs::guide_memory_save('ctx-adapter', $m), 'the memory saves');
	my $back = subs::guide_memory_load('ctx-adapter');
	is($back->{'focus'}{'id'}, 'music', 'and loads with its focus');
	is($back->{'archive'}{'last_turn'}, 1, 'and its archive bound');

	my $other = subs::guide_memory_load('ctx-other');
	ok(!$other->{'focus'}, 'a different conversation is separate');
}

# ---------------------------------------------------------------- pending choice memory
{
	local $subs::device = $DEVICE;
	local *subs::rightNow = sub { $CLOCK };
	local *subs::device_setter = sub { $DEVICE };
	my $conv = 'ctx-pending';
	subs::db_query("delete from settings where app = ? and setting like ?",
		'__president', 'guide_memory_' . $conv);

	my $choice = {
		question => 'Which club did you mean?',
		action => { action => 'open_app', app => 'club' },
		candidates => [
			{ kind => 'club', app => 'club_north', uuid => 'u-n', name => 'North Club', construct => 'club', label => 'North Club', score => 100 },
			{ kind => 'club', app => 'club_south', uuid => 'u-s', name => 'South Club', construct => 'club', label => 'South Club', score => 95 },
		],
		single => 0,
		asked_at => $CLOCK,
	};

	# set / get / clear round-trip
	ok(subs::guide_memory_pending_set($conv, $choice), 'a pending choice saves');
	my $got = subs::guide_memory_pending_get($conv);
	ok(ref $got eq 'HASH', 'and reads back');
	is($got->{'question'}, 'Which club did you mean?', 'with its question');
	is(scalar @{ $got->{'candidates'} }, 2, 'and its candidates');
	ok(subs::guide_memory_pending_clear($conv), 'the pending choice clears');
	ok(!defined subs::guide_memory_pending_get($conv), 'and stays cleared');

	# one conversation's choice is not another's
	subs::guide_memory_pending_set('ctx-pending-other', { %$choice, turn_uuid => '' });
	ok(!defined subs::guide_memory_pending_get($conv), 'another conversation keeps its own choice');
	subs::guide_memory_pending_clear('ctx-pending-other');

	# fresh only while it still belongs to the archive's newest turn
	subs::guide_memory_note('ask-uuid', {
		conversation => $conv, surface => 'act', timestamp => $CLOCK,
		question => 'which club', action => 'ask',
	});
	subs::guide_memory_pending_set($conv, { %$choice, turn_uuid => 'ask-uuid' });
	ok(subs::guide_memory_pending_get($conv), 'a choice tied to the newest turn is fresh');
	subs::guide_memory_pending_set($conv, { %$choice, turn_uuid => 'other-uuid' });
	ok(!defined subs::guide_memory_pending_get($conv), 'a choice tied to another turn is stale');
	subs::guide_memory_pending_set($conv, { %$choice, turn_uuid => '' });
	ok(subs::guide_memory_pending_get($conv), 'an untied fresh choice is fresh');

	# fresh only within ten minutes
	subs::guide_memory_pending_set($conv, { %$choice, asked_at => $CLOCK - 601_000 });
	ok(!defined subs::guide_memory_pending_get($conv), 'a choice older than ten minutes is stale');
	subs::guide_memory_pending_set($conv, { %$choice, asked_at => $CLOCK - 599_000 });
	ok(subs::guide_memory_pending_get($conv), 'a choice just inside ten minutes is fresh');

	# note stamps the asking turn, then drops an unconsumed choice on the next
	subs::guide_memory_pending_clear($conv);
	subs::guide_memory_pending_set($conv, { %$choice, asked_at => $CLOCK, turn_uuid => '' });
	subs::guide_memory_note('ask-uuid', {
		conversation => $conv, surface => 'act', timestamp => $CLOCK,
		question => 'which club', action => 'ask',
	});
	my $stamped = subs::guide_memory_load($conv);
	is(($stamped->{'pending_choice'} || {})->{'turn_uuid'}, 'ask-uuid',
		'the asking turn stamps the pending choice with its uuid');
	ok(subs::guide_memory_pending_get($conv), 'and the stamped choice is still fresh');

	subs::guide_memory_note('next-uuid', {
		conversation => $conv, surface => 'act', timestamp => $CLOCK + 1_000,
		question => 'something else', action => 'say',
	});
	my $after = subs::guide_memory_load($conv);
	ok(!$after->{'pending_choice'}, 'an unconsumed choice is dropped on the next turn');
}

# ---------------------------------------------------------------- recall by period
# "The one from yesterday" recalls only yesterday's turns; "I mentioned last week"
# only last week's. The pending question's own row can be excluded by uuid rather
# than by a row count.
{
	my $RECALL_NOW = 1_800_000_000_000;   # a Friday, so yesterday is in this week
	local $subs::device = $DEVICE;
	local *subs::rightNow = sub { $RECALL_NOW };
	local *subs::device_setter = sub { $DEVICE };
	local *subs::clock_zone_house = sub { 'UTC' };
	my $conv = 'ctx-recall';
	subs::db_query('delete from guide_turn where conversation = ?', $conv);

	my $yesterday = $RECALL_NOW - 86_400_000;
	my $last_week = $RECALL_NOW - 7 * 86_400_000;
	subs::db_insert('guide_turn', {
		uuid => 'rec-y-club', timestamp => $yesterday, device => $DEVICE,
		conversation => $conv, surface => 'act', question => 'what about the club',
		answer => 'You mean The Club.', topic => 'clubs',
	});
	subs::db_insert('guide_turn', {
		uuid => 'rec-y-ask', timestamp => $yesterday + 1000, device => $DEVICE,
		conversation => $conv, surface => 'act', question => 'which club did you mean',
		answer => '', topic => 'clubs',
	});
	subs::db_insert('guide_turn', {
		uuid => 'rec-w-music', timestamp => $last_week, device => $DEVICE,
		conversation => $conv, surface => 'act', question => 'I mentioned music',
		answer => 'The music app.', topic => 'music',
	});

	my $yesterday_rows = subs::guide_memory_recall($conv, 'the one from yesterday',
		{ now => $RECALL_NOW, exclude_recent => 0 });
	my @yuuids = map { $_->{'uuid'} } @{ $yesterday_rows };
	ok(grep { $_ eq 'rec-y-club' } @yuuids, 'a yesterday turn is recalled by "the one from yesterday"');
	ok(!(grep { $_ eq 'rec-w-music' } @yuuids), 'a last-week turn is not');
	ok(grep { $_ eq 'rec-y-ask' } @yuuids, 'the ask row is recalled without an exclusion');

	my $excluded = subs::guide_memory_recall($conv, 'the one from yesterday',
		{ now => $RECALL_NOW, exclude_recent => 0, exclude_uuids => [ 'rec-y-ask' ] });
	my @euuids = map { $_->{'uuid'} } @{ $excluded };
	ok(!(grep { $_ eq 'rec-y-ask' } @euuids), 'the ask row is excluded by uuid');
	ok(grep { $_ eq 'rec-y-club' } @euuids, 'and the other yesterday turn survives');

	my $last_rows = subs::guide_memory_recall($conv, 'I mentioned last week',
		{ now => $RECALL_NOW, exclude_recent => 0 });
	my @luuids = map { $_->{'uuid'} } @{ $last_rows };
	ok(grep { $_ eq 'rec-w-music' } @luuids, 'a last-week turn is recalled by "I mentioned last week"');
	ok(!(grep { $_ eq 'rec-y-club' || $_ eq 'rec-y-ask' } @luuids), 'and no yesterday turn is');
}

# ---------------------------------------------------------------- turns + result
{
	local $subs::device = $DEVICE;
	local *subs::rightNow = sub { $CLOCK };
	local *subs::device_setter = sub { $DEVICE };

	my $uuid = subs::guide_turn_open({
		surface => 'act', path => 'model', conversation => 'ctx-turns',
		question => 'play voyager', window_app => 'music',
		action => 'play_music', action_app => 'music', action_ok => 1,
		timestamp => $CLOCK,
	});
	ok($uuid, 'the ledger row is written');
	my $m = subs::guide_memory_load('ctx-turns');
	is($m->{'focus'}{'id'}, 'music', 'opening a turn sets the focus');
	is($m->{'focus'}{'last_action'}{'action'}, 'play_music', 'and records the action');
	is($m->{'archive'}{'last_uuid'}, $uuid, 'the archive names the turn');

	$CLOCK += 1_000;
	ok(subs::guide_turn_result($uuid, 1, 'music', 'ep-1', 'ran'), 'the result updates the row');
	$m = subs::guide_memory_load('ctx-turns');
	is($m->{'focus'}{'last_action'}{'uuid'}, 'ep-1', 'the result uuid rides on LAST ACTION');
	is($m->{'focus'}{'last_action'}{'ok'}, 1, 'and its success');
	is($m->{'focus'}{'last_action'}{'app'}, 'music', 'and the app it touched');

	$CLOCK += 1_000;
	my $uuid2 = subs::guide_turn_open({
		surface => 'act', path => 'model', conversation => 'ctx-turns',
		question => 'check my balance', window_app => '',
		action => 'app', action_args => { app => 'money', do => 'money' },
		timestamp => $CLOCK,
	});
	$m = subs::guide_memory_load('ctx-turns');
	is($m->{'focus'}{'id'}, 'money', 'the app named in the action args becomes the focus');
	is($m->{'referents'}[0]{'id'}, 'music', 'and the old focus joins the referents');
	ok(!exists $m->{'_switch'}, 'the stored form drops the transient switch flag');
}

# ---------------------------------------------------------------- prompt: focus, switch, bound
{
	my @msgs = (
		{ role => 'user', content => 'play voyager' },
		{ role => 'assistant', content => 'Playing Voyager.' },
		{ role => 'tool', content => 'Playing Voyager.' },
		{ role => 'user', content => 'pause it' },
		{ role => 'assistant', content => '{"action":"transport","do":"pause"}' },
		{ role => 'tool', content => 'Paused.' },
		{ role => 'user', content => "what's the weather tomorrow" },
		{ role => 'assistant', content => 'Cold and clear.' },
		{ role => 'user', content => 'what about it' },
	);

	my $m = subs::memory_new('guide', 'ctx-eval', $CLOCK);
	$m = subs::memory_focus_update($m, {
		turn => 1, timestamp => $CLOCK - 180_000, question => 'play voyager',
		app => 'music', action => 'play_music', action_app => 'music', action_ok => 1,
	});
	$m = subs::memory_focus_update($m, {
		turn => 2, timestamp => $CLOCK - 120_000, question => 'pause it',
		app => 'music', action => 'transport', action_app => 'music', action_ok => 1,
	});
	my $before_switch = $m;
	is(subs::memory_switch_detected($before_switch, "what's the weather tomorrow", { now => $CLOCK }),
		1, 'a named new subject is a topic switch');
	$m = subs::memory_focus_update($m, {
		turn => 3, timestamp => $CLOCK - 60_000, question => "what's the weather tomorrow",
		app => 'weather', action => 'weather', action_app => 'weather', action_ok => 1,
	});
	subs::guide_memory_save('ctx-eval', $m);

	my $stored = subs::guide_memory_load('ctx-eval');
	is($stored->{'focus'}{'switch_turn'}, 3, 'the switch turn survives storage');
	is($stored->{'focus'}{'prev_label'}, 'music', 'and the subject it left');

	my $block = Manager::_guide_memory_prompt('ctx-eval', \@msgs, [], $CLOCK);
	like($block, qr/^CURRENT FOCUS: .*weather/mi, 'the switched-to subject is the current focus');
	unlike($block, qr/^CURRENT FOCUS: .*music/mi, 'the older Music subject does not win');
	like($block, qr/^TOPIC SWITCH: earlier "music" -> now "weather"/m,
		'the durable switch marker reaches the prompt');
	like($block, qr/^LAST ACTION:/m, 'the block names the last action');
	like($block, qr/^RECENT \(verbatim, oldest to newest\):/m, 'and carries the recent window');
	like($block, qr/Answer only the newest USER line/, 'the final guard remains');
	like($block, qr/Reply with the single next JSON action/, 'and the JSON instruction remains');
	unlike($block, qr/"do":"pause"/, 'an assistant JSON action is not replayed as a transcript line');

	# The person names Music again; a following "it" follows that fresh focus.
	my $m2 = subs::memory_focus_update($m, {
		turn => 4, timestamp => $CLOCK - 30_000, question => 'play music again',
		app => 'music', action => 'play_music', action_app => 'music', action_ok => 1,
	});
	subs::guide_memory_save('ctx-eval', $m2);
	my $back = Manager::_guide_memory_prompt('ctx-eval', [
		{ role => 'user', content => 'play music again' },
		{ role => 'assistant', content => 'Playing.' },
		{ role => 'user', content => 'pause it' },
	], [], $CLOCK);
	like($back, qr/^CURRENT FOCUS: .*music/mi, 'an explicit subject returns the focus to Music');
	is(subs::memory_switch_detected($m2, 'pause it', { now => $CLOCK }), 0,
		'an ellipsis stays with the fresh focus');

	# A stale focus is not silently reused.
	my $stale = { %{$m2}, archive => { %{ $m2->{'archive'} }, last_turn => 9 } };
	$stale->{'focus'} = { %{ $m2->{'focus'} }, turn => 4 };
	ok(!subs::memory_focus_fresh($stale, { now => $CLOCK + 86_400_000 * 3 }),
		'a focus older than its window reads as stale');

	# A long thread sends a short view.
	my @long;
	for my $n (1 .. 120) {
		push @long, { role => 'user', content => "turn $n about music" };
		push @long, { role => 'assistant', content => "answer $n" };
	}
	my $long_block = Manager::_guide_memory_prompt('ctx-eval', \@long, [], $CLOCK);
	cmp_ok(length($long_block), '<', 8000, 'a 120-turn thread keeps the prompt bounded');
	like($long_block, qr/turn 120 about music/, 'the newest line is present');
	unlike($long_block, qr/turn 40 about music/, 'an old turn is not sent verbatim');

	# That old turn is still reachable through the archive.
	my @rows = (
		{ uuid => 'u5', turn => 5, timestamp => $CLOCK - 10 * 86_400_000,
			question => 'how much did I spend on cigarettes', answer => '$285.73 in 2026' },
	);
	for my $n (6 .. 120) {
		push @rows, { uuid => "u$n", turn => $n, timestamp => $CLOCK - (120 - $n) * 60_000,
			question => "weather forecast number $n", answer => 'Cold and clear.' };
	}
	my $ranked = subs::memory_rank(\@rows, 'what did I say about cigarettes earlier',
		{ now => $CLOCK, limit => 5 });
	is($ranked->[0]{'uuid'}, 'u5', 'the turn-5 fact ranks first');
	my $recalled = Manager::_guide_memory_prompt('ctx-eval', \@long, $ranked, $CLOCK);
	like($recalled, qr/^RECALLED \(from earlier in this conversation\):/m,
		'the prompt carries a RECALLED block');
	like($recalled, qr/\Qcigarettes\E/, 'with the turn-5 fact');
	like($recalled, qr/turn 5/, 'citing the turn it came from');
	unlike($recalled, qr/turn 40 about music/, 'while still not sending the archive whole');
}

# ---------------------------------------------------------------- subject ladder
{
	my $m = subs::memory_new('guide', 'ctx-subject', $CLOCK);
	$m = subs::memory_focus_update($m, {
		turn => 1, timestamp => $CLOCK, question => 'open Voyager',
		window_app => 'music', app => 'music', action => 'open',
	});
	is($m->{'focus'}{'label'}, 'Voyager',
		'a subject named in the newest line beats the stale window app');
	is($m->{'focus'}{'id'}, 'Voyager', 'and becomes the focus itself');

	$m = subs::memory_focus_update($m, {
		turn => 2, timestamp => $CLOCK + 1_000, question => 'check the market',
		window_app => 'weather', app => 'weather', action => 'app',
		app_names => [ 'market', 'weather', 'music' ],
	});
	is($m->{'focus'}{'id'}, 'market',
		'a lower-case app named in the line beats the window app');

	$m = subs::memory_focus_update($m, {
		turn => 3, timestamp => $CLOCK + 2_000, question => 'show it',
		window_app => 'music', app => 'music', action => 'show', action_app => 'music',
		result_entity => { kind => 'episode', id => 'ep-9', label => 'Voyager' },
	});
	is($m->{'focus'}{'id'}, 'ep-9', 'the action result entity becomes the subject');
	is($m->{'focus'}{'label'}, 'Voyager', 'with the name the result carries');
}

# ---------------------------------------------------------------- the act route uses it
{
	package ContextMemoryController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

my $CAPTURED;
sub run_act {
	my ($question, $conversation, $app, $transcript) = @_;
	my $c = ContextMemoryController->new(param => {
		model      => 'test-model',
		topic      => '',
		context    => encode_json({ app => $app }),
		page       => '',
		controls   => '',
		conversation => $conversation,
		transcript => encode_json($transcript),
	});
	{
		local $subs::device = $DEVICE;
		local *subs::rightNow = sub { $CLOCK };
		local *subs::device_setter = sub { $DEVICE };
		local *subs::guide_turn_action_rule = sub { undef };
		local *subs::guide_turn_action_fast = sub { undef };
		local *subs::guide_turn_prune = sub { 0 };
		local *subs::voice_funnel_resolve = sub { { ok => 0 } };
		local *subs::clock_zone_house = sub { 'UTC' };
		local *subs::clock_zone_text = sub { 'Sunday, December 06 2026, 12:00pm UTC' };
		local *subs::ai_role_thinking_effective = sub { 0 };
		local *subs::ai_chat_parts_with_fallback = sub {
			my ($model, $fallback, $messages) = @_;
			$CAPTURED = $messages;
			return ([ { type => 'text', text => '{"action":"say","text":"Here is a story."}' } ], undef);
		};
		local *help::actions_prompt = sub { '' };
		local *help::prompt_tool_set = sub { undef };
		local *help::data_plan_question = sub { undef };
		local *help::media_intent_plan = sub { undef };
		local *help::quick_reply_plan = sub { undef };
		local *help::_rule_intent_plan = sub { undef };
		local *help::money_spend_plan = sub { undef };
		local *help::binding_verb_names = sub { [] };
		local *help::live_verb_names = sub { { say => 1, find => 1 } };
		local *Manager::guide_resolve_action = sub { $_[0] };
		local *Manager::_guide_music_now = sub { '' };
		local *subs::render_in_subprocess = sub {
			my ($cc, $job, $cb) = @_;
			$cb->($cc, $job->());
		};
		Manager::action_34818($c);
	}
	return ($c->{'rendered'} || {}, $CAPTURED);
}

{
	local $subs::device = $DEVICE;
	local *subs::device_setter = sub { $DEVICE };
	local *subs::rightNow = sub { $CLOCK };
	my $seed = subs::memory_new('guide', 'ctx-run', $CLOCK - 60_000);
	$seed = subs::memory_focus_update($seed, {
		turn => 1, timestamp => $CLOCK - 60_000, question => 'play voyager',
		app => 'music', action => 'play_music', action_app => 'music',
		action_ok => 1, action_result_uuid => 'ep-1',
	});
	subs::guide_memory_save('ctx-run', $seed);

	my @transcript;
	for my $n (1 .. 120) {
		push @transcript, { role => 'user', content => "turn $n about music" };
		push @transcript, { role => 'assistant', content => "answer $n" };
	}
	push @transcript, { role => 'user', content => 'can you tell me a story about the sea' };

	my ($reply, $messages) = run_act('can you tell me a story about the sea',
		'ctx-run', 'music', \@transcript);
	ok(ref $messages eq 'ARRAY' && @$messages, 'the model is called with one prompt');
	my ($user) = grep { ($_->{'role'} // '') eq 'user' } @$messages;
	like($user->{'content'}, qr/^CURRENT FOCUS: .*music/mi,
		'the act prompt carries the stored focus');
	like($user->{'content'}, qr/^LAST ACTION: .*action=play_music ok=1/m,
		'and the last action the model took');
	like($user->{'content'}, qr/^RECENT \(verbatim, oldest to newest\):/m,
		'and a recent window');
	cmp_ok(length($user->{'content'}), '<', 8000,
		'a 120-turn transcript does not make the act prompt unbounded');
	unlike($user->{'content'}, qr/turn 40 about music/,
		'the act prompt does not post the old transcript whole');

	my $after;
	{
		local *subs::device_setter = sub { $DEVICE };
		$after = subs::guide_memory_load('ctx-run');
	}
	is($after->{'archive'}{'last_turn'}, 2, 'the new turn is folded into the memory');
	is($after->{'focus'}{'id'}, 'music', 'the focus survives the turn');
	is($after->{'focus'}{'last_action'}{'action'}, 'say', 'and the last action is the one just taken');
}

# ---------------------------------------------------------------- client posts a window
{
	my $js = read_file(root() . '/public/js/manager/help/02_converse_coding_wiring.js');
	like($js, qr/function helpTranscriptWindow/, 'the client has a transcript window helper');
	like($js, qr/transcript: JSON\.stringify\(helpTranscriptWindow\(12\)\)/,
		'and posts only that window');
	unlike($js, qr/transcript: JSON\.stringify\(jawnos_help_chat\)/,
		'the whole client thread is no longer posted');
}

# ---------------------------------------------------------------- passing vs subject
{
	my $m = subs::memory_new('guide', 'ctx-passing', $CLOCK);
	$m = subs::memory_focus_update($m, {
		turn => 1, timestamp => $CLOCK, question => 'I was watching Voyager and need money',
		window_app => 'video', app => 'video', action => 'say',
	});
	isnt($m->{'focus'}{'id'}, 'Voyager', 'a passing Voyager mention does not become the focus');

	my $b = subs::memory_focus_update(subs::memory_new('guide', 'ctx-balance', $CLOCK), {
		turn => 1, timestamp => $CLOCK, question => 'check my balance',
		window_app => 'music', app => 'music', action => 'app',
		action_args => { app => 'money', do => 'money' },
	});
	is($b->{'focus'}{'id'}, 'money', 'the money action beats a Music window');

	my $named = subs::memory_focus_update(subs::memory_new('guide', 'ctx-named', $CLOCK), {
		turn => 1, timestamp => $CLOCK, question => 'open Voyager', window_app => 'music', action => 'open',
	});
	is($named->{'focus'}{'label'}, 'Voyager', 'a named subject is not overridden by a stale window app');
}

done_testing();
