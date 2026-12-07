# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Ai.pm
# covers:    Phase 2 of the conversation memory. A segment refreshes its cheap
#           summary as it grows. An explicit recall phrase or a named entity
#           reads the guide_turn archive, skips the working window and comes back
#           as RECALLED in the act prompt. A spoken follow-up ("pause it", "turn
#           it up") is scoped from the memory focus before the router, while a
#           named new subject or a stale focus is left alone. The voice prompt
#           carries the same focus/last-action/recent block.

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

subs::preload($_) for qw(
	guide_turn_open guide_turn_result guide_turn_prune guide_turn_recent
	guide_memory_load guide_memory_save guide_memory_note guide_memory_result
	guide_memory_recall
	memory_new memory_normalize memory_focus_update memory_window
	memory_prompt_block memory_rank memory_recall_query memory_switch_detected
	memory_storage_form memory_focus_fresh memory_segment_summary
	memory_summary_should_refresh memory_summary_text
	voice_memory_scope voice_conversation_prompt voice_brain voice_conversation_for
	voice_controls_for _voice_brain_turn _voice_turn_ledger_ok
	db_query db_insert update_database
	setting_setter setting_grabber rightNow device_setter
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-memory-recall-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::db_query("delete from settings where app = ? and setting like ?", '__president', 'guide_memory_%');

my $CLOCK = 1_800_000_000_000;
my $DEVICE = 'memory-recall-test';

sub seed_turns {
	my ($conversation, $n, $cig_turn, $cig_late) = @_;
	subs::db_query('delete from guide_turn where conversation = ?', $conversation);
	for my $i (1 .. $n) {
		my $is_cig = ($i == $cig_turn || ($cig_late && $i == $cig_late)) ? 1 : 0;
		subs::db_insert('guide_turn', {
			uuid => $conversation . '-u' . $i,
			timestamp => $CLOCK - ($n - $i) * 60_000,
			conversation => $conversation,
			surface => 'act',
			device => $DEVICE,
			question => $is_cig ? 'how much did I spend on cigarettes' : "weather forecast number $i",
			answer => $is_cig ? '$285.73 in 2026' : 'Cold and clear.',
			topic => $is_cig ? 'money' : 'weather',
		});
	}
}

# ---------------------------------------------------------------- archive recall
{
	seed_turns('recall-1', 120, 5, 118);
	local *subs::rightNow = sub { $CLOCK };
	local *subs::device_setter = sub { $DEVICE };

	my $ranked = subs::guide_memory_recall('recall-1', 'what did I say about cigarettes earlier',
		{ now => $CLOCK, limit => 5 });
	ok(@$ranked, 'an explicit recall phrase reads the archive');
	is($ranked->[0]{'uuid'}, 'recall-1-u5', 'the old cigarette turn ranks first');
	is($ranked->[0]{'turn'}, 5, 'and carries its turn number');
	ok(!grep({ ($_->{'uuid'} // '') eq 'recall-1-u118' } @$ranked),
		'a matching turn inside the working window is not recalled');

	my $named = subs::guide_memory_recall('recall-1', 'what about Cigarettes', { now => $CLOCK });
	ok(@$named, 'a named entity also triggers recall');
	is($named->[0]{'uuid'}, 'recall-1-u5', 'and finds the same old turn');

	my $none = subs::guide_memory_recall('recall-1', 'what is the weather today', { now => $CLOCK });
	is(scalar @$none, 0, 'a query with no recall trigger reads nothing');

	my $unrelated = subs::guide_memory_recall('recall-1', 'what did I say about xylophones earlier',
		{ now => $CLOCK });
	is(scalar @$unrelated, 0, 'an explicit phrase with no archive overlap recalls nothing');
	seed_turns('recall-short', 4, 1, 0);
	my $short = subs::guide_memory_recall('recall-short',
		'what did I say about cigarettes earlier', { now => $CLOCK, limit => 5 });
	is(scalar @$short, 0, 'a short thread recalls nothing already in RECENT');

	my $before_that = subs::guide_memory_recall('recall-1',
		'what did I say about cigarettes before that', { now => $CLOCK, limit => 5 });
	is(($before_that->[0] || {})->{'uuid'}, 'recall-1-u5',
		'a "before that" phrase still recalls the old turn');

	my $bare_before = subs::guide_memory_recall('recall-1',
		'what about the weather before', { now => $CLOCK, limit => 5 });
	is(scalar @$bare_before, 0, 'a bare "before" is not a recall trigger');
}

# ---------------------------------------------------------------- the act prompt recalls
{
	local *subs::rightNow = sub { $CLOCK };
	local *subs::device_setter = sub { $DEVICE };
	my $transcript = [
		{ role => 'user', content => 'turn 119 about weather' },
		{ role => 'assistant', content => 'answer 119' },
		{ role => 'user', content => 'what did I say about cigarettes earlier' },
	];
	my $block = Manager::_guide_memory_prompt('recall-1', $transcript, [], $CLOCK);
	like($block, qr/^RECALLED \(from earlier in this conversation\):/m,
		'the act prompt carries a RECALLED block without an explicit list');
	like($block, qr/\Qcigarettes\E/, 'with the old fact');
	like($block, qr/turn 5/, 'citing its turn');
	unlike($block, qr/recall-1-u118/, 'the working-window duplicate is not recalled');
}

# ---------------------------------------------------------------- segment summaries
{
	local *subs::rightNow = sub { $CLOCK };
	local *subs::device_setter = sub { $DEVICE };
	my $conversation = 'summary-1';
	for my $i (1 .. 10) {
		subs::guide_memory_note($conversation . '-u' . $i, {
			conversation => $conversation,
			surface => 'act',
			timestamp => $CLOCK + $i * 1_000,
			question => "turn $i about music",
			window_app => 'music',
			action => 'say',
		});
	}
	my $memory = subs::guide_memory_load($conversation);
	is(scalar @{ $memory->{'segments'} }, 1, 'the ten turns are one segment');
	ok(length($memory->{'segments'}[0]{'summary'} // ''),
		'a grown segment gets a summary');
	like($memory->{'segments'}[0]{'summary'}, qr/turn 10/,
		'and the summary names its newest line');
	like(subs::memory_summary_text($memory), qr/music/i,
		'the rolling summary names the segment subject');
}

# ---------------------------------------------------------------- voice scope from focus
{
	local *subs::rightNow = sub { $CLOCK };
	local *subs::device_setter = sub { $DEVICE };
	local *help::get = sub { return $_[0] eq 'music' ? { app => 'music', title => 'Music' } : undef };
	local *subs::voice_funnel_scope_for = sub {
		my ($id, $opts) = @_;
		return { ok => 1, id => $id, app => $id, title => $id, why => ($opts || {})->{'why'} };
	};

	my $memory = subs::memory_new('guide', 'voice-1', $CLOCK - 60_000);
	$memory = subs::memory_focus_update($memory, {
		turn => 1, timestamp => $CLOCK - 60_000, question => 'play voyager',
		app => 'music', action => 'play_music', action_app => 'music', action_ok => 1,
	});
	subs::guide_memory_save('voice-1', $memory);

	my $scope = subs::voice_memory_scope('pause it', 'voice-1', { now => $CLOCK });
	ok($scope && $scope->{'ok'}, 'a spoken ellipsis resolves a scope');
	is($scope->{'app'}, 'music', 'to the memory focus app');
	is($scope->{'why'}, 'memory', 'and marks that the memory chose it');
	is(subs::voice_memory_scope('play jazz', 'voice-1', { now => $CLOCK }), undef,
		'an object-taking "play" goes to the matcher, not the focus');
	is(subs::voice_memory_scope('open music', 'voice-1', { now => $CLOCK }), undef,
		'a bare "open music" is not scoped from the focus');
	my $bare = subs::voice_memory_scope('pause', 'voice-1', { now => $CLOCK });
	ok($bare && $bare->{'ok'}, 'a bare transport scopes from the focus');
	my $next = subs::voice_memory_scope('next', 'voice-1', { now => $CLOCK });
	ok($next && $next->{'ok'}, 'so does a bare "next"');
	my $play_it = subs::voice_memory_scope('play it', 'voice-1', { now => $CLOCK });
	ok($play_it && $play_it->{'ok'}, 'an ellipsis lets "play" use the focus');

	is(subs::voice_memory_scope("what's the weather tomorrow", 'voice-1', { now => $CLOCK }),
		undef, 'a named new subject is left to the matcher');
	is(subs::voice_memory_scope('tell me a story', 'voice-1', { now => $CLOCK }),
		undef, 'a line with no ellipsis or control verb is not scoped from memory');
	is(subs::voice_memory_scope('pause it', '', { now => $CLOCK }),
		undef, 'no conversation means no memory scope');

	my $stale = { %{$memory}, archive => { %{ $memory->{'archive'} }, last_turn => 20 } };
	$stale->{'focus'} = { %{ $memory->{'focus'} }, turn => 1 };
	subs::guide_memory_save('voice-1', $stale);
	is(subs::voice_memory_scope('pause it', 'voice-1', { now => $CLOCK + 86_400_000 * 3 }),
		undef, 'a stale focus is never used for a pronoun');
}

# ---------------------------------------------------------------- voice prompt block
{
	local *subs::rightNow = sub { $CLOCK };
	local *subs::device_setter = sub { $DEVICE };

	my $prompt = subs::voice_conversation_prompt('voice-1', 'pause it');
	like($prompt, qr/CONVERSATION MEMORY/, 'the voice prompt names the memory block');
	like($prompt, qr/^CURRENT FOCUS:/m, 'with the current focus');
	like($prompt, qr/^LAST ACTION:/m, 'and the last action');

	# An old fact is reachable in the voice prompt too.
	seed_turns('voice-recall', 10, 1, 0);
	local *subs::device_setter = sub { $DEVICE };
	my $memory = subs::memory_new('guide', 'voice-recall', $CLOCK - 60_000);
	$memory = subs::memory_focus_update($memory, {
		turn => 10, timestamp => $CLOCK - 1_000, question => 'what about the weather',
		app => 'weather', action => 'weather', action_app => 'weather', action_ok => 1,
	});
	subs::guide_memory_save('voice-recall', $memory);
	my $recalled = subs::voice_conversation_prompt('voice-recall',
		'what did I say about cigarettes earlier');
	like($recalled, qr/RECALLED/, 'the voice prompt carries RECALLED for an old fact');
	like($recalled, qr/\Qcigarettes\E/, 'with the fact');
}

# ---------------------------------------------------------------- switch in the voice prompt
{
	local *subs::rightNow = sub { $CLOCK };
	local *subs::device_setter = sub { $DEVICE };
	my $memory = subs::memory_new('guide', 'voice-switch', $CLOCK - 60_000);
	$memory = subs::memory_focus_update($memory, {
		turn => 1, timestamp => $CLOCK - 60_000, question => 'play voyager',
		app => 'music', action => 'play_music', action_app => 'music', action_ok => 1,
	});
	$memory = subs::memory_focus_update($memory, {
		turn => 2, timestamp => $CLOCK - 30_000, question => "what's the weather",
		app => 'weather', action => 'weather', action_app => 'weather', action_ok => 1,
	});
	subs::guide_memory_save('voice-switch', $memory);
	my $prompt = subs::voice_conversation_prompt('voice-switch', 'pause it');
	like($prompt, qr/^TOPIC SWITCH: earlier "music" -> now "weather"/m,
		'the voice prompt names the durable topic switch');
}

# ---------------------------------------------------------------- the voice path is wired
{
	my $voice = read_file(root() . '/lib/JawnOS/Domain/Ai.pm');
	like($voice, qr/voice_memory_scope\(\$text, \$meta->\{'conversation'\}\)/,
		'the voice brain asks the memory for a scope before the router');
	like($voice, qr/memory_prompt_block\(\$memory, \$recent, \$recalled/,
		'and the voice conversation prompt is the shared memory block');
}

# ---------------------------------------------------------------- voice ledger result
{
	local *subs::voice_conversation_for = sub { 'voice-ledger' };
	local *subs::voice_controls_for = sub { { level => 'full', types => {} } };
	local *subs::_voice_turn_ledger_ok = sub { 1 };
	local *subs::_voice_brain_turn = sub {
		return { handled => 1, action => 'app', said => 'Done.',
			app_action => {
				ok => 1, app => 'music', kind => 'write', verified => 1,
				uuid => 'res-7', data => { uuid => 'res-7' },
			} };
	};
	my @opened;
	local *subs::guide_turn_open = sub { push @opened, $_[0]; return 'turn-1' };
	local *subs::guide_turn_prune = sub { 0 };
	local *subs::rightNow = sub { $CLOCK };

	my $r = subs::voice_brain('play it', { chip_id => 'chip', scope_app => 'music' });
	ok($r && $r->{'handled'}, 'the voice turn is handled');
	is(scalar @opened, 1, 'one ledger row opens');
	is($opened[0]{'action_result_uuid'}, 'res-7', 'the row carries the result uuid');
	is($opened[0]{'outcome'}, 'verified', 'and the result outcome');
	is($opened[0]{'action_app'}, 'music', 'and the app');
	is($opened[0]{'action_ok'}, 1, 'and its success');
}

done_testing();
