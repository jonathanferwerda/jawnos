# tests-for: lib/JawnOS/Domain/Sent.pm lib/JawnOS/Domain/People.pm lib/JawnOS/Domain/Crest.pm lib/JawnOS/Controller/mail_ws.pm lib/JawnOS/Controller/manager_pen.pm lib/JawnOS/Routes/manager_pen.pm lib/JawnOS/Manager/Part39.pm lib/JawnOS/Manager/Part30.pm lib/JawnOS/Manager/Part25.pm perl/jobs.pl templates/pen/sections.html.ep templates/pen/config.html.ep templates/pen/sidebar.html.ep templates/pen/conversation.html.ep templates/apps/pen.html.ep public/js/manager/pen.js public/js/mailbox.js database/schema.sql public/js/manager/windows.js perl/help/topics_apps.pl
# covers:    Pen rooms. A conversation's participants (cast characters with
#           their own model, system notes and media kinds) normalise to one
#           shape; @Name/@all/plain addressing schedules a bounded round; a
#           buffered room turn speaks in the character's cast voice with the
#           topic and roster, reads the thread as a labelled transcript (own
#           lines assistant, others labelled user), keeps its prose beside
#           generated media, and obeys the per-message media budget; a
#           message pill resolves a Pen character or a real person's crest
#           picture for its face.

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

require JawnOS::Domain::Loader;

subs::preload($_) for qw(
	pen_message pen_room_participants pen_room_schedule pen_room_media_kinds pen_room_apply_ops pen_room_roster_diff pen_room_auto_name
	pen_room_run pen_room_visible pen_room_free_turns pen_room_media_cap pen_room_flow pen_room_live_caps pen_room_kick pen_room_tick pen_room_schedule_minutes pen_room_chair_key
	pen_setting_get pen_setting_set
	pen_char_memory_note pen_char_memory_block random_string_creator
	ai_generation_instruction ai_first_json_object
	memory_new memory_normalize memory_storage_form memory_focus_update
	memory_window memory_prompt_block memory_rank memory_recall_query
	memory_summary_should_refresh memory_segment_summary
	setting_grabber setting_setter settings_grabber
	db_query database_grabber
	suds_grabber note_encrypter note_decrypter
	manager_file_maker rightNow unix_socket_sender
	ai_role_thinking_effective ai_chat_parts_with_fallback html_text
	guide_character_normalize guide_character_name guide_character_data
	guide_character_voice guide_character_role guide_characters_list
	the_jawn_persona the_jawn_speaking_persona the_jawn_block the_jawn_relation_for
	mail_message_incoming mail_sender_picture
);

package TestLog;
sub info { }
package FakeRows;
sub new { return bless { rows => $_[1] }, $_[0] }
sub hashes { return $_[0]->{'rows'} }
package main;

my $CLOCK = 1_800_000_100_000;
my %MAILBOX;
my %SETTINGS;
my @MAIL_SENT;
my @WS_SENT;
my $CAPTURED;
my $CAPTURED_MODEL;
my $REPLY = 'Beep.';
my $GEN_CALLS = 0;
my $PIC_SRC = '';

my %MAIL_SETTINGS = (
	chatbot_conversation => 'room-a',
	chatbot_model => 'house-model',
	chatbot_model_fallback => 'fallback-model',
	visual_assistant => 'vision-model',
	text_to_image_assistant => 'img-model',
	text_to_audio_assistant => 'audio-model',
	text_to_video_assistant => 'video-model',
	chatbot_conversations => encode_json({
		'room-a' => {
			uuid => 'room-a',
			chatbot_conversation_name => 'The rota room',
			chatbot_model => 'room-model',
			chatbot_topic => 'Should we keep the washing rota?',
			chatbot_system_message => 'Be kind.',
			pen_rounds => 2,
			pen_chair => 'president',
			pen_flow => 'round',
			participants => [
				{ character => 'froggoli' },
				{ character => 'president', model => 'pres-model', media => ['image'] },
				{ character => 'alien', system_message => 'Misunderstand one word per reply.' },
			],
		},
	}),
);

sub seed_rows {
	my ($conv, $rows) = @_;
	$MAILBOX{$conv} = $rows;
	return scalar @$rows;
}

sub fake_row {
	my ($uuid, $body, $person, $seq, $attachments) = @_;
	return {
		uuid => $uuid, body => $body, person => $person,
		manager_file => (length($person // '') ? 'pen-reply' : 'jane'),
		timestamp => $CLOCK + ($seq * 1000), _seq => $seq,
		contact => 'pen', conversation_uuid => 'room-a', status => 'public',
		attachments => $attachments,
	};
}

sub call_pen {
	my ($conv, $msg, %opts) = @_;
	$CAPTURED = undef;
	$CAPTURED_MODEL = undef;
	@MAIL_SENT = ();
	@WS_SENT = ();
	$GEN_CALLS = 0;
	$CLOCK += 10_000;

	local $subs::log = bless {}, 'TestLog';
	local *subs::settings_grabber = sub { return { %MAIL_SETTINGS } };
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
	local *subs::database_grabber = sub { return () };
	local *subs::suds_grabber = sub { return 'test-suds' };
	local *subs::rightNow = sub { return $CLOCK };
	local *subs::unix_socket_sender = sub { return 1 };
	local *subs::manager_file_maker = sub { return $_[0] eq 'pen' ? 'pen-reply' : 'jane' };
	local *subs::html_text = sub { return defined $_[0] ? $_[0] : '' };
	local *subs::note_encrypter = sub { return defined $_[1] ? 'SEALED:' . $_[1] : undef };
	local *subs::note_decrypter = sub {
		my $c = $_[1];
		return '' unless defined $c && length $c;
		$c =~ s/^SEALED://;
		return $c;
	};
	local *subs::db_query = sub {
		my ($sql, @bind) = @_;
		my ($contact, $conv) = @bind;
		my @rows = grep {
			($_->{'contact'} // '') eq ($contact // '')
				&& ($_->{'conversation_uuid'} // '') eq ($conv // '')
		} @{ $MAILBOX{ $conv // '' } || [] };
		@rows = sort { ($b->{'_seq'} // 0) <=> ($a->{'_seq'} // 0) } @rows;
		my ($limit) = $sql =~ /limit\s+(\d+)/i;
		splice @rows, $limit if defined $limit && @rows > $limit;
		return FakeRows->new(\@rows);
	};
	local *subs::ai_role_thinking_effective = sub { return 0 };
	local *subs::ai_chat_parts_with_fallback = sub {
		my ($model, $fallback, $messages, $thinking, $role, $wire_opts) = @_;
		$CAPTURED = $messages;
		$CAPTURED_MODEL = $model;
		if ($wire_opts && $wire_opts->{'on_delta'}) {
			$wire_opts->{'on_delta'}->('text', $REPLY);
			return ([], undef);
		}
		return ([ { type => 'text', text => $REPLY } ], undef);
	};
	local *subs::generate_ai_media = sub {
		$GEN_CALLS++;
		return ('/images/generated/x.png', [ { name => 'x.png', src => '/images/generated/x.png' } ]);
	};
	local *subs::crest_contact_picture_src = sub { return $PIC_SRC };
	local *Websocket::mail_send = sub { push @MAIL_SENT, { %{ $_[0] || {} } }; return 1 };
	local *Websocket::send = sub { push @WS_SENT, { %{ $_[1] || {} } }; return 1 };
	local *Websocket::console_command = sub { return 'console' };

	my $conversations = decode_json($MAIL_SETTINGS{'chatbot_conversations'});
	my $participants = subs::pen_room_participants($conversations->{$conv});
	my $speaker = $opts{'speaker_key'}
		? (grep { ($_->{'key'} || '') eq $opts{'speaker_key'} } @{$participants})[0]
		: undef;

	my ($reply, $attachments) = subs::pen_message({
		msg => $msg,
		uuid => $opts{'uuid'} || 'turn-uuid',
		msg_data => { uuid => $opts{'uuid'} || 'turn-uuid' },
		conversation_uuid => $conv,
		type => 'chat',
		mail_contact => 'pen',
		pen_speaker => $speaker,
		pen_participants => $participants,
		pen_buffered => $opts{'buffered'},
		pen_media_budget => $opts{'media_budget'},
	});
	return ($reply, $attachments, $CAPTURED, $CAPTURED_MODEL, \@MAIL_SENT, $participants);
}

my $root = root();
my $conversations = decode_json($MAIL_SETTINGS{'chatbot_conversations'});
my $room = $conversations->{'room-a'};

# ---------------------------------------------------------------- participants
{
	my $parts = subs::pen_room_participants($room);
	is(scalar @{$parts}, 3, 'three mainstays normalise from the roster');
	is($parts->[0]{'name'}, 'Froggoli', 'the cast name rides along');
	is($parts->[1]{'name'}, 'Mr. President', 'the long name too');
	is($parts->[1]{'model'}, 'pres-model', 'and its own model choice');
	is_deeply($parts->[1]{'media'}, ['image'], 'and its media kinds');
	is($parts->[2]{'system_message'}, 'Misunderstand one word per reply.', 'and its own system notes');
	is_deeply(subs::pen_room_participants({}), [], 'no participants is solo Pen');
	is_deeply(subs::pen_room_participants({ participant_presets => [ { character => 'froggoli', model => 'x' } ] }), [],
		'presets for unticked rows are not room members');
	is_deeply(subs::pen_room_participants($conversations->{'room-a'}), $parts, 'normalising is repeatable');
}

# ---------------------------------------------------------------- the free-run cap helper
{
	is(subs::pen_room_free_turns({ pen_free_turns => 3 }), 3, '3 is a free-run cap');
	is(subs::pen_room_free_turns({ pen_free_turns => 6 }), 6, '6 is a free-run cap');
	is(subs::pen_room_free_turns({ pen_free_turns => 128 }), 128, '128 is a free-run cap');
	is(subs::pen_room_free_turns({ pen_free_turns => 7 }), 24, 'an unlisted cap falls back to 24');
	is(subs::pen_room_free_turns({}), 24, 'and a room with no cap keeps the default');
	is(subs::pen_room_media_cap({ pen_media_max => 0 }), 0, '0 media is a valid cap');
	is(subs::pen_room_media_cap({ pen_media_max => 3 }), 3, 'a media cap is read from the room');
	is(subs::pen_room_media_cap({}), 2, 'and the media default is 2');
	is(subs::pen_room_flow({}), 'round', 'flow defaults to round-robin');
	is(subs::pen_room_flow({ pen_flow => 'fluid' }), 'fluid', 'fluid is explicit');
	is(subs::pen_room_flow({ pen_flow => 'round' }), 'round', 'round is explicit too');
	is(subs::pen_room_flow({ pen_flow => 'wat' }), 'round', 'an unknown flow falls back to round-robin');
	local *subs::pen_setting_get = sub {
		return encode_json({ 'room-live' => { pen_free_turns => 6, pen_media_max => 1, pen_flow => 'round' } });
	};
	my $caps = subs::pen_room_live_caps('room-live', { free_turns => 24, media_cap => 2 });
	is($caps->{'free_turns'}, 6, 'the live read takes the conversation free cap');
	is($caps->{'media_cap'}, 1, 'and its media cap');
	is($caps->{'flow'}, 'round', 'and its flow');
	my $fallback = subs::pen_room_live_caps('room-missing', { free_turns => 12, media_cap => 4, flow => 'round' });
	is_deeply($fallback, { free_turns => 12, media_cap => 4, flow => 'round' }, 'a missing room keeps the run values, flow included');
}

# ----------------------------------------------------------------- field saves
{
	# Ops merge into the current conversations hash. Two windows saving
	# different fields of one room in sequence both stick — the whole-blob
	# snapshot save this replaced reverted the first window's change.
	my $char_entry = sub {
		my ($list, $character) = @_;
		return (grep { ref $_ eq 'HASH' && ($_->{'character'} // '') eq $character } @{$list})[0];
	};
	my $custom_entry = sub {
		my ($list, $name) = @_;
		return (grep { ref $_ eq 'HASH' && !length($_->{'character'} // '') && ($_->{'name'} // '') eq $name } @{$list})[0];
	};
	my $settings = { text_to_image_assistant => 'i', text_to_audio_assistant => 'a', text_to_video_assistant => 'v' };
	my $convs = {
		'room-a' => {
			chatbot_model => 'room-model',
			participants => [ { character => 'president', model => 'pres-model', media => ['image'] } ],
			participant_presets => [
				{ character => 'president', model => 'pres-model', media => ['image'] },
				{ character => 'froggoli' },
			],
		},
	};
	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'character', character => 'froggoli', field => 'model', value => 'frog-model' } ]);
	is($char_entry->($convs->{'room-a'}{'participant_presets'}, 'froggoli')->{'model'}, 'frog-model',
		'a character model op lands on its preset');
	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'character', character => 'froggoli', field => 'vision', value => 1 } ]);
	my $frog_preset = $char_entry->($convs->{'room-a'}{'participant_presets'}, 'froggoli');
	is($frog_preset->{'model'}, 'frog-model', 'a later save of another field keeps the model');
	is($frog_preset->{'vision'}, 1, 'and lands its own field beside it');

	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'tick', character => 'froggoli', on => 1 } ]);
	my $frog_live = $char_entry->($convs->{'room-a'}{'participants'}, 'froggoli');
	ok($frog_live, 'ticking in joins the room');
	is($frog_live->{'model'}, 'frog-model', 'with its preset model live');
	is($frog_live->{'vision'}, 1, 'and its preset vision live');
	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'character', character => 'froggoli', field => 'model', value => 'frog-model-2' } ]);
	is($frog_live->{'model'}, 'frog-model-2', 'a model edit mirrors onto the live entry');

	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'character', character => 'president', field => 'media', value => [] } ]);
	is_deeply($char_entry->($convs->{'room-a'}{'participant_presets'}, 'president')->{'media'}, [], 'unticking every kind stores an empty list');
	is_deeply($char_entry->($convs->{'room-a'}{'participants'}, 'president')->{'media'}, [], 'on the live entry too');
	is_deeply(subs::pen_room_media_kinds($settings, $char_entry->($convs->{'room-a'}{'participants'}, 'president')), [],
		'and an empty list allows no media kinds');
	is_deeply(subs::pen_room_media_kinds($settings, {}), ['image', 'audio', 'video'],
		'while no list at all still allows every configured kind');
	my $live_parts = subs::pen_room_participants($convs->{'room-a'});
	my $live_pres = (grep { $_->{'key'} eq 'president' } @{$live_parts})[0];
	is_deeply($live_pres->{'media'}, [], 'normalising keeps the empty list empty, not all');
	my $live_frog = (grep { $_->{'key'} eq 'froggoli' } @{$live_parts})[0];
	ok(!defined $live_frog->{'media'}, 'normalising an entry with no list gives no list');

	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'character', character => 'froggoli', field => 'model', value => '' } ]);
	ok(!exists $char_entry->($convs->{'room-a'}{'participant_presets'}, 'froggoli')->{'model'},
		'clearing a model removes the key, back to the room model');
	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'conversation', field => 'chatbot_topic', value => 'The rota?' } ]);
	is($convs->{'room-a'}{'chatbot_topic'}, 'The rota?', 'a room field op lands');
	is($convs->{'room-a'}{'chatbot_model'}, 'room-model', 'beside the untouched room fields');
	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'conversation', field => 'pen_free', value => '1' } ]);
	is($convs->{'room-a'}{'pen_free'}, '1', 'the free-run switch is a room field');
	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'conversation', field => 'pen_free', value => '0' } ]);
	is($convs->{'room-a'}{'pen_free'}, '0', 'and turns off again');
	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'conversation', field => 'pen_free_turns', value => '12' } ]);
	is($convs->{'room-a'}{'pen_free_turns'}, '12', 'the free-run cap is a room field too');
	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'conversation', field => 'pen_flow', value => 'round' } ]);
	is($convs->{'room-a'}{'pen_flow'}, 'round', 'and the flow is one');

	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'tick', character => 'president', on => 0 } ]);
	ok(!$char_entry->($convs->{'room-a'}{'participants'}, 'president'), 'ticking out leaves the room');
	ok($char_entry->($convs->{'room-a'}{'participant_presets'}, 'president'), 'but keeps its preset for next time');

	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'custom_tick', name => 'Moon Guest', on => 1 } ]);
	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'custom', name => 'Moon Guest', field => 'model', value => 'moon-model' } ]);
	my $guest = $custom_entry->($convs->{'room-a'}{'participants'}, 'Moon Guest');
	ok($guest, 'a custom tick joins it');
	is($guest->{'model'}, 'moon-model', 'and its field op lands under its name');
	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'custom', name => 'Moon Guest', field => 'name', value => 'Sun Guest' } ]);
	ok($custom_entry->($convs->{'room-a'}{'participants'}, 'Sun Guest'), 'renaming a custom row renames its entry');
	ok(!$custom_entry->($convs->{'room-a'}{'participants'}, 'Moon Guest'), 'under the old name no longer');
	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'custom', name => 'Sun Guest', field => 'name', value => '' } ]);
	ok(!$custom_entry->($convs->{'room-a'}{'participants'}, 'Sun Guest'), 'clearing the name removes the custom row');

	subs::pen_room_apply_ops($convs, 'room-a', [ { scope => 'delete_conversation' } ]);
	ok(!exists $convs->{'room-a'}, 'a delete op removes the conversation');
}

# ------------------------------------------------------------ roster diffs (join/leave lines)
{
	my $before = { participants => [ { character => 'president' } ] };
	my $after  = { participants => [ { character => 'president' }, { character => 'froggoli' } ] };
	my $ev = subs::pen_room_roster_diff($before, $after);
	is(scalar @{$ev}, 1, 'one tick in is one roster event');
	is($ev->[0]{'key'}, 'froggoli', 'naming who joined');
	is($ev->[0]{'joined'}, 1, 'as a join');
	is($ev->[0]{'name'}, 'Froggoli', 'under the name the room calls them');

	$ev = subs::pen_room_roster_diff($after, $before);
	is(scalar @{$ev}, 1, 'one tick out is one roster event');
	is($ev->[0]{'joined'}, 0, 'as a leave');
	is($ev->[0]{'key'}, 'froggoli', 'naming who left');

	is(scalar @{ subs::pen_room_roster_diff($after, $after) }, 0, 'no change is no event');
	is(scalar @{ subs::pen_room_roster_diff(undef, $after) }, 2, 'a new room\'s whole roster joins');

	my $custom = { participants => [ { character => 'president' }, { name => 'Moon Guest' } ] };
	$ev = subs::pen_room_roster_diff($before, $custom);
	is($ev->[0]{'name'}, 'Moon Guest', 'a custom tick joins under its own name');
}

# ------------------------------------------------------------ automatic names
{
	is(subs::pen_room_auto_name({ chatbot_conversation_name => 'jonversation' }, {}), '',
		'a named conversation keeps its name');
	is(subs::pen_room_auto_name({}, {}), 'Solo Pen', 'an unnamed solo room is Solo Pen');
	is(subs::pen_room_auto_name({ participants => [ { character => 'froggoli' } ] }, {}), 'Froggoli',
		'an unnamed room is named for who is in it');
	my $pair_name = subs::pen_room_auto_name(
		{ participants => [ { character => 'froggoli' }, { character => 'president' } ] }, {});
	like($pair_name, qr/Froggoli/, 'two in the room: the first is named');
	like($pair_name, qr/Mr\. President/, 'and so is the second');
	is(subs::pen_room_auto_name(
		{ chatbot_topic => '  this is to discuss jawnos, and come up with ideas to make it better.  ' }, {}),
		'this is to discuss jawnos, and come up with', 'a topic names the room, capped at a row\'s worth');
	is(subs::pen_room_auto_name({}, { 'Solo Pen' => 1 }), 'Solo Pen (2)',
		'a collision gets a number so rows stay tellable apart');
}

# ---------------------------------------------------------------- the scheduler
{
	my $parts = subs::pen_room_participants($room);
	my $keys = sub { [ map { $_->{'key'} } @{ $_[0]{'targets'} } ] };

	my $s = subs::pen_room_schedule('@Froggoli hop to it', $parts, {});
	is_deeply($keys->($s), ['froggoli'], '@Froggoli addresses Froggoli alone');
	ok($s->{'addressed'}, 'and says it was addressed');

	$s = subs::pen_room_schedule('@Mr. President, the rota?', $parts, {});
	is_deeply($keys->($s), ['president'], 'the longest cast name wins the match');

	$s = subs::pen_room_schedule('@all, discuss', $parts, {});
	is_deeply($keys->($s), [qw(froggoli president alien)], '@all invites the roster in order');

	$s = subs::pen_room_schedule('@Froggoli @Alien, together', $parts, {});
	is_deeply($keys->($s), [qw(froggoli alien)], 'leading mentions chain');

	$s = subs::pen_room_schedule('a plain message', $parts, {});
	is_deeply($keys->($s), [qw(froggoli president alien)], 'a plain message invites everyone once');
	ok(!$s->{'addressed'}, 'without claiming an addressing');

	$s = subs::pen_room_schedule('@all', $parts, { max_turns => 2 });
	is(scalar @{ $s->{'targets'} }, 2, 'the per-message turn cap bounds the round');

	$s = subs::pen_room_schedule('@Nobody here', $parts, {});
	is(scalar @{ $s->{'targets'} }, 3, 'an unknown @ falls back to the plain room invitation');
}

# ---------------------------------------------------------------- media kinds
{
	my $parts = subs::pen_room_participants($room);
	my ($president) = grep { $_->{'key'} eq 'president' } @{$parts};
	my ($froggoli) = grep { $_->{'key'} eq 'froggoli' } @{$parts};
	is_deeply(subs::pen_room_media_kinds(\%MAIL_SETTINGS, $president), ['image'],
		'a character makes only its allowed kinds');
	is_deeply(subs::pen_room_media_kinds(\%MAIL_SETTINGS, $froggoli), [qw(image audio video)],
		'no restriction means every configured kind');
	my $hint = subs::ai_generation_instruction(\%MAIL_SETTINGS, ['image']);
	like($hint, qr/"image"/, 'the instruction names the allowed kind');
	unlike($hint, qr/"audio"|"video"/, 'and not the kinds the character may not make');
}

# ---------------------------------------------------------------- a room turn
{
	seed_rows('room-a', [
		fake_row('u0', 'Shall we keep the washing rota?', '', 1),
		fake_row('f0', '<img src="/images/generated/pond.png" alt="a frog by a pond" class="chat-generated-img"/><br>', 'froggoli', 2),
		fake_row('p0', 'The rota stands unless moved.', 'president', 3),
		fake_row('u1', '@Alien what do you make of it?', '', 4),
	]);
	$REPLY = 'Beep. Odd. Water goes round.';
	my ($reply, $attachments, $messages, $model, $sent) = call_pen('room-a', '@Alien what do you make of it?', speaker_key => 'alien', buffered => 1, media_budget => 2);
	is($model, 'room-model', 'a character with no own model follows the room model');
	is($reply, $REPLY, 'a buffered turn returns its whole reply');
	is(scalar @{$sent}, 0, 'and streams nothing to the window (no PASS or JSON can flash)');

	my $system = $messages->[0]{'content'};
	like($system, qr/you are Alien/, 'the speaker\'s cast voice opens the system prompt');
	like($system, qr/Room topic: Should we keep the washing rota\?/, 'the topic rides along');
	like($system, qr/Froggoli/, 'the roster names the others');
	like($system, qr/Room notes: Be kind\./, 'the room notes ride along');
	like($system, qr/Misunderstand one word per reply\./, 'the speaker\'s own system notes ride along');
	like($system, qr/exactly the one word: PASS/, 'the PASS convention is taught');

	is($messages->[1]{'role'}, 'user', 'others\' lines arrive as user turns');
	like($messages->[1]{'content'}, qr/You: Shall we keep the washing rota\?/, 'labelled with You');
	like($messages->[1]{'content'}, qr/Froggoli: \[generated image: a frog by a pond\]/, 'a generated picture is named for the next speaker');
	like($messages->[1]{'content'}, qr/Mr\. President: The rota stands unless moved\./, 'and the President by name');
	is(scalar @{$messages}, 2, 'consecutive other-speaker lines merge into one user turn');
}

# ---------------------------------------------------------------- own lines are assistant turns
{
	seed_rows('room-a', [
		fake_row('u0', 'Froggoli, report?', '', 1),
		fake_row('f0', 'Hop one: the rota is fine.', 'froggoli', 2),
		fake_row('u1', 'And again, Froggoli?', '', 3),
	]);
	$REPLY = 'Hop two: still fine.';
	my (undef, undef, $messages) = call_pen('room-a', 'And again, Froggoli?', speaker_key => 'froggoli', buffered => 1, media_budget => 2);
	my @roles = map { $_->{'role'} } @{$messages};
	is_deeply(\@roles, [qw(system user assistant user)], 'own lines ride as assistant, the rest as labelled user');
	like($messages->[2]{'content'}, qr/Hop one: the rota is fine\./, 'its own earlier line verbatim');
}

# ---------------------------------------------------------------- the speaker's own model
{
	seed_rows('room-a', [ fake_row('u0', 'President?', '', 1) ]);
	$REPLY = 'Ruled.';
	my (undef, undef, undef, $model) = call_pen('room-a', 'President?', speaker_key => 'president', buffered => 1, media_budget => 2);
	is($model, 'pres-model', 'the character\'s configured model answers');
}

# ---------------------------------------------------------------- media: prose survives, budget binds
{
	seed_rows('room-a', [ fake_row('u0', 'Make a pond, Froggoli', '', 1) ]);
	$REPLY = 'Here is your pond. {"action":"generate","kind":"image","prompt":"a frog by a pond"}';
	my ($reply, $attachments) = call_pen('room-a', 'Make a pond, Froggoli', speaker_key => 'froggoli', buffered => 1, media_budget => 1);
	is($GEN_CALLS, 1, 'one generation in the turn when the budget allows');
	like($reply, qr/Here is your pond\./, 'the prose survives as the bubble');
	unlike($reply, qr/chat-generated-img/, 'the picture is not in the words (it rides the attachments)');
	unlike($reply, qr/\{"action":"generate"/, 'and the action JSON is not in the words either');
	is(scalar @{$attachments || []}, 1, 'and files its attachment');

	$REPLY = 'Here is your pond. {"action":"generate","kind":"image","prompt":"a frog by a pond"}';
	my ($reply2, $attachments2) = call_pen('room-a', 'Make a pond, Froggoli', speaker_key => 'froggoli', buffered => 1, media_budget => 0);
	is($GEN_CALLS, 0, 'an exhausted media budget generates nothing');
	like($reply2, qr/Here is your pond\./, 'the prose still speaks');
	unlike($reply2, qr/chat-generated-img/, 'with no picture');
	is(scalar @{$attachments2 || []}, 0, 'and no attachment');
}

# ---------------------------------------------------------------- pill faces
{
	local $subs::log = bless {}, 'TestLog';
	local *subs::crest_contact_picture_src = sub { return $PIC_SRC };
	$PIC_SRC = '/manager/people/crest_image?peer=abc&amp;stamp=1';

	my $pen_row = { uuid => 'msg-123', contact => 'pen', person => 'froggoli', manager_file => 'pen-reply', phone => undef, status => 'public' };
	my $face = subs::mail_sender_picture($pen_row, 'jane');
	is($face->{'character'}, 'froggoli', 'a Pen row resolves its speaking character');
	is($face->{'label'}, 'Froggoli', 'with the cast name for the pill');
	like($face->{'face_html'}, qr/data-style="raster"/, 'a painted character builds a painted mini');
	like($face->{'face_html'}, qr{/images/characters/froggoli/base\.png}, 'from its painted base layer');
	my $sun_row = { uuid => 'msg-123', contact => 'pen', person => 'sun', manager_file => 'pen-reply', phone => undef, status => 'public' };
	my $sun_face = subs::mail_sender_picture($sun_row, 'jane');
	like($sun_face->{'face_html'}, qr/mini-body-msg-123/, 'a vector character still builds the animated mini rig under a per-message id');
	like($sun_face->{'face_html'}, qr/mini_lid/, 'with its blink lid');
	like($sun_face->{'face_html'}, qr/data-character="sun"/, 'drawn from the vector character\'s own data');

	my $phone_row = { contact => undef, person => undef, manager_file => 'someone-else', phone => '12345', sender_app => 'testing', status => 'inbox' };
	my $pic = subs::mail_sender_picture($phone_row, 'jane');
	is($pic->{'src'}, $PIC_SRC, 'a real person\'s pill resolves their crest photo');

	my $mine = { contact => 'pen', person => '', manager_file => 'jane', phone => undef, status => 'sent' };
	is_deeply(subs::mail_sender_picture($mine, 'jane'), {}, 'our own rows wear no sender picture');

	my $custom_row = { uuid => 'c1', contact => 'pen', person => 'pen-jane-doe', subject => 'Jane Doe', manager_file => 'pen-reply', phone => undef, status => 'public' };
	my $custom_face = subs::mail_sender_picture($custom_row, 'jane');
	is($custom_face->{'label'}, 'Jane Doe', 'a custom participant\'s pill wears its filed name');
	is($custom_face->{'character'}, '', 'and no cast face');

	my $cast_list = subs::guide_characters_list();
	ok((grep { ($_->{'id'} || '') eq 'froggoli' } @{$cast_list}), 'the cast list resolves the pill\'s membership check');
}

# ---------------------------------------------------------------- custom participants, chair, schedule
{
	my $custom = subs::pen_room_participants({ participants => [ { name => 'Jane Doe', model => 'm1', media => ['audio'], vision => 1 } ] });
	is(scalar @{$custom}, 1, 'a custom participant normalises without a character');
	is($custom->[0]{'key'}, 'pen-jane-doe', 'keyed by its slugged name');
	is($custom->[0]{'character'}, '', 'with no cast character');
	is($custom->[0]{'vision'}, 1, 'and its See choice');
	my $s = subs::pen_room_schedule('@Jane Doe hello', $custom, {});
	is($s->{'targets'}[0]{'key'}, 'pen-jane-doe', 'and is addressed by its full name');

	is(subs::pen_room_schedule_minutes({ pen_schedule => 1440 }), 1440, 'a daily schedule reads back');
	is(subs::pen_room_schedule_minutes({ pen_schedule => 999 }), 0, 'an off-list schedule is never');
	is(subs::pen_room_schedule_minutes({}), 0, 'and no schedule is never');

	my $parts = subs::pen_room_participants($room);
	is(subs::pen_room_chair_key({ pen_chair => 'alien' }, $parts), 'alien', 'an explicit chair wins');
	is(subs::pen_room_chair_key({}, $parts), 'president', 'Mr. President chairs by default when in the room');
	is(subs::pen_room_chair_key({}, [ $parts->[0] ]), '', 'and nobody chairs a room he is not in');
}

# ---------------------------------------------------------------- a mainstay's cross-room memory
{
	local $subs::log = bless {}, 'TestLog';
	local *subs::suds_grabber = sub { return 'test-suds' };
	local *subs::rightNow = sub { return $CLOCK };
	local *subs::setting_grabber = sub {
		my ($h) = @_;
		return $SETTINGS{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') };
	};
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$SETTINGS{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') } = $h->{'value'};
		return { app => $h->{'app'}, setting => $h->{'setting'}, value => $h->{'value'} };
	};
	local *subs::note_encrypter = sub { return defined $_[1] ? 'SEALED:' . $_[1] : undef };
	local *subs::note_decrypter = sub {
		my $c = $_[1];
		return '' unless defined $c && length $c;
		$c =~ s/^SEALED://;
		return $c;
	};
	%SETTINGS = ();
	ok(subs::pen_char_memory_note('froggoli', 'The rota', 'The rota stands.'), 'a turn is noted for the character');
	my $block = subs::pen_char_memory_block('froggoli');
	like($block, qr/\[The rota\] The rota stands\./, 'and read back with its topic');
	for my $i (2 .. 25) {
		subs::pen_char_memory_note('froggoli', 'Turns', "turn number $i happened");
	}
	$block = subs::pen_char_memory_block('froggoli');
	like($block, qr/turn number 25 happened/, 'the newest turns are remembered');
	unlike($block, qr/turn number 1 /, 'the oldest fall out of the bounded note');
	is(subs::pen_char_memory_block('alien'), '', 'a character who never spoke remembers nothing');
	%SETTINGS = ();
	is(subs::pen_char_memory_block('froggoli'), '', 'sealed notes are per character store, cleared with it');
}

# ---------------------------------------------------------------- vision: See gets the pictures
{
	my $set_alien_vision = sub {
		my ($v) = @_;
		my $data = decode_json($MAIL_SETTINGS{'chatbot_conversations'});
		$data->{'room-a'}{'participants'}[2]{'vision'} = $v;
		$MAIL_SETTINGS{'chatbot_conversations'} = encode_json($data);
	};
	seed_rows('room-a', [
		fake_row('u0', 'Make a pond', '', 1),
		fake_row('f0', '<img src="/images/generated/pond.png" alt="a frog by a pond" class="chat-generated-img"/><br>', 'froggoli', 2, encode_json([ { name => 'pond.png', src => '/images/generated/pond.png' } ])),
		fake_row('u1', 'Alien, look at that pond', '', 3),
	]);
	$set_alien_vision->(1);
	$REPLY = 'Wet.';
	my (undef, undef, $messages, $model) = call_pen('room-a', 'Alien, look at that pond', speaker_key => 'alien', buffered => 1, media_budget => 2);
	is($model, 'vision-model', 'a Seeing speaker with no own model follows the visual assistant');
	is_deeply($messages->[-1]{'images'}, ['/images/generated/pond.png'], 'and is sent the picture itself');

	$set_alien_vision->(0);
	$REPLY = 'Hop.';
	my (undef, undef, $m2, $model2) = call_pen('room-a', 'Alien, look at that pond', speaker_key => 'froggoli', buffered => 1, media_budget => 2);
	is($model2, 'room-model', 'a speaker who cannot see keeps the room model');
	ok(!exists $m2->[-1]{'images'}, 'and gets no image, only the placeholder words');
}

# ---------------------------------------------------------------- room memory beyond the window
{
	my @rows = (
		fake_row('old-u', 'What did I say about the trip?', '', 1),
		fake_row('old-f', 'You said the lake.', 'froggoli', 2),
		fake_row('old-p', 'And the boat.', 'president', 3),
	);
	my $seq = 4;
	for my $i (1 .. 12) {
		push @rows, fake_row("fill-u$i", "weather filler number $i", '', $seq++);
		push @rows, fake_row("fill-p$i", "Froggoli filler answer $i.", 'froggoli', $seq++);
	}
	push @rows, fake_row('now-u', 'What did I say about the trip?', '', $seq++);
	seed_rows('room-a', \@rows);
	$REPLY = 'The lake and the boat.';
	my (undef, undef, $messages) = call_pen('room-a', 'What did I say about the trip?', speaker_key => 'alien', buffered => 1, media_budget => 2);
	my $system = $messages->[0]{'content'};
	like($system, qr/RECALLED/, 'a recall question reaches past the recent window');
	like($system, qr/You said the lake\./, 'with the first speaker\'s line');
	like($system, qr/And the boat\./, 'and the second speaker\'s line accumulated into the one answer');
}

# ---------------------------------------------------------------- pen_room_run: a chaired second round
{
	package FakeCtrl;
	sub render_to_string { return 'ENV'; }
	package main;

	my @insert_people;
	my @run_replies = ('Froggoli opens.', 'President rules.', 'Alien observes.', 'Alien again.', 'Froggoli follows.', 'President ends the round.');
	my @chair_replies = ('Good debate. Invite: @Alien');
	my @director_replies = ();
	my @director_prompts = ();
	# A test can raise or lower the room's cap after a reply, to prove the
	# runner re-reads it rather than trusting the value it started with.
	my $live_cap_after = 0;
	my $live_cap_to = 0;
	my $live_media_to;
	my $live_flow_to;
	my $live_replies = 0;
	seed_rows('room-a', [
		{ uuid => 'u0', body => 'Discuss the rota', person => '', manager_file => 'jane',
		  timestamp => $CLOCK, _seq => 1, contact => 'pen', conversation_uuid => 'room-a', status => 'sent' },
	]);
	%SETTINGS = ();

	local $subs::log = bless {}, 'TestLog';
	local *subs::settings_grabber = sub { return { %MAIL_SETTINGS } };
	local *subs::setting_grabber = sub {
		my ($h) = @_;
		return $SETTINGS{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') };
	};
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$SETTINGS{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') } = $h->{'value'};
		return { app => $h->{'app'}, setting => $h->{'setting'}, value => $h->{'value'} };
	};
	local *subs::database_grabber = sub { return () };
	local *subs::suds_grabber = sub { return 'test-suds' };
	local *subs::rightNow = sub { return $CLOCK };
	local *subs::pen_room_visible = sub { return 1 };
	local *subs::unix_socket_sender = sub { return 1 };
	local *subs::random_string_creator = sub { return 'run' . ($CLOCK++) . $_[0] };
	local *subs::manager_file_maker = sub { return $_[0] eq 'pen' ? 'pen-reply' : 'jane' };
	local *subs::html_text = sub { return defined $_[0] ? $_[0] : '' };
	local *subs::note_encrypter = sub { return defined $_[1] ? 'SEALED:' . $_[1] : undef };
	local *subs::note_decrypter = sub {
		my $c = $_[1];
		return '' unless defined $c && length $c;
		$c =~ s/^SEALED://;
		return $c;
	};
	local *subs::db_insert = sub {
		my ($table, $row) = @_;
		push @insert_people, $row->{'person'};
		$row->{'_seq'} = 1000 + scalar @insert_people;
		push @{ $MAILBOX{'room-a'} }, { %{$row} };
		return 1;
	};
	local *subs::db_update = sub {
		my ($table, $set, $where) = @_;
		foreach my $r (@{ $MAILBOX{'room-a'} || [] }) {
			next unless ($r->{'uuid'} || '') eq ($where->{'uuid'} || '');
			$r->{$_} = $set->{$_} for keys %{$set};
		}
		return 1;
	};
	local *subs::db_query = sub {
		my ($sql, @bind) = @_;
		return FakeRows->new([]) if $sql =~ /delete/i;
		if ($sql =~ /status = \?/) {
			my ($contact, $conv, $status, $since) = @bind;
			my @rows = grep {
				($_->{'contact'} // '') eq $contact && ($_->{'conversation_uuid'} // '') eq $conv
					&& ($_->{'status'} // '') eq $status && ($_[0] ? 1 : 1)
			} @{ $MAILBOX{$conv} || [] };
			@rows = grep { ($_->{'timestamp'} // 0) > $since && ($_->{'uuid'} || '') ne 'u0' } @rows;
			return FakeRows->new(\@rows);
		}
		my ($contact, $conv) = @bind;
		my @rows = grep {
			($_->{'contact'} // '') eq ($contact // '')
				&& ($_->{'conversation_uuid'} // '') eq ($conv // '')
		} @{ $MAILBOX{ $conv // '' } || [] };
		@rows = sort { ($b->{'_seq'} // 0) <=> ($a->{'_seq'} // 0) } @rows;
		my ($limit) = $sql =~ /limit\s+(\d+)/i;
		splice @rows, $limit if defined $limit && @rows > $limit;
		return FakeRows->new(\@rows);
	};
	local *subs::ai_role_thinking_effective = sub { return 0 };
	my $bump_live = sub {
		return unless $live_cap_after && $live_replies == $live_cap_after;
		my $convs = eval { decode_json($SETTINGS{"pen\x1fchatbot_conversations"} || '{}') } || {};
		if (ref $convs eq 'HASH' && ref $convs->{'room-a'} eq 'HASH') {
			$convs->{'room-a'}{'pen_free_turns'} = $live_cap_to if $live_cap_to;
			$convs->{'room-a'}{'pen_media_max'} = $live_media_to if defined $live_media_to;
			$convs->{'room-a'}{'pen_flow'} = $live_flow_to if defined $live_flow_to;
			$SETTINGS{"pen\x1fchatbot_conversations"} = encode_json($convs);
		}
	};
	local *subs::ai_chat_parts_with_fallback = sub {
		my ($model, $fallback, $messages, $thinking, $role, $wire_opts) = @_;
		my $system = $messages->[0]{'content'} || '';
		my $reply = ($system =~ /directing this room/)
			? (shift @director_replies)
			: (($system =~ /chairing this room/) ? (shift @chair_replies) : (shift @run_replies));
		push @director_prompts, $system if $system =~ /directing this room/;
		$live_replies++;
		$bump_live->();
		$wire_opts->{'on_delta'}->('text', $reply) if $wire_opts && $wire_opts->{'on_delta'};
		return ([], undef);
	};
	local *subs::generate_ai_media = sub { return (undef, undef) };
	local *Websocket::mail_send = sub { push @MAIL_SENT, { %{ $_[0] || {} } }; return 1 };
	local *Websocket::send = sub { return 1 };
	local *Websocket::console_command = sub { return 'console' };

	my $participants = subs::pen_room_participants($room);
	my $schedule = subs::pen_room_schedule('Discuss the rota', $participants, {});
	my $result = subs::pen_room_run({
		conversation_uuid => 'room-a',
		conversation => $room,
		participants => $participants,
		targets => $schedule->{'targets'},
		msg => 'Discuss the rota',
		msg_uuid => 'u0',
		start_stamp => 0,
		controller => bless({}, 'FakeCtrl'),
		me => 'jane',
		max_turns => 10,
		rounds => 2,
		chair_key => 'president',
		media_cap => 0,
	});
	is_deeply(\@insert_people, [qw(froggoli president alien president alien froggoli president)],
		'round one, the chair, then a second round rotating from the invitee');
	is($result->{'turns'}, 7, 'seven buffered turns in all, chair turns counted');
	is($result->{'media_used'}, 0, 'no media under a zero cap');
	is($SETTINGS{"pen\x1fpen_active_room-a"}, '', 'the running stamp clears at the end');
	ok(defined $SETTINGS{"pen\x1fpen_memory_room-a"}, 'and the round folds into the room memory');
	like(($SETTINGS{"pen\x1fpen_memory_room-a"} || ''), qr/Discuss the rota/, 'carrying the message that opened it (answers stay in the transcript recall reads)');

	# A free-run room keeps the chair in the loop past the room's own caps.
	my $free_run = sub {
		my (%o) = @_;
		my $parts = subs::pen_room_participants($o{'room'});
		my $sched = subs::pen_room_schedule('Keep talking', $parts, {});
		return subs::pen_room_run({
			conversation_uuid => 'room-a',
			conversation => $o{'room'},
			participants => $parts,
			targets => $sched->{'targets'},
			addressed => $sched->{'addressed'},
			msg => 'Keep talking',
			msg_uuid => $o{'msg_uuid'},
			start_stamp => $CLOCK,
			me => 'jane',
			max_turns => $o{'max_turns'} || 6,
			rounds => 1,
			chair_key => 'president',
			media_cap => 0,
		});
	};
	my $seed_kick = sub {
		my ($uuid) = @_;
		@insert_people = ();
		seed_rows('room-a', [
			{ uuid => $uuid, body => 'Keep talking', person => '', manager_file => 'jane',
			  timestamp => $CLOCK + 5_000, _seq => 2, contact => 'pen', conversation_uuid => 'room-a', status => 'sent' },
		]);
	};

	# The chair closes it, after the first rotation has already been exceeded.
	{
		my $free_room = { %$room, pen_free => 1 };
		$seed_kick->('u-free');
		@run_replies = ('Froggoli one.', 'President one.', 'Alien one.', 'Froggoli two.', 'President two.', 'Alien two.');
		@chair_replies = ('Keep going. Invite: @Froggoli', 'Close.');
		my $free = $free_run->(room => $free_room, msg_uuid => 'u-free');
		ok($free->{'free'}, 'the runner reads the room\'s free-run switch');
		is($free->{'reason'}, 'close', 'and keeps talking until the chair closes it');
		cmp_ok($free->{'turns'}, '>', 6, 'past the room\'s per-message speaker cap');
	}

	# A whole rotation of PASS is quiet: the topic has run out.
	{
		my $quiet_room = { %$room, pen_free => 1 };
		$seed_kick->('u-quiet');
		@run_replies = ('PASS', 'PASS', 'PASS');
		@chair_replies = ('Invite: @Froggoli');
		my $quiet = $free_run->(room => $quiet_room, msg_uuid => 'u-quiet');
		is($quiet->{'reason'}, 'quiet', 'a rotation of PASS ends the free run');
		is($quiet->{'turns'}, 0, 'and files no bubble for any of it');
	}

	# A closed, minimized or off-workspace Pen buys no next turn.
	{
		my $hidden_room = { %$room, pen_free => 1 };
		$seed_kick->('u-hidden');
		@run_replies = map { "Line $_." } 1 .. 10;
		@chair_replies = ('Invite: @Froggoli');
		$live_replies = 0; $live_cap_after = 0;
		local *subs::pen_room_visible = sub { return $live_replies ? 0 : 1 };
		my $hidden = $free_run->(room => $hidden_room, msg_uuid => 'u-hidden');
		is($hidden->{'turns'}, 1, 'a Pen window leaving the screen stops the run before a second turn');
		is($hidden->{'reason'}, 'hidden', 'and the round says why it stopped');
	}

	# The room's cap holds even when the chair never tires.
	{
		my $cap_room = { %$room, pen_free => 1 };
		$seed_kick->('u-cap');
		@run_replies = map { "Line $_." } 1 .. 40;
		@chair_replies = map { 'Invite: @Froggoli' } 1 .. 20;
		my $cap = $free_run->(room => $cap_room, msg_uuid => 'u-cap');
		is($cap->{'turns'}, 24, 'the default free-run cap is 24 model calls');
		is($cap->{'reason'}, 'cap', 'and says it hit the cap');
	}

	# A shorter cap is the room's own choice.
	{
		my $short_room = { %$room, pen_free => 1, pen_free_turns => 12 };
		$seed_kick->('u-short');
		@run_replies = map { "Line $_." } 1 .. 40;
		@chair_replies = map { 'Invite: @Froggoli' } 1 .. 20;
		my $short = $free_run->(room => $short_room, msg_uuid => 'u-short');
		is($short->{'turns'}, 12, 'the room\'s Free run cap bounds the run');
		is($short->{'reason'}, 'cap', 'and still reports the cap');
	}

	# Raising the cap while the room runs extends it on the next turn.
	{
		my $live_room = { %$room, pen_free => 1, pen_free_turns => 6 };
		$seed_kick->('u-live-up');
		$SETTINGS{"pen\x1fchatbot_conversations"} = encode_json({ 'room-a' => $live_room });
		@run_replies = map { "Line $_." } 1 .. 12;
		@chair_replies = map { 'Invite: @Froggoli' } 1 .. 12;
		$live_replies = 0; $live_cap_after = 6; $live_cap_to = 12;
		my $up = $free_run->(room => $live_room, msg_uuid => 'u-live-up');
		is($up->{'turns'}, 12, 'raising the cap mid-run extends the run');
		is($up->{'reason'}, 'cap', 'and it ends at the new cap');
		$live_cap_after = 0;
	}

	# Lowering it below what has been spent stops the next turn.
	{
		my $live_room = { %$room, pen_free => 1, pen_free_turns => 12 };
		$seed_kick->('u-live-down');
		$SETTINGS{"pen\x1fchatbot_conversations"} = encode_json({ 'room-a' => $live_room });
		@run_replies = map { "Line $_." } 1 .. 20;
		@chair_replies = map { 'Invite: @Froggoli' } 1 .. 20;
		$live_replies = 0; $live_cap_after = 6; $live_cap_to = 6;
		my $down = $free_run->(room => $live_room, msg_uuid => 'u-live-down');
		is($down->{'turns'}, 6, 'lowering the cap mid-run shortens it');
		is($down->{'reason'}, 'cap', 'and it stops at the new cap');
		$live_cap_after = 0;
	}

	# The media cap comes from the same conversation and follows an edit too.
	{
		my $media_room = { %$room, pen_free => 1, pen_free_turns => 6, pen_media_max => 4 };
		$seed_kick->('u-media');
		$SETTINGS{"pen\x1fchatbot_conversations"} = encode_json({ 'room-a' => $media_room });
		@run_replies = ('One', 'Two', 'Three', 'Four', 'Five', 'Six');
		@chair_replies = ('Invite: @Froggoli');
		$live_replies = 0; $live_cap_after = 2; $live_cap_to = 6; $live_media_to = 0;
		my @media_budgets;
		local *subs::pen_message = sub {
			my ($turn) = @_;
			push @media_budgets, $turn->{'pen_media_budget'};
			$live_replies++;
			$bump_live->();
			return (($turn->{'pen_chair_turn'} ? 'Invite: @Froggoli' : 'Line'), undef);
		};
		my $media = $free_run->(room => $media_room, msg_uuid => 'u-media');
		is($media->{'turns'}, 6, 'the media room takes six turns');
		is($media_budgets[0], 4, 'the first turn sees the room media cap');
		is($media_budgets[2], 0, 'and a mid-run edit lowers the cap for later turns');
		$live_cap_after = 0; $live_media_to = undef;
	}

	# Fluid flow: the chair opens, then the invisible director picks one speaker at a time.
	{
		my $fluid_room = { %$room, pen_free => 1, pen_flow => 'fluid', pen_free_turns => 6 };
		$seed_kick->('u-fluid');
		$SETTINGS{"pen\x1fchatbot_conversations"} = encode_json({ 'room-a' => $fluid_room });
		@run_replies = ('Alien answers.', 'Froggoli follows.');
		@chair_replies = ('Welcome. Invite: @Alien');
		@director_replies = ('Invite: @Froggoli', 'Close.');
		my $fluid = $free_run->(room => $fluid_room, msg_uuid => 'u-fluid');
		is($fluid->{'turns'}, 3, 'fluid flow opens with the chair and shows two replies');
		is($fluid->{'reason'}, 'quiet', 'and the director closes the thread');
		is_deeply(\@insert_people, [qw(president alien president froggoli president)],
			'the chair opens, then the director speaks invisibly between the replies');
		@director_replies = ();
	}

	# Switching Flow during a run takes effect on the next speaker.
	{
		my $switch_room = { %$room, pen_free => 1, pen_flow => 'fluid', pen_free_turns => 4 };
		$seed_kick->('u-switch');
		$SETTINGS{"pen\x1fchatbot_conversations"} = encode_json({ 'room-a' => $switch_room });
		@run_replies = ('Alien answers.', 'Froggoli follows.', 'President follows.');
		@chair_replies = ('Welcome. Invite: @Alien');
		@director_replies = ();
		$live_replies = 0; $live_cap_after = 2; $live_cap_to = 4; $live_media_to = undef; $live_flow_to = 'round';
		my $switch = $free_run->(room => $switch_room, msg_uuid => 'u-switch', max_turns => 4);
		is($switch->{'turns'}, 4, 'the switched room shows the chair and three round lines');
		is_deeply([ @insert_people[0 .. 3] ], [qw(president alien froggoli president)],
			'after the switch the rotation follows the last speaker, not the director');
		$live_cap_after = 0; $live_flow_to = undef;
	}

	# Flow applies to a one-off room message (Free run off).
	{
		my $oneoff_room = { %$room, pen_flow => 'fluid' };
		$seed_kick->('u-oneoff');
		$SETTINGS{"pen\x1fchatbot_conversations"} = encode_json({ 'room-a' => $oneoff_room });
		@run_replies = ('Alien answers.', 'Froggoli follows.');
		@chair_replies = ('Welcome. Invite: @Alien');
		@director_replies = ('Invite: @Froggoli', 'Close.');
		$live_cap_after = 0; $live_flow_to = undef; $live_media_to = undef;
		my $one = $free_run->(room => $oneoff_room, msg_uuid => 'u-oneoff');
		is($insert_people[0], 'president', 'a one-off fluid message opens with the chair');
		is($one->{'turns'}, 3, 'and lets the room answer without free run');
	}

	# A character passes when the latest line is for someone else; the
	# director is told and skips it.
	{
		my $pass_room = { %$room, pen_free => 1, pen_flow => 'fluid', pen_free_turns => 6 };
		$seed_kick->('u-pass');
		$SETTINGS{"pen\x1fchatbot_conversations"} = encode_json({ 'room-a' => $pass_room });
		@run_replies = ('PASS', 'Froggoli answers.');
		@chair_replies = ('Welcome. Invite: @Alien');
		@director_replies = ('Invite: @Froggoli', 'Close.');
		@director_prompts = ();
		$live_cap_after = 0; $live_flow_to = undef; $live_media_to = undef;
		my $pass = $free_run->(room => $pass_room, msg_uuid => 'u-pass');
		is($pass->{'turns'}, 2, 'the passing character adds no bubble');
		like(($director_prompts[0] || ''), qr/passed on the latest line.*Alien/is, 'the director is told who passed');
	}
}

# ---------------------------------------------------------------- a visible Pen window is required
{
	my @WINDOWS;
	local *subs::machine_hostname = sub { return 'dev' };
	local *subs::rightNow = sub { return $CLOCK };
	local *subs::db_query = sub { return FakeRows->new(\@WINDOWS) };
	is(subs::pen_room_visible(), 0, 'no live tab means no visible Pen');
	@WINDOWS = ({ windows => encode_json({ 'pen||ws-main' => {
		type => 'window', app => 'pen', visible => 'yes', ws_visible => 'yes',
	} }) });
	is(subs::pen_room_visible(), 1, 'a shown Pen window on the active workspace counts');
	@WINDOWS = ({ windows => encode_json({ 'pen||ws-main' => {
		type => 'window', app => 'pen', visible => 'no', ws_visible => 'yes',
	} }) });
	is(subs::pen_room_visible(), 0, 'a minimized Pen does not');
	@WINDOWS = ({ windows => encode_json({ 'pen||ws-main' => {
		type => 'window', app => 'pen', visible => 'yes', ws_visible => 'no',
	} }) });
	is(subs::pen_room_visible(), 0, 'nor one parked on another workspace');
	@WINDOWS = ({ windows => encode_json({ 'mail||ws-main' => {
		type => 'window', app => 'mail', visible => 'yes', ws_visible => 'yes',
	} }) });
	is(subs::pen_room_visible(), 0, 'and another app is not Pen');
}

# ---------------------------------------------------------------- the tick queues the kick
{
	my @QUEUED;
	my $tick_convs = {
		'room-tick' => {
			uuid => 'room-tick', pen_schedule => 720,
			participants => [ { character => 'froggoli' } ],
		},
	};
	local *subs::pen_settings = sub { return { chatbot_conversations => encode_json($tick_convs) } };
	local *subs::setting_grabber = sub { return undef };
	local *subs::setting_setter = sub { return 1 };
	local *subs::rightNow = sub { return $CLOCK };
	local *subs::pen_room_visible = sub { return 1 };
	local *subs::subprocessor = sub {
		my ($code, $opts) = @_;
		push @QUEUED, $opts->{'name'};
		return 1;
	};
	local *subs::pen_room_kick = sub { die 'the kick must not block the shared slow loop' };
	my $kicked = subs::pen_room_tick();
	is($kicked, 1, 'a due scheduled room is handed off');
	is_deeply(\@QUEUED, ['Pen Room'], 'on its own subprocessor, off the shared slow loop');
}

# A due room waits while Pen is not on a screen, and keeps its cadence unspent.
{
	my @QUEUED;
	my $tick_convs = {
		'room-tick' => {
			uuid => 'room-tick', pen_schedule => 720,
			participants => [ { character => 'froggoli' } ],
		},
	};
	local *subs::pen_settings = sub { return { chatbot_conversations => encode_json($tick_convs) } };
	local *subs::setting_grabber = sub { return undef };
	local *subs::pen_setting_get = sub { return undef };
	local *subs::pen_setting_set = sub { die 'a hidden room must not stamp its last run' };
	local *subs::rightNow = sub { return $CLOCK };
	local *subs::pen_room_visible = sub { return 0 };
	local *subs::subprocessor = sub { push @QUEUED, 'queued'; return 1 };
	is(subs::pen_room_tick(), 0, 'a hidden Pen hands no scheduled room off');
	is_deeply(\@QUEUED, [], 'and does not queue a kick');
}

# ---------------------------------------------------------------- the wiring is present
{
	my $msg_tpl = read_file("$root/templates/mail/message.html.ep");
	like($msg_tpl, qr/face_html/, 'the pill renders the mini rig HTML from mail_sender_picture');
	unlike($msg_tpl, qr/include 'persona\/mini'/, 'with no nested include the bare-template renderers cannot parse');

	my $sections = read_file("$root/templates/pen/config.html.ep");
	like($sections, qr/pen_participant_model/, 'the sidebar offers each character its own model');
	like($sections, qr/participant_presets/, 'unticked rows render from their saved presets, so edits stick');
	like(read_file("$root/public/js/manager/pen.js"), qr/penRoomFieldSave\(uuid, ops, el\)/,
		'and a cast edit saves only its changed field, as an op');
	unlike(read_file("$root/public/js/manager/pen.js"), qr/setting: 'chatbot_conversations'/,
		'never the whole conversations snapshot from this window');
	like($sections, qr/\$media_listed \|\| grep/, 'unticking every media kind renders none ticked, not all');
	like($sections, qr/data-pen-custom-name/, 'and a custom row carries the name its ops are addressed by');
	my $mailbox_js = read_file("$root/public/js/mailbox.js");
	like(read_file("$root/public/js/manager/pen.js"), qr/function penRoomFieldSave\(uuid, ops, el, appSettings\)/,
		'room fields ride the same queued field saves');
	like(read_file("$root/public/js/manager/pen.js"), qr/pen_room_ops: plain/, 'and the queue sends them for pen_room_merge_ops');
	my $sent_pen = read_file("$root/lib/JawnOS/Domain/Sent.pm");
	like($sent_pen, qr/sub pen_room_merge_ops/, 'the Pen store merges ops in one place');
	like($sent_pen, qr/sub pen_room_roster_diff/, 'and can tell who joined or left by a merge');
	like($sent_pen, qr/sub pen_room_auto_name/, 'naming any conversation that has no name');
	like($sent_pen, qr/has joined the room/, 'filing the joined line in the thread');
	like($sent_pen, qr/has left the room/, 'and the left line');
	like($sent_pen, qr/pen_room_apply_ops\(\$conversations, \$uuid, \$batch->\{'ops'\}\)/,
		'through the field apply');
	like($sent_pen, qr/\.pen_room_lock/, 'and holds a per-machine lock across the read, merge and write');
	like($sent_pen, qr/flock\(\$lock, LOCK_EX\)/, 'so two windows cannot lose each other\'s field to a stale blob');
	like($sent_pen, qr/from pen_messages/, 'the thread, memory and stop check read Pen\'s own rows');
	like(read_file("$root/public/js/manager/windows.js"), qr/v\.setAttribute\('timestamp', response_timestamp\)/,
		'and a landed refresh advances its window stamp so a stale in-flight render cannot overwrite it');
	like(read_file("$root/public/js/manager/pen.js"), qr/pen_custom_on'\)\.prop\('checked', true\)/,
		'a named custom row ticks itself in');
	like($sections, qr/pen_cast_table/, 'the roster is an even-spaced table');
	unlike($sections, qr/if \(\$editing\)/, 'the panel editor has no per-conversation gate: it draws the selected room only');
	like($sections, qr/class="pen_room_controls"/, 'and draws its room editor');
	my $pgroups_at = index($sections, 'my (%pgroups');
	ok($pgroups_at >= 0 && index($sections, 'foreach my $uuid') < 0,
		'and the model catalogue is grouped once, not once per conversation');
	like($sections, qr/pen_cast_all_media/, 'with header select-alls per media column');
	like($sections, qr/pen_cast_model_all/, 'and a room-model picker applied to every character');
	like($sections, qr/pen_cast_model_all jawnos_model_select/, 'which is a model picker from the shared catalogue');
	my $list_tpl = read_file("$root/templates/pen/sections.html.ep");
	like($list_tpl, qr/pen_conv_stop/, 'a running room row carries a Stop');
	like($list_tpl, qr/pen_conv_edit/, 'and a pencil beside the trash opens the editor');
	like($list_tpl, qr/pen_setting_get\('pen_active_/, 'the row running state reads the Pen store');
	like($sections, qr/class="pen_model_catalogue"/, 'one hidden catalogue feeds the room editor pickers');
	like($sections, qr/data-model-catalogue="pen"/, 'and each model select names it instead of carrying the list');
	like(read_file("$root/public/js/manager/model_picker.js"), qr/jawnosModelSelectSet/,
		'the picker can set a catalogue select value the savers read');
	like(read_file("$root/public/js/manager/pen.js"), qr/jawnosModelSelectSet/,
		'and the room-model select-all sets it on every row');
	like($sections, qr/pen_cast_all_in/, 'and an everyone-in toggle');
	like($sections, qr/pen_custom_row/, 'plus custom participant rows');
	like($sections, qr/pen_rounds/, 'rounds and chair controls');
	like($sections, qr/pen_schedule/, 'and the autonomous schedule');
	like($sections, qr/setting="pen_free"/, 'and the free-run switch');
	like($sections, qr/setting="pen_free_turns"/, 'with the free-run cap beside it');
	like($sections, qr/setting="pen_flow"/, 'and the flow control');
	like($sections, qr/<label><%= &subs::ui\('Flow'\)/, 'which is visible with free run off');
	like($sections, qr/pen_room_flow/, 'which defaults to fluid');
	like($sections, qr/128/, 'offering the 128-turn cap');
	like($sections, qr/3, 6, 12, 24, 48, 96, 128/, 'and the 3/6/128 caps');
	like($sections, qr/pen_free_row/, 'which hides while free run is off');
	like($sections, qr/pen_media_max/, 'and the room media cap');
	my $shell = read_file("$root/templates/pen/sidebar.html.ep");
	like($shell, qr/data-pen-sidebar="1"/, 'the window carries a shell for the room editor');
	like($shell, qr/pen_roster_data/, 'with the roster the @ autocomplete reads before the Menu opens');
	like($shell, qr/pen_active_data/, 'and the active stamps the spinner reads');
	like($shell, qr/pen_setting_get\('pen_active_/, 'which come from the Pen store');
	like($shell, qr/pen_free_data/, 'and the free-run rooms the Stop timer reads');
	unlike($shell, qr/pen_cast_table|pen_model_catalogue/, 'without building the editor or its catalogue');

	my $pen_js = read_file("$root/public/js/manager/pen.js");
	like($pen_js, qr/penMentionShow/, 'the composer autocompletes @mentions');
	like($pen_js, qr/penRoomIsFree/, 'a free-run room keeps its Stop timer alive for the round');
	like($pen_js, qr/setting === 'pen_free'/, 'and an edit updates the free-run map at once');
	like($pen_js, qr/pen_free_row/, 'and shows or hides the cap with the switch');
	like($pen_js, qr/penRoomIdle/, 'and clears it when the runner says the round is over');
	like($pen_js, qr/penRoomStop/, 'one Stop helper serves the composer, bar and list');
	like($pen_js, qr/penScrollBottom/, 'the thread follows the foot as messages arrive');
	like($pen_js, qr/pen_conv_edit/, 'and the list pencil opens the editor');
	like(read_file("$root/public/js/mailbox.js"), qr/data\.type == 'pen_room_idle'/, 'the idle frame reaches the Pen window');
	like($pen_js, qr/penSidebarLoad/, 'the Menu fetches the room editor body');
	like($pen_js, qr{/manager/pen/sidebar}, 'from its own route');
	like($pen_js, qr/penOpsNeedBar/, 'a visible field asks for an in-place bar update');
	like($pen_js, qr/penRoomBarRefresh/, 'which rebuilds the bar and the @ roster from the sidebar');
	like($pen_js, qr/penFieldPost/, 'posting the rest through the save-only route');
	like($pen_js, qr{/manager/pen/field}, 'so a model or note does not redraw the window');
	like($pen_js, qr/function penConversationSelect/, 'and a conversation select swaps the thread in place');
	like($pen_js, qr/function penConversationDelete/, 'a delete picks the next before it swaps');
	like($pen_js, qr/penThreadReload/, 'the thread is re-read without a window render');
	unlike($pen_js, qr/penOpsNeedRefresh/, 'so no sidebar save takes a full render');

	my $ws = read_file("$root/lib/JawnOS/Controller/mail_ws.pm");
	like($ws, qr/pen_room_schedule/, 'the websocket path schedules the round');
	like($ws, qr/pen_room_run/, 'and hands the round to the shared runner');
	like($ws, qr/from pen_messages/, 'and catches a Pen window up from its own table');
	my $sent_src = read_file("$root/lib/JawnOS/Domain/Sent.pm");
	like($sent_src, qr/pen_stop_/, 'the runner reads the Stop stamp between speakers');
	like($sent_src, qr/pen_active_/, 'stamping the conversation while a round runs');
	like($sent_src, qr/\$conv->\{'pen_free'\}/, 'and reads the room\'s free-run switch');
	like($sent_src, qr/\{'pen_free_turns'\}/, 'and its cap');
	like($sent_src, qr/sub pen_room_free_turns/, 'through one cap helper');
	like($sent_src, qr/sub pen_room_media_cap/, 'with a media cap helper');
	like($sent_src, qr/sub pen_room_live_caps/, 'and one live per-conversation caps read');
	like($sent_src, qr/pen_setting_get\('chatbot_conversations'\)/, 'which the run re-reads live');
	like($sent_src, qr/PEN_FREE_TURN_CHOICES/, 'under the room\'s free-run cap');
	like($sent_src, qr/pen_director_turn/, 'the chair can direct the next speaker');
	like($sent_src, qr/directing this room/, 'with a director instruction');
	like($sent_src, qr/The room is a conversation, not a queue/, 'the room prompt asks for a conversation');
	like($sent_src, qr/another speaker has already made your point/, 'and lets a character pass when covered');
	like($sent_src, qr/These participants passed/, 'the director is told who passed');
	like($sent_src, qr/pen_room_idle/, 'and tells the window when the round is over');

	my $stop_ctl = read_file("$root/lib/JawnOS/Controller/manager_pen.pm");
	like($stop_ctl, qr{sub action_33107}, 'the Stop action exists');
	my $routes = read_file("$root/lib/JawnOS/Routes/manager_pen.pm");
	like($routes, qr{33107,\s*'post',\s*'/manager/pen/stop'}, 'and its route is registered');
	like($routes, qr{33101,\s*'get',\s*'/manager/pen/sidebar'}, 'the conversation list body has its own route');
	like($routes, qr{33108,\s*'get',\s*'/manager/pen/config'}, 'and the configuration panel body has its own route');
	like($routes, qr{33103,\s*'post',\s*'/manager/pen/field'}, 'and a sidebar-only field save route');
	like($routes, qr{33102,\s*'get',\s*'/manager/pen/thread'}, 'the thread has its own route');
	like($routes, qr{33104,\s*'post',\s*'/manager/pen/select'}, 'a conversation select has its own route');
	like($routes, qr{33105,\s*'post',\s*'/manager/pen/delete'}, 'and a conversation delete');
	like($stop_ctl, qr/sub action_33101/, 'the sidebar action exists');
	like($stop_ctl, qr/render_to_string\(\s*template => 'pen\/sections'/, 'and renders only the list partial');
	like($stop_ctl, qr/sub action_33103/, 'the field action exists');
	like($stop_ctl, qr/db_delete\('pen_messages'/, 'a delete removes the conversation from Pen\'s own table');
	like($sent_pen, qr/sub pen_room_merge_ops/, 'Pen stores its own conversation, not the mailbox blob');
	like(read_file("$root/lib/JawnOS/Manager/Part39.pm"), qr/sub pen_sidebar_models/, 'and gathers the catalogue for the sidebar, not the window');

	my $pen_tpl = read_file("$root/templates/apps/pen.html.ep");
	like($pen_tpl, qr/penRoomInitialise/, 'a fresh Pen window picks up running state');
	like($pen_tpl, qr/id="pen_room_stop"/, 'the room bar carries Stop beside Edit');
	like($pen_tpl, qr/id="pen_room_flow"/, 'and the Flow toggle');
	unlike($pen_tpl, qr/id="pen_room_flow"[^>]*pen_is_free/, 'not gated on free run');
	like($pen_js, qr/#pen_room_flow/, 'pen.js toggles the flow');
	like($pen_js, qr/field === 'pen_flow'/, 'and refreshes the bar after the save');
	like($pen_tpl, qr/pen_setting_get\('pen_active_/, 'and reads the room running state from the Pen store');
	unlike($pen_tpl, qr/font-size:20px/, 'no Pen label strip sits above the conversation (the window frame carries the title)');
	like($pen_tpl, qr/\.wind\[app="pen"\] #pen_top_row #mail_hamburger \{ position:static/, 'the hamburger sits in the top row with the room bar');
	like($pen_tpl, qr/id="pen_top_row"/, 'which wraps the hamburger and the bar together');
	like($pen_tpl, qr/\.wind\[app="pen"\] #mail \{ position:relative; height:100%/, 'the Pen mail fills the window contents');
	like($pen_tpl, qr/\.wind\[app="pen"\] #conversation \{[^}]*height:auto !important[^}]*min-height:0/, 'and the conversation shares the window height rather than the partials 89 percent');
	like($pen_tpl, qr/\.wind\[app="pen"\] #conversation \{[^}]*width:100% !important[^}]*border-radius:20px !important/, 'and wears the conversation-list container');
	like($pen_tpl, qr/\.wind\[app="pen"\] #conversation #mailbox \{[^}]*border:0 !important/, 'without a second border inside');
	like($pen_tpl, qr/\.wind\[app="pen"\] #mail_sidebar \{[^}]*height:auto !important[^}]*min-height:0/, 'and the sidebar shares the window height, scrolling inside it');
	unlike($pen_tpl, qr/background-color:pink/, 'and the Pen shell follows the theme, not pink');
	like($pen_tpl, qr/var\(--window/, 'on the theme\'s window colour');

	my $mailbox_tpl = read_file("$root/templates/mail/mailbox.html.ep");
	unlike($mailbox_tpl, qr/background-color:pink/, 'the Mailbox shell the Pen section shares is themed too');

	my $cast_css = read_file("$root/public/css/chat.css");
	like($cast_css, qr/pen_cast_table/, 'the cast table is styled even-spaced');
	like($cast_css, qr/--chat-bubble-me|var\(--accent/, 'and pills follow theme tokens');

	my $jobs = read_file("$root/perl/jobs.pl");
	like($jobs, qr/pen_room_tick/, 'scheduled rooms ride the jobs tick');

	my $composer = read_file("$root/templates/mail/conversation.html.ep");
	like($composer, qr/pen_stop_button/, 'the composer carries the Stop button');

	my $schema = read_file("$root/database/schema.sql");
	like($schema, qr/CREATE TABLE "pen_messages"/, 'Pen has its own message table');
	my $bootstrap = read_file("$root/lib/JawnOS/Manager/Part30.pm");
	like($bootstrap, qr/create table if not exists pen_messages/, 'an existing house gains it on the next start');
	like($bootstrap, qr/insert or ignore into pen_messages/, 'and the old mailbox rows move over once');
	my $help = read_file("$root/perl/help/topics_apps.pl");
	like($help, qr/\@all/, 'the Pen help topic teaches the room addressing');
}

done_testing();
