# tests-for: lib/JawnOS/Domain/Sent.pm lib/JawnOS/Domain/People.pm lib/JawnOS/Domain/Crest.pm lib/JawnOS/Controller/mail_ws.pm templates/mail/pen_sections.html.ep templates/mail/message.html.ep public/js/manager/pen.js perl/help/topics_mail.pl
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
	pen_message pen_room_participants pen_room_schedule pen_room_media_kinds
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
	my ($uuid, $body, $person, $seq) = @_;
	return {
		uuid => $uuid, body => $body, person => $person,
		manager_file => (length($person // '') ? 'pen-reply' : 'jane'),
		timestamp => $CLOCK + ($seq * 1000), _seq => $seq,
		contact => 'pen', conversation_uuid => 'room-a', status => 'public',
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
	is_deeply(subs::pen_room_participants($conversations->{'room-a'}), $parts, 'normalising is repeatable');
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
	like($reply, qr/chat-generated-img/, 'the picture rides the same bubble');
	like($reply, qr/alt="a frog by a pond"/, 'carrying its prompt as alt for the next speaker');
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
	like($face->{'face_html'}, qr/mini-body-msg-123/, 'and builds the animated mini rig under a per-message id');
	like($face->{'face_html'}, qr/mini_lid/, 'with its blink lid');
	like($face->{'face_html'}, qr/M 100 54/, 'drawn from the character\'s own body path');

	my $phone_row = { contact => undef, person => undef, manager_file => 'someone-else', phone => '12345', sender_app => 'testing', status => 'inbox' };
	my $pic = subs::mail_sender_picture($phone_row, 'jane');
	is($pic->{'src'}, $PIC_SRC, 'a real person\'s pill resolves their crest photo');

	my $mine = { contact => 'pen', person => '', manager_file => 'jane', phone => undef, status => 'sent' };
	is_deeply(subs::mail_sender_picture($mine, 'jane'), {}, 'our own rows wear no sender picture');
}

# ---------------------------------------------------------------- the wiring is present
{
	my $msg_tpl = read_file("$root/templates/mail/message.html.ep");
	like($msg_tpl, qr/face_html/, 'the pill renders the mini rig HTML from mail_sender_picture');
	unlike($msg_tpl, qr/include 'persona\/mini'/, 'with no nested include the bare-template renderers cannot parse');

	my $sections = read_file("$root/templates/mail/pen_sections.html.ep");
	like($sections, qr/pen_participant_model/, 'the sidebar offers each character its own model');
	like($sections, qr/pen_media_max/, 'and the room media cap');
	like($sections, qr/pen_roster_data/, 'and feeds the @ autocomplete');

	my $pen_js = read_file("$root/public/js/manager/pen.js");
	like($pen_js, qr/penMentionShow/, 'the composer autocompletes @mentions');

	my $ws = read_file("$root/lib/JawnOS/Controller/mail_ws.pm");
	like($ws, qr/pen_room_schedule/, 'the websocket path schedules the round');
	like($ws, qr/pen_stop_/, 'and reads the Stop stamp between speakers');
	like($ws, qr/pen_active_/, 'stamping the conversation while a round runs');

	my $stop_ctl = read_file("$root/lib/JawnOS/Controller/manager_misc8.pm");
	like($stop_ctl, qr{sub action_27646}, 'the Stop action exists');
	my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc8.pm");
	like($routes, qr{/manager/pen/stop}, 'and its route is registered');

	my $pen_tpl = read_file("$root/templates/apps/pen.html.ep");
	like($pen_tpl, qr/penRoomInitialise/, 'a fresh Pen window picks up running state');

	my $composer = read_file("$root/templates/mail/conversation.html.ep");
	like($composer, qr/pen_stop_button/, 'the composer carries the Stop button');

	my $help = read_file("$root/perl/help/topics_mail.pl");
	like($help, qr/\@all/, 'the Pen help topic teaches the room addressing');
}

done_testing();
