# tests-for: lib/JawnOS/Domain/TheJawn.pm lib/JawnOS/Domain/Sent.pm templates/pen/sections.html.ep
# covers:    Per-room Pen identity. The House persona carries an `anonymous`
#           relation (know the person only as You: no name, contact details or
#           private records asked for, guessed or used) and a `pen` surface
#           register. A Pen room's cast is anonymous unless the conversation
#           opts in to `principal`: the relation and the roster line both follow
#           the room's `pen_identity`, the sidebar control saves that field, and
#           the field op whitelist accepts it.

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
	pen_message pen_room_participants pen_room_media_kinds pen_room_apply_ops
	pen_room_schedule_minutes pen_room_chair_key
	pen_char_memory_note pen_char_memory_block random_string_creator
	ai_generation_instruction ai_first_json_object ai_extract_generation_action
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
my $CAPTURED;
my $REPLY = 'Hello.';

my %MAIL_SETTINGS = (
	chatbot_conversation => 'room-anon',
	chatbot_model => 'house-model',
	chatbot_model_fallback => 'fallback-model',
	text_to_image_assistant => 'img-model',
	text_to_audio_assistant => 'audio-model',
	text_to_video_assistant => 'video-model',
	chatbot_conversations => encode_json({
		'room-anon' => {
			uuid => 'room-anon',
			chatbot_model => 'room-model',
			chatbot_topic => 'A quiet room',
			chatbot_system_message => 'Be kind.',
			pen_identity => 'anonymous',
			participants => [ { character => 'froggoli' } ],
		},
		'room-prin' => {
			uuid => 'room-prin',
			chatbot_model => 'room-model',
			chatbot_topic => 'A familiar room',
			chatbot_system_message => 'Be kind.',
			pen_identity => 'principal',
			participants => [ { character => 'froggoli' } ],
		},
	}),
);

sub fake_row {
	my ($uuid, $body, $person, $seq) = @_;
	return {
		uuid => $uuid, body => $body, person => $person,
		manager_file => (length($person // '') ? 'pen-reply' : 'jane'),
		timestamp => $CLOCK + ($seq * 1000), _seq => $seq,
		contact => 'pen', conversation_uuid => 'room-anon', status => 'public',
	};
}

sub call_pen {
	my ($conv, $msg, %opts) = @_;
	$CAPTURED = undef;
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
		if ($wire_opts && $wire_opts->{'on_delta'}) {
			$wire_opts->{'on_delta'}->('text', $REPLY);
			return ([], undef);
		}
		return ([ { type => 'text', text => $REPLY } ], undef);
	};
	local *subs::generate_ai_media = sub { return (undef, undef) };
	local *Websocket::mail_send = sub { return 1 };
	local *Websocket::send = sub { return 1 };
	local *Websocket::console_command = sub { return 'console' };

	my $conversations = decode_json($MAIL_SETTINGS{'chatbot_conversations'});
	my $participants = subs::pen_room_participants($conversations->{$conv});
	my $speaker = $opts{'speaker_key'}
		? (grep { ($_->{'key'} || '') eq $opts{'speaker_key'} } @{$participants})[0]
		: undef;

	subs::pen_message({
		msg => $msg,
		uuid => 'turn-uuid',
		msg_data => { uuid => 'turn-uuid' },
		conversation_uuid => $conv,
		type => 'chat',
		mail_contact => 'pen',
		pen_speaker => $speaker,
		pen_participants => $participants,
		pen_buffered => 1,
		pen_media_budget => 0,
	});
	return $CAPTURED;
}

# --------------------------------------------------------- the relation is valid
{
	is(subs::the_jawn_relation_for({ relation => 'anonymous' }), 'anonymous',
		'anonymous is a valid relation');
}

# --------------------------------------------------------- the anonymous block
{
	my $block = subs::the_jawn_block('pen', {
		relation => 'anonymous',
		persona => {
			name => 'X', self_description => '', temperament => '',
			axes => {}, examples => [], charter => [], agenda => [],
		},
	});
	like($block, qr/whose name and private details you do not know/,
		'the anonymous line says the person is unknown');
	unlike($block, qr/principal/, 'and never calls them the principal');
	like($block, qr/multi-speaker room/, 'the pen surface register rides along');
}

# --------------------------------------------------------- the field op lands
{
	my $convs = { 'room-x' => { chatbot_model => 'room-model', participants => [] } };
	subs::pen_room_apply_ops($convs, 'room-x', [
		{ scope => 'conversation', field => 'pen_identity', value => 'principal' },
	]);
	is($convs->{'room-x'}{'pen_identity'}, 'principal',
		'the conversation field op stores pen_identity');
}

# --------------------------------------------------------- the room turn prompt
{
	$MAILBOX{'room-anon'} = [ fake_row('u0', 'Hello there', '', 1) ];

	my $anon = call_pen('room-anon', 'Hello there', speaker_key => 'froggoli');
	my $anon_system = $anon->[0]{'content'};
	like($anon_system, qr/whose name and private details you do not know/,
		'an anonymous room carries the anonymous relation');
	like($anon_system, qr/you do not know their name or private details/,
		'and its roster line says the person is unknown');
	like($anon_system, qr/Do not ask for or infer their name, contact details, or private records\./,
		'and tells the cast not to ask or infer');
	unlike($anon_system, qr/your principal/, 'and never calls them the principal');

	$MAILBOX{'room-prin'} = [ fake_row('p0', 'Hello again', '', 1) ];
	my $prin = call_pen('room-prin', 'Hello again', speaker_key => 'froggoli');
	my $prin_system = $prin->[0]{'content'};
	like($prin_system, qr/principal/, 'a principal room names the principal');
	like($prin_system, qr/addressed as You\)/,
		'and keeps the familiar roster line');
	unlike($prin_system, qr/do not know their name/,
		'without the anonymous disclaimer');
}

# --------------------------------------------------------- the sidebar control
{
	my $src = read_file(root() . '/templates/pen/sections.html.ep');
	like($src, qr/setting="pen_identity"/, 'the room sidebar has a pen_identity control');
	like($src, qr/value="anonymous"/, 'with the anonymous option');
	like($src, qr/value="principal"/, 'and the principal option');
	like($src, qr/\$con->\{'pen_identity'\}/, 'reading the current room value');
	like($src, qr/setting="pen_owner"/, 'and a pen_owner control beside it');
	like($src, qr/'House owner'/, 'whose blank choice is the house owner');
	like($src, qr/pen_room_owner_choices/, 'filled from the principal people');
	like($src, qr/class="pen_owner_row"[^\n]*display:none/,
		'and hidden while the room is anonymous');
}

done_testing();
