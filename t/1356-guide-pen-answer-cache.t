# tests-for: lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Sent.pm
# covers:    The Guide's and the solo Pen's short-TTL answer caches. The Guide
#           key now carries the person and the resolved conversation, so two
#           people on one device and two characters never share an answer; a
#           successful write still clears it and the 30s expiry still applies.
#           Solo Pen caches a plain reply under the conversation, person, newest
#           user row, model and a digest of the memory stamp; a repeat within
#           45s avoids the model call, a new message misses, a reply that
#           generated media is never stored, and an expired entry falls through.
#           The Pen counter is kept per machine in a map, so one machine's hits
#           never inflate another's, and the reset clears only the local entry -
#           never the Guide's turn ledger.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';
require JawnOS::Domain::Loader;

# Load every real definition before any local stub: a later lazy load would
# otherwise replace the stub (t/660's rule).
subs::preload($_) for qw(
	pen_message
	guide_turn_open guide_turn_result guide_turn_prune
	guide_turn_action_rule guide_turn_action_fast guide_resolve_action
	guide_conversation_key guide_active_character
	cache_get cache_set cache_delete
	db_select_simple db_query update_database
	setting_setter setting_grabber rightNow device_setter setting_machine_device
	voice_funnel_resolve clock_zone_house clock_zone_text
	ai_role_thinking_effective render_in_subprocess json_from_model ago_calc
	settings_grabber pen_settings pen_setting_get pen_setting_set
	pen_answer_cache_stats pen_answer_cache_count pen_answer_cache_reset
	note_encrypter note_decrypter
	ai_generation_instruction ai_first_json_object ai_extract_generation_action
	memory_new memory_normalize memory_storage_form memory_focus_update
	memory_window memory_prompt_block memory_rank memory_recall_query
	memory_summary_should_refresh memory_segment_summary
	manager_file_maker unix_socket_sender html_text
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# Force one schema pass: this guarantees `cache`, `guide_turn` and
# `pen_messages` exist in the sandbox and leaves a clean ledger behind.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-pen-answer-cache-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::db_query('delete from pen_messages');
subs::db_query('delete from cache where app = ? and context in (?, ?)', '__president', 'guide_answer', 'pen_answer');

my $CLOCK = 1_800_000_000_000;
my $DEVICE = 'answer-cache-test';
my $PEN_DEVICE = 'pen-cache-test';

sub clear_guide_cache {
	subs::db_query('delete from cache where app = ? and context = ?', '__president', 'guide_answer');
}

sub clear_pen_cache {
	subs::db_query('delete from cache where app = ? and context = ?', '__president', 'pen_answer');
}

sub turn_by_uuid {
	my ($uuid) = @_;
	return subs::db_query('select * from guide_turn where uuid = ?', $uuid)->hashes->[0];
}

# ---- the Guide key names the person and the conversation -------------------
{
	my $q = 'How much money do I have?';
	my $base = Manager::_guide_answer_key($q, 'act', 'music', $DEVICE, 'person-a', 'character:jawn:person:person-a');
	my $other_person = Manager::_guide_answer_key($q, 'act', 'music', $DEVICE, 'person-b', 'character:jawn:person:person-b');
	my $other_character = Manager::_guide_answer_key($q, 'act', 'music', $DEVICE, 'person-a', 'character:strawbeery:person:person-a');
	isnt($base, $other_person, 'two people on one device do not share an answer key');
	isnt($base, $other_character, 'two characters in one person\'s thread do not share an answer key');
	my $same = Manager::_guide_answer_key('how  much   money do i have', 'act', 'music', $DEVICE, 'person-a', 'character:jawn:person:person-a');
	is($base, $same, 'the person and conversation ride along without splitting case or spacing');
	my $unknown = Manager::_guide_answer_key($q, 'act', 'music', $DEVICE);
	ok(length $unknown, 'a caller that cannot know the person still gets a safe key');
	isnt($unknown, $base, 'and it is not interchangeable with a known person');
}

{
	package AnswerCacheTestController;
	sub new {
		my ($class, %args) = @_;
		return bless { %args, rendered => undef }, $class;
	}
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub session { return $_[0]->{'session'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

# One /help/act turn with every outside reader stubbed: the model is the only
# thing that can run, and it is counted instead.
sub run_act {
	my ($question, $model_text, $person, $character) = @_;
	$character = 'jawn' unless defined $character && length $character;
	my $model_calls = 0;
	my $c = AnswerCacheTestController->new(
		param => {
			model      => 'test-model',
			topic      => '',
			context    => '{}',
			page       => '',
			controls   => '',
			transcript => encode_json([ { role => 'user', content => $question } ]),
		},
		session => { (defined $person && length $person) ? (person_uuid => $person) : () },
	);
	{
		local $subs::device = $DEVICE;
		local *subs::rightNow = sub { $CLOCK };
		local *subs::device_setter = sub { $DEVICE };
		local *subs::guide_active_character = sub { $character };
		local *subs::guide_turn_action_rule = sub { undef };
		local *subs::guide_turn_action_fast = sub { undef };
		local *subs::guide_turn_prune = sub { 0 };
		local *subs::voice_funnel_resolve = sub { { ok => 0 } };
		local *subs::clock_zone_house = sub { 'UTC' };
		local *subs::clock_zone_text = sub { 'Sunday, December 06 2026, 12:00pm UTC' };
		local *subs::ai_role_thinking_effective = sub { 0 };
		local *subs::setting_grabber = sub { undef };
		local *subs::ago_calc = sub { $_[1] // $CLOCK };
		local *help::actions_prompt = sub { '' };
		local *help::prompt_tool_set = sub { undef };
		local *help::data_plan_question = sub { undef };
		local *help::money_spend_plan = sub { undef };
		local *help::binding_verb_names = sub { [] };
		local *help::live_verb_names = sub {
			return { say => 1, money => 1, create => 1, find => 1, data => 1 };
		};
		local *Manager::guide_resolve_action = sub { $_[0] };
		local *Manager::_guide_music_now = sub { '' };
		local *subs::render_in_subprocess = sub {
			my ($cc, $job, $cb) = @_;
			$model_calls++;
			$cb->($cc, { text => $model_text, thinking => '' });
		};
		Manager::action_34818($c);
	}
	return ($c->{'rendered'} || {}, $model_calls);
}

# One /help/verb call with the executors stubbed to a fixed reply.
sub run_verb {
	my ($action, $turn, $reply) = @_;
	my $c = AnswerCacheTestController->new(param => {
		action => encode_json($action),
		turn   => defined $turn ? $turn : '',
		app    => '',
	});
	{
		local $subs::device = $DEVICE;
		local *subs::rightNow = sub { $CLOCK };
		local *subs::device_setter = sub { $DEVICE };
		local *Manager::guide_verb_execute = sub { return $reply };
		local *Manager::app_action_execute = sub { return $reply };
		Manager::action_36856($c);
	}
	return $c->{'rendered'} || {};
}

# ---- a hit, a second person, then a write that clears it -------------------
{
	clear_guide_cache();
	my $question = 'How much money do I have?';

	my ($first, $calls) = run_act($question, '{"action":"money","mode":"available"}', 'person-a', 'jawn');
	is($calls, 1, 'the first question reaches the model');
	my $turn = $first->{'turn'};
	ok(defined $turn && length $turn, 'the model turn is written');
	# The audit's denominator is only honest when a checked-and-missed question
	# says so: the act path looked in the cache and found nothing.
	is(turn_by_uuid($turn)->{'cache_hit'}, '0',
		'a model turn on a question that checked the cache records an explicit miss');

	my $verb = run_verb({ action => 'money', mode => 'available' }, $turn,
		'You have $42.00 available.');
	is($verb->{'terminal'}, 1, 'the money read is terminal');

	my ($again, $calls2) = run_act('how much money do i have', '{"action":"money","mode":"available"}', 'person-a', 'jawn');
	is($calls2, 0, 'the same person and character answer without the model');
	is($again->{'action'}{'text'}, 'You have $42.00 available.', 'the cached observation is the answer');
	is(turn_by_uuid($again->{'turn'})->{'cache_hit'}, '1',
		'the cache turn records its hit beside the miss');

	my ($other_person, $calls3) = run_act($question, '{"action":"money","mode":"available"}', 'person-b', 'jawn');
	is($calls3, 1, 'a second person on the same device misses the first person\'s answer');

	my ($other_character, $calls4) = run_act($question, '{"action":"money","mode":"available"}', 'person-a', 'strawbeery');
	is($calls4, 1, 'the same person under another character misses the first character\'s answer');

	my ($person_again, $calls5) = run_act($question, '{"action":"money","mode":"available"}', 'person-a', 'jawn');
	is($calls5, 0, 'the original person and character still hit their own answer');

	# A successful write moves the house, so every cached read answer is gone.
	my $write = run_verb({ action => 'create', app => 'notes' }, $turn,
		{ ok => 1, speech => 'Made a note.' });
	is($write->{'ok'}, 1, 'the write succeeds');

	my ($after_write, $calls6) = run_act($question, '{"action":"money","mode":"available"}', 'person-a', 'jawn');
	is($calls6, 1, 'a write clears the Guide cache, so the next question reaches the model');
}

# ---- the Guide's 30s expiry ------------------------------------------------
{
	clear_guide_cache();
	my ($first, $calls) = run_act('what is on my agenda today',
		'{"action":"agenda","period":"today"}', 'person-a', 'jawn');
	is($calls, 1, 'the agenda question reaches the model');
	my $verb = run_verb({ action => 'agenda', period => 'today' }, $first->{'turn'},
		'Two appointments today.');
	is($verb->{'terminal'}, 1, 'an agenda read is terminal');

	$CLOCK += 31_000;   # past the Guide's 30s TTL
	my ($second, $calls2) = run_act('what is on my agenda today',
		'{"action":"agenda","period":"today"}', 'person-a', 'jawn');
	is($calls2, 1, 'an expired Guide entry falls through to the model');
	isnt($second->{'cached'}, 1, 'and is not marked cached');
	$CLOCK -= 31_000;
}

# ---- Pen: key shape and a solo cache hit -----------------------------------
{
	my $base = {
		conversation => 'conv-solo', person => 'person-a', user => 'u1',
		model => 'test-model', stamp => 'stamp-1',
	};
	my $key = subs::_pen_answer_key($base);
	ok(length $key, 'a solo Pen key is built');
	isnt($key, subs::_pen_answer_key({ %{$base}, person => 'person-b' }),
		'two people in one conversation do not share a key');
	isnt($key, subs::_pen_answer_key({ %{$base}, user => 'u2' }),
		'a new user row is a new key');
	isnt($key, subs::_pen_answer_key({ %{$base}, model => 'other-model' }),
		'a model switch is a new key');
	isnt($key, subs::_pen_answer_key({ %{$base}, stamp => 'stamp-2' }),
		'a changed memory stamp is a new key');
	unlike($key, qr/\bhow much money\b/, 'the key carries no private words');
}

package TestLog;
sub info { }
package main;

my %PEN_SETTINGS;
my %MAIL_SETTINGS;
my %SETTINGS;
my $MODEL_CALLS = 0;
my $GEN_CALLS = 0;
my $REPLY = 'A calm answer.';

%PEN_SETTINGS = (
	chatbot_conversation => 'conv-solo',
	chatbot_conversations => encode_json({
		'conv-solo' => {
			uuid => 'conv-solo',
			chatbot_conversation_name => 'Weather',
			chatbot_model => 'test-model',
		},
	}),
);
%MAIL_SETTINGS = (
	chatbot_model => 'test-model',
	chatbot_model_fallback => 'fallback-model',
	visual_assistant => 'vision-model',
	text_to_image_assistant => 'img-model',
);

sub seed_pen_user {
	my ($uuid, $conv, $text) = @_;
	subs::db_insert('pen_messages', {
		uuid => $uuid,
		timestamp => "$CLOCK",
		body => 'SEALED:' . $text,
		manager_file => 'jane',
		status => 'public',
		contact => 'pen',
		conversation_uuid => $conv,
	});
	return 1;
}

sub pen_call {
	my ($conv, $msg, %opts) = @_;
	$MODEL_CALLS = 0;
	$GEN_CALLS = 0;
	$CLOCK += 10_000;
	local $subs::device = $PEN_DEVICE;
	local $subs::log = bless {}, 'TestLog';
	local *subs::settings_grabber = sub {
		my ($h) = @_;
		$h ||= {};
		my $app = $h->{'app'} // '';
		return { %PEN_SETTINGS } if $app eq 'pen';
		return { %MAIL_SETTINGS } if $app eq 'mail';
		return {};
	};
	local *subs::setting_grabber = sub {
		my ($h) = @_;
		$h ||= {};
		return $SETTINGS{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') };
	};
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$h ||= {};
		$SETTINGS{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') } = $h->{'value'};
		return { app => $h->{'app'}, setting => $h->{'setting'}, value => $h->{'value'} };
	};
	local *subs::rightNow = sub { $CLOCK };
	local *subs::unix_socket_sender = sub { 1 };
	local *subs::manager_file_maker = sub { $_[0] eq 'pen' ? 'pen-reply' : 'jane' };
	local *subs::html_text = sub { defined $_[0] ? $_[0] : '' };
	local *subs::note_encrypter = sub { defined $_[1] ? 'SEALED:' . $_[1] : undef };
	local *subs::note_decrypter = sub {
		my $c = $_[1];
		return '' unless defined $c && length $c;
		$c =~ s/^SEALED://;
		return $c;
	};
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::ai_chat_parts_with_fallback = sub {
		my ($model, $fallback, $messages, $thinking, $role, $wire_opts) = @_;
		$MODEL_CALLS++;
		return ([ { type => 'text', text => $REPLY } ], undef);
	};
	local *subs::generate_ai_media = sub {
		$GEN_CALLS++;
		return ('/images/generated/x.png', [ { name => 'x.png', src => '/images/generated/x.png' } ]);
	};
	local *Websocket::mail_send = sub { 1 };
	local *Websocket::send = sub { 1 };
	local *Websocket::console_command = sub { 'console' };

	my ($reply, $attachments) = subs::pen_message({
		msg => $msg,
		uuid => $opts{'uuid'} || 'reply-uuid',
		msg_data => { uuid => $opts{'uuid'} || 'reply-uuid' },
		conversation_uuid => $conv,
		type => 'chat',
		mail_contact => 'pen',
		pen_person => $opts{'person'} || 'person-a',
		pen_person_name => 'Test Person',
		pen_person_relation => '',
	});
	return ($reply, $attachments);
}

sub pen_cache_rows {
	my $rows = subs::db_query('select count(*) as c from cache where app = ? and context = ?',
		'__president', 'pen_answer')->hashes->[0];
	return $rows ? ($rows->{'c'} + 0) : 0;
}

# The counter the production code wrote, read from the same stubbed settings
# store pen_call uses. The stubs are local to pen_call, so a post-call read
# through the real subs::pen_answer_cache_stats would reach the real database.
sub pen_counter {
	my $raw = $SETTINGS{ 'pen' . "\x1f" . 'answer_cache_stats' };
	return {} unless defined $raw && length $raw;
	my $stats = eval { decode_json($raw) };
	return {} unless ref $stats eq 'HASH';
	# The count is a map by machine now. These calls run one machine, so its
	# entry is the one the old flat assertions read.
	my $devices = ref $stats->{'devices'} eq 'HASH' ? $stats->{'devices'} : {};
	my ($device) = sort keys %{$devices};
	return $device ? ($devices->{$device} || {}) : {};
}

# A repeated solo turn answers from cache without the model.
{
	clear_pen_cache();
	subs::db_query('delete from pen_messages');
	%SETTINGS = ();
	seed_pen_user('u1', 'conv-solo', 'hello pen');
	$REPLY = 'A calm answer.';

	my ($first) = pen_call('conv-solo', 'hello pen');
	is($MODEL_CALLS, 1, 'the first solo turn reaches the model');
	is($first, 'A calm answer.', 'and returns its reply');
	ok(pen_cache_rows() > 0, 'a plain solo reply is cached');

	my $after_miss = pen_counter();
	is($after_miss->{'misses'}, 1, 'the first solo lookup counts a miss in the Pen counter');
	is($after_miss->{'hits'}, 0, 'with no hit yet');
	ok($after_miss->{'updated'} > 0, 'and the counter says when it was last written');

	my ($second) = pen_call('conv-solo', 'hello pen');
	is($MODEL_CALLS, 0, 'the same turn answers without another model call');
	is($second, 'A calm answer.', 'and the cached reply is the answer');

	my $after_hit = pen_counter();
	is($after_hit->{'hits'}, 1, 'the repeated solo turn counts a hit');
	is($after_hit->{'misses'}, 1, 'and leaves the miss count where it was');
}

# A new message misses; an expired entry falls through.
{
	clear_pen_cache();
	subs::db_query('delete from pen_messages');
	%SETTINGS = ();
	seed_pen_user('u2', 'conv-solo', 'a different question');
	$REPLY = 'Another answer.';

	my ($first) = pen_call('conv-solo', 'a different question');
	is($MODEL_CALLS, 1, 'a new message reaches the model');
	is($first, 'Another answer.', 'and answers');

	my ($again) = pen_call('conv-solo', 'a different question');
	is($MODEL_CALLS, 0, 'the new message now hits its own cache');

	$CLOCK += 46_000;   # past the Pen 45s TTL
	my ($expired) = pen_call('conv-solo', 'a different question');
	is($MODEL_CALLS, 1, 'an expired Pen entry falls through to the model');
	is($expired, 'Another answer.', 'and answers again');
	my $expired_stats = pen_counter();
	is($expired_stats->{'hits'}, 1, 'the counter keeps the one hit');
	is($expired_stats->{'misses'}, 2, 'and counts the expired lookup as a second miss');
	$CLOCK -= 46_000;
}

# A solo turn that generated media is never cached.
{
	clear_pen_cache();
	subs::db_query('delete from pen_messages');
	%SETTINGS = ();
	seed_pen_user('u3', 'conv-solo', 'draw me a cat');
	$REPLY = '{"action":"generate","kind":"image","prompt":"a sleepy cat"}';

	my ($reply, $attachments) = pen_call('conv-solo', 'draw me a cat');
	is($MODEL_CALLS, 1, 'the media turn reaches the model');
	is($GEN_CALLS, 1, 'and generates the image');
	ok(ref $attachments eq 'ARRAY' && scalar @{$attachments}, 'the reply carries the attachment');
	is(pen_cache_rows(), 0, 'a reply that generated media is not cached');

	my ($again) = pen_call('conv-solo', 'draw me a cat');
	is($MODEL_CALLS, 1, 'a repeat media turn reaches the model again');
	is($GEN_CALLS, 1, 'and generates again, never answering from cache');
}

# A room turn is never cached either (pen_speaker names several voices).
{
	clear_pen_cache();
	subs::db_query('delete from pen_messages');
	%SETTINGS = ();
	seed_pen_user('u4', 'conv-solo', 'room hello');
	$REPLY = 'A room answer.';
	local *subs::pen_room_participants = sub { [] };

	{
		local $subs::device = $PEN_DEVICE;
		local $subs::log = bless {}, 'TestLog';
		local *subs::settings_grabber = sub {
			my ($h) = @_;
			$h ||= {};
			my $app = $h->{'app'} // '';
			return { %PEN_SETTINGS } if $app eq 'pen';
			return { %MAIL_SETTINGS } if $app eq 'mail';
			return {};
		};
		local *subs::setting_grabber = sub {
			my ($h) = @_;
			$h ||= {};
			return $SETTINGS{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') };
		};
		local *subs::setting_setter = sub {
			my ($h) = @_;
			$h ||= {};
			$SETTINGS{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') } = $h->{'value'};
			return { app => $h->{'app'}, setting => $h->{'setting'}, value => $h->{'value'} };
		};
		local *subs::rightNow = sub { $CLOCK + 10_000 };
		local *subs::unix_socket_sender = sub { 1 };
		local *subs::manager_file_maker = sub { $_[0] eq 'pen' ? 'pen-reply' : 'jane' };
		local *subs::html_text = sub { defined $_[0] ? $_[0] : '' };
		local *subs::note_encrypter = sub { defined $_[1] ? 'SEALED:' . $_[1] : undef };
		local *subs::note_decrypter = sub {
			my $c = $_[1];
			return '' unless defined $c && length $c;
			$c =~ s/^SEALED://;
			return $c;
		};
		local *subs::ai_role_thinking_effective = sub { 0 };
		local *subs::ai_chat_parts_with_fallback = sub {
			$MODEL_CALLS++;
			return ([ { type => 'text', text => $REPLY } ], undef);
		};
		local *subs::generate_ai_media = sub { $GEN_CALLS++; return (undef, undef) };
		local *subs::the_jawn_block = sub { '' };
		local *subs::pen_char_memory_block = sub { '' };
		local *Websocket::mail_send = sub { 1 };
		local *Websocket::send = sub { 1 };
		local *Websocket::console_command = sub { 'console' };

		$MODEL_CALLS = 0;
		$GEN_CALLS = 0;
		my ($reply) = subs::pen_message({
			msg => 'room hello',
			uuid => 'room-reply',
			msg_data => { uuid => 'room-reply' },
			conversation_uuid => 'conv-solo',
			type => 'chat',
			mail_contact => 'pen',
			pen_person => 'person-a',
			pen_speaker => {
				key => 'president', character => 'president', name => 'Mr. President',
				model => '', system_message => '', media => [], vision => 0,
			},
			pen_participants => [],
			pen_buffered => 1,
		});
		is($MODEL_CALLS, 1, 'the room turn reaches the model');
		is(pen_cache_rows(), 0, 'a room turn is never cached');
		my $room_stats = pen_counter();
		ok(!$room_stats->{'hits'}, 'a room turn never counts a Pen answer-cache hit');
		ok(!$room_stats->{'misses'}, 'or a miss');
	}
}

# ---- the Pen counter is per machine, and reset clears only this one --------
{
	my %store;
	my $machine = 'machine-a';
	local *subs::setting_machine_device = sub { $machine };
	local *subs::setting_grabber = sub {
		my ($h) = @_;
		$h ||= {};
		return $store{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') };
	};
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$h ||= {};
		$store{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') } = $h->{'value'};
		return { app => $h->{'app'}, setting => $h->{'setting'}, value => $h->{'value'} };
	};
	local *subs::rightNow = sub { $CLOCK };

	subs::pen_answer_cache_count('hit');
	subs::pen_answer_cache_count('miss');
	my $a = subs::pen_answer_cache_stats();
	is($a->{'device'}, 'machine-a', 'the counter names the machine it belongs to');
	is($a->{'hits'}, 1, 'machine A keeps its hit');
	is($a->{'misses'}, 1, 'and its miss');
	is($a->{'known'}, 2, 'so both denominate its rate');

	$machine = 'machine-b';
	subs::pen_answer_cache_count('hit');
	my $b = subs::pen_answer_cache_stats();
	is($b->{'hits'}, 1, 'machine B counts its own hit');
	is($b->{'misses'}, 0, 'and does not inherit machine A\'s miss');
	is(scalar keys %{ $b->{'devices'} }, 2, 'the row keeps both machines apart');

	$machine = 'machine-a';
	my $a_again = subs::pen_answer_cache_stats();
	is($a_again->{'hits'}, 1, 'machine A\'s figures survive machine B\'s turn');
	is($a_again->{'misses'}, 1, 'including its miss');

	# The Guide's ledger is a different store. Reset must not touch it.
	subs::db_query('delete from guide_turn');
	subs::guide_turn_open({ surface => 'voice', question => 'what is on my agenda', answer => 'Two things.' });
	my $turns_before = subs::db_query('select count(*) as c from guide_turn')->hashes->[0]{'c'} + 0;

	my $reset = subs::pen_answer_cache_reset();
	is($reset->{'ok'}, 1, 'the reset writes');
	is($reset->{'hits'}, 0, 'and clears this machine\'s hits');
	is($reset->{'known'}, 0, 'and its total');
	my $b_after = subs::pen_answer_cache_stats('machine-b');
	is($b_after->{'hits'}, 1, 'machine B keeps its figures');
	my $turns_after = subs::db_query('select count(*) as c from guide_turn')->hashes->[0]{'c'} + 0;
	is($turns_after, $turns_before, 'the reset never touches the Guide turn ledger');
}

done_testing();
