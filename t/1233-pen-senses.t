# tests-for: lib/JawnOS/Domain/Sent.pm lib/JawnOS/Controller/mail_ws.pm templates/pen/config.html.ep templates/pen/sidebar.html.ep templates/apps/pen.html.ep public/js/manager/pen.js lib/JawnOS/Domain/Loader.pm
# covers:    Pen room senses. The three read-only senses (Coding agent, semantic
#           index, code index) are available when configured and on unless a
#           room lists otherwise in pen_senses; a leading @Name schedules one
#           (longest name/alias wins), @all and a plain message leave them out,
#           a cast reply can ask one with @Name, and an answer is posted as its
#           own mailbox row. The runner never writes: it posts the sense's text
#           and moves on.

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
	pen_message pen_room_senses pen_coding_threads pen_room_sense_answer pen_room_sense_mentions
	pen_room_schedule pen_room_run pen_room_participants pen_room_media_kinds pen_room_apply_ops
	random_string_creator rightNow manager_file_maker html_text
	db_query db_insert db_update database_grabber setting_grabber setting_setter suds_grabber
	ai_generation_instruction ai_extract_generation_action ai_first_json_object
	ai_role_thinking_effective ai_chat_parts_with_fallback unix_socket_sender
	note_encrypter note_decrypter memory_prompt_block memory_recall_query
);

package TestLog;
sub info { }
package FakeRows;
sub new { return bless { rows => $_[1] }, $_[0] }
sub hashes { return $_[0]->{'rows'} }
package main;

my $CAST = [
	{ key => 'froggoli', character => 'froggoli', name => 'Froggoli', media => [], vision => 0 },
	{ key => 'president', character => 'president', name => 'Mr. President', media => [], vision => 0 },
];
my $SENSES = [
	{ key => 'coding', name => 'Coding agent', aliases => [ 'Coding', 'Coder' ], available => 1, enabled => 1, why => '' },
	{ key => 'semantic', name => 'Semantic index', aliases => [ 'Semantic', 'Help index', 'Help' ], available => 1, enabled => 1, why => '' },
	{ key => 'code', name => 'Code index', aliases => [ 'Code', 'Source index', 'Source' ], available => 1, enabled => 1, why => '' },
];

# ---------------------------------------------------------------- availability / on by default
{
	my $avail = { coding => 1, semantic => 1, code => 0 };
	my $rows = subs::pen_room_senses({}, { available => $avail });
	my %by = map { $_->{'key'} => $_ } @$rows;
	ok($by{'coding'}{'available'} && $by{'coding'}{'enabled'}, 'coding is on when a model is set');
	ok($by{'semantic'}{'available'} && $by{'semantic'}{'enabled'}, 'semantic is on when the index is built');
	ok(!$by{'code'}{'available'} && $by{'code'}{'enabled'}, 'code is still part of the room when its index is off, so @Code can answer with the reason');
	like($by{'code'}{'why'}, qr/code index/, 'and says why');

	my $only = subs::pen_room_senses({ pen_senses => 'coding' }, { available => $avail });
	my %only = map { $_->{'key'} => $_ } @$only;
	ok($only{'coding'}{'enabled'}, 'an explicit pen_senses list keeps the named sense');
	ok(!$only{'semantic'}{'enabled'}, 'and turns the others off');
	ok($only{'semantic'}{'available'}, 'without pretending they are unavailable');

	my $none = subs::pen_room_senses({ pen_senses => '' }, { available => $avail });
	is(scalar(grep { $_->{'enabled'} } @$none), 0, 'an empty pen_senses list turns every sense off');
}

# ---------------------------------------------------------------- the source op
{
	my $convs = { 'room-x' => { chatbot_model => 'room-model', participants => [] } };
	subs::pen_room_apply_ops($convs, 'room-x', [
		{ scope => 'conversation', field => 'pen_coding_source', value => 'ide_agent_123' },
	]);
	is($convs->{'room-x'}{'pen_coding_source'}, 'ide_agent_123',
		'a coding thread source op lands');
}

# ---------------------------------------------------------------- the source list
{
	local *subs::db_query = sub {
		return FakeRows->new([
			{ setting => 'coding_model_ide_agent_2' },
			{ setting => 'coding_model_ide_agent_10' },
		]);
	};
	local *subs::agent_store_registry = sub {
		return [ { kind => 'coding', name => 'ide_agent_10', title => 'Newer thread' } ];
	};
	local *subs::coding_conversation_config = sub {
		return { model => '@Table/deepseek-v4.1-flash:cloud', thinking => 'on', thinking_level => 'high', host => 'dev' };
	};
	my $threads = subs::pen_coding_threads();
	is(scalar @{$threads}, 2, 'two IDE threads are listed');
	is($threads->[0]{'name'}, 'ide_agent_10', 'newest first');
	is($threads->[0]{'title'}, 'Newer thread', 'with the registry title');
	is($threads->[0]{'model'}, 'deepseek-v4.1-flash:cloud', 'and the short model');
	is($threads->[0]{'level'}, 'high', 'and the thinking level');
}

# ---------------------------------------------------------------- scheduling
{
	my $s = subs::pen_room_schedule('@Coding how does the seek control work?', $CAST, { senses => $SENSES });
	is(scalar @{ $s->{'targets'} }, 1, '@Coding schedules one sense');
	is($s->{'targets'}[0]{'sense'}, 'coding', 'as the coding sense');
	is($s->{'targets'}[0]{'sense_question'}, 'how does the seek control work?', 'with the question after the mention');

	$s = subs::pen_room_schedule('@Semantic music seek', $CAST, { senses => $SENSES });
	is($s->{'targets'}[0]{'sense'}, 'semantic', '@Semantic schedules the help index');

	$s = subs::pen_room_schedule('@Code where is the seek control', $CAST, { senses => $SENSES });
	is($s->{'targets'}[0]{'sense'}, 'code', '@Code schedules the source index');

	$s = subs::pen_room_schedule('@Coding agent where', $CAST, { senses => $SENSES });
	is($s->{'targets'}[0]{'sense'}, 'coding', 'the longer "Coding agent" name wins over Code');

	$s = subs::pen_room_schedule('@all, discuss', $CAST, { senses => $SENSES });
	is_deeply([ map { $_->{'key'} } @{ $s->{'targets'} } ], [qw(froggoli president)], '@all invites the cast only');

	$s = subs::pen_room_schedule('a plain message', $CAST, { senses => $SENSES });
	is_deeply([ map { $_->{'key'} } @{ $s->{'targets'} } ], [qw(froggoli president)], 'a plain message leaves the senses out');

	# An off or unavailable sense is not matched.
	my $off = [ { %{ $SENSES->[0] }, enabled => 0 } ];
	$s = subs::pen_room_schedule('@Coding how?', $CAST, { senses => $off });
	is_deeply([ map { $_->{'key'} } @{ $s->{'targets'} } ], [qw(froggoli president)], 'a disabled sense falls back to the room');

	# A sense named with @ mid-line is consulted too: with no leading
	# address it is the only target, after a leading cast address it rides
	# along, and a bare name without @ in the person's line is not a call.
	$s = subs::pen_room_schedule('You can ask @Coding agent what jawnos is', $CAST, { senses => $SENSES });
	is(scalar @{ $s->{'targets'} }, 1, 'a mid-line @sense is the only target');
	is($s->{'targets'}[0]{'sense'}, 'coding', 'as the coding sense');
	like($s->{'targets'}[0]{'sense_question'}, qr/what jawnos is/, 'with the question after the mention');

	$s = subs::pen_room_schedule('@Froggoli ask @Coding agent what is this?', $CAST, { senses => $SENSES });
	is_deeply([ map { $_->{'key'} } @{ $s->{'targets'} } ], [qw(froggoli coding)], 'after a leading cast address the sense rides along');

	$s = subs::pen_room_schedule('the coding agent is great', $CAST, { senses => $SENSES });
	is_deeply([ map { $_->{'key'} } @{ $s->{'targets'} } ], [qw(froggoli president)], 'a bare name in the person\'s line does not schedule a sense');
}

# ---------------------------------------------------------------- a reply asks a sense
{
	my $ask = subs::pen_room_sense_mentions('I wonder. @Coding how does the seek control work?', $SENSES);
	ok($ask, 'a cast reply naming a sense is found');
	is($ask->{'key'}, 'coding', 'as the coding sense');
	like($ask->{'question'}, qr/^how does the seek control work\?/, 'carrying the question after the mention');

	$ask = subs::pen_room_sense_mentions('Ask @Semantic about the rota.', $SENSES);
	is($ask->{'key'}, 'semantic', 'the semantic sense too');
	like($ask->{'question'}, qr/^about the rota\./, 'with its question');

	is(subs::pen_room_sense_mentions('nothing to ask here', $SENSES), undef, 'no mention gives no sense');

	# Cast speakers address a sense by its bare name with a question, as
	# they actually write; that consults it. The same name in an attendee
	# list with no question, or mid-sentence, is only talk.
	$ask = subs::pen_room_sense_mentions('Coding agent -- what is jawnos, and who is it for?', $SENSES);
	ok($ask, 'a bare sense address with a question is found');
	is($ask->{'key'}, 'coding', 'as the coding sense');
	like($ask->{'question'}, qr/what is jawnos/, 'carrying the question after the name');

	$ask = subs::pen_room_sense_mentions("Short answer.\n\nFroggoli, Coding agent -- what is this?", $SENSES);
	is($ask->{'key'}, 'coding', 'and in an addressed list');

	is(subs::pen_room_sense_mentions('Coding agent, Semantic index -- bring one bit that annoys you.', $SENSES), undef,
		'an attendee list with no question is not a consult');
	is(subs::pen_room_sense_mentions('I like the coding agent -- it reads the whole repo.', $SENSES), undef,
		'a name mid-sentence is not an address');
}

# ---------------------------------------------------------------- the answers
{
	# The answer helpers are read-only; give the availability probes a pass so
	# the test exercises the formatting, not this machine's configuration.
	local *subs::setting_grabber = sub { return 'coding-model' };
	local *subs::semantic_index_path = sub { return __FILE__ };
	local *subs::code_index_enabled = sub { return 1 };
	local *subs::code_index_path = sub { return __FILE__ };
	local *subs::coding_consult = sub { return { ok => 1, text => 'the seek control is in Music' } };
	# The senses read through the retrieval seam (job 00000889): stub the
	# retrieve wrappers, not the raw index queries.
	local *subs::semantic_index_retrieve = sub {
		return { ok => 1, pointers => [ { title => 'Music', app => 'music', kind => 'topic', score => 0.9 } ] };
	};
	local *subs::code_index_retrieve = sub {
		return { ok => 1, pointers => [ { path => 'lib/X.pm', start => 1, end => 9, kind => 'sub', name => 'foo', score => 0.8 } ] };
	};

	my $r = subs::pen_room_sense_answer('coding', 'how does seek work?');
	like($r->{'text'}, qr/the seek control is in Music/, 'the coding sense returns the Coding agent answer');

	$r = subs::pen_room_sense_answer('semantic', 'music seek');
	like($r->{'text'}, qr/Music/, 'the semantic sense names the topic');
	like($r->{'text'}, qr/music/, 'and its app');

	$r = subs::pen_room_sense_answer('code', 'where is seek');
	like($r->{'text'}, qr/lib\/X\.pm:1-9/, 'the code sense returns path:start-end');

	$r = subs::pen_room_sense_answer('coding', '   ');
	ok(!$r->{'ok'}, 'an empty question is not a sense turn');
}

# ---------------------------------------------------------------- the runner posts the sense row
{
	my @inserted;
	my %settings;
	my $clock = 1_800_000_100_000;

	local $subs::log = bless {}, 'TestLog';
	local *subs::setting_grabber = sub {
		my ($h) = @_;
		return $settings{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') };
	};
	local *subs::setting_setter = sub {
		my ($h) = @_;
		$settings{ ($h->{'app'} // '') . "\x1f" . ($h->{'setting'} // '') } = $h->{'value'};
		return { app => $h->{'app'}, setting => $h->{'setting'}, value => $h->{'value'} };
	};
	local *subs::rightNow = sub { return $clock };
	local *subs::pen_room_visible = sub { return 1 };
	local *subs::random_string_creator = sub { return 'id' . ($clock++) . $_[0] };
	local *subs::manager_file_maker = sub { return $_[0] eq 'pen' ? 'pen-reply' : 'jane' };
	local *subs::html_text = sub { return defined $_[0] ? $_[0] : '' };
	local *subs::suds_grabber = sub { return undef };
	local *subs::db_query = sub { return FakeRows->new([]) };
	local *subs::db_insert = sub {
		my ($table, $row) = @_;
		push @inserted, { %{$row} };
		return 1;
	};
	local *subs::db_update = sub { return 1 };
	local *subs::pen_room_sense_answer = sub {
		my ($sense, $question) = @_;
		return { ok => 1, text => $sense . ' answered: ' . $question };
	};
	local *Websocket::mail_send = sub { return 1 };
	local *Websocket::send = sub { return 1 };
	local *Websocket::console_command = sub { return 'console' };

	my $result = subs::pen_room_run({
		conversation_uuid => 'room-sense',
		conversation => { chatbot_topic => 'The rota' },
		participants => $CAST,
		senses => $SENSES,
		targets => [ {
			key => 'coding', name => 'Coding agent', sense => 'coding',
			sense_question => 'how does the rota work?',
			available => 1,
			character => '', model => '', system_message => '', media => [], vision => 0,
		} ],
		msg => '@Coding how does the rota work?',
		msg_uuid => 'u0',
		start_stamp => 0,
		max_turns => 1,
	});
	is($result->{'turns'}, 1, 'the sense turn counts');
	is(scalar @inserted, 1, 'one mailbox row is posted');
	is($inserted[0]{'person'}, 'coding', 'from the coding sense');
	is($inserted[0]{'subject'}, 'Coding agent', 'wearing its name');
	like($inserted[0]{'body'}, qr/coding answered: how does the rota work\?/, 'with its answer as the body');
	is($settings{"pen\x1fpen_active_room-sense"}, '', 'the running stamp clears');

	# An unavailable sense still answers: with its reason, not the cast.
	@inserted = ();
	my $un = subs::pen_room_run({
		conversation_uuid => 'room-un',
		conversation => { chatbot_topic => 'The rota' },
		participants => $CAST,
		senses => [ { key => 'coding', name => 'Coding agent', available => 0, enabled => 1, why => 'no Coding model is set' } ],
		targets => [ {
			key => 'coding', name => 'Coding agent', sense => 'coding',
			sense_question => 'how?', available => 0, why => 'no Coding model is set',
			character => '', model => '', system_message => '', media => [], vision => 0,
		} ],
		msg => '@Coding how?',
		msg_uuid => 'u1',
		start_stamp => 0,
		max_turns => 1,
	});
	is($un->{'turns'}, 1, 'an unavailable sense still takes its turn');
	like($inserted[0]{'body'}, qr/Coding agent is unavailable: no Coding model is set/,
		'and answers with the reason');
}

# ---------------------------------------------------------------- automatic consult
{
	my $conversation = {
		uuid => 'room-auto',
		chatbot_topic => 'The rota',
		pen_consult => 1,
		participants => [ { character => 'froggoli' } ],
	};
	my $blob = encode_json({ 'room-auto' => $conversation });
	my $captured;
	my @replies = (
		'{"action":"coding","question":"where is the seek control?"}',
		'The seek control is in Music.',
	);
	local $subs::log = bless {}, 'TestLog';
	local *subs::settings_grabber = sub {
		return {
			chatbot_conversations => $blob,
			chatbot_model => 'room-model',
			chatbot_model_fallback => 'fallback-model',
			text_to_image_assistant => 'img',
			text_to_audio_assistant => 'audio',
			text_to_video_assistant => 'video',
		};
	};
	local *subs::setting_grabber = sub { return undef };
	local *subs::setting_setter = sub { return 1 };
	local *subs::database_grabber = sub { return () };
	local *subs::suds_grabber = sub { return undef };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::unix_socket_sender = sub { return 1 };
	local *subs::manager_file_maker = sub { return $_[0] eq 'pen' ? 'pen-reply' : 'jane' };
	local *subs::html_text = sub { return defined $_[0] ? $_[0] : '' };
	local *subs::note_encrypter = sub { return defined $_[1] ? 'SEALED:' . $_[1] : undef };
	local *subs::note_decrypter = sub { my $c = $_[1]; return '' unless defined $c; $c =~ s/^SEALED://; return $c; };
	local *subs::db_query = sub { return FakeRows->new([]) };
	local *subs::ai_role_thinking_effective = sub { return 0 };
	local *subs::ai_chat_parts_with_fallback = sub {
		my ($model, $fallback, $messages, $thinking, $role, $wire) = @_;
		$captured = $messages;
		my $reply = shift @replies;
		$wire->{'on_delta'}->('text', $reply) if $wire && $wire->{'on_delta'};
		return ([], undef);
	};
	local *subs::generate_ai_media = sub { return (undef, undef) };
	local *subs::pen_room_senses = sub { return $SENSES };
	local *subs::pen_room_sense_answer = sub {
		my ($sense, $question) = @_;
		return { ok => 1, text => 'seek is in Music (' . $question . ')' };
	};
	local *Websocket::mail_send = sub { return 1 };
	local *Websocket::send = sub { return 1 };
	local *Websocket::console_command = sub { return 'console' };

	my $participants = subs::pen_room_participants($conversation);
	my ($reply) = subs::pen_message({
		msg => 'Where is the seek control?',
		uuid => 'turn-auto',
		msg_data => { uuid => 'turn-auto' },
		conversation_uuid => 'room-auto',
		type => 'chat',
		mail_contact => 'pen',
		pen_speaker => $participants->[0],
		pen_participants => $participants,
		pen_buffered => 1,
		pen_media_budget => 0,
	});
	is($reply, 'The seek control is in Music.', 'the consult loop returns the final answer, not the JSON');
	my $joined = join "\n", map { $_->{'content'} } @{ $captured || [] };
	like($joined, qr/READ-ONLY SENSES/, 'the room was offered the senses');
	like($joined, qr/OBSERVATION \(coding\)/, 'the observation rides back into the next model turn');
	like($joined, qr/seek is in Music/, 'with the sense answer');
}

# ---------------------------------------------------------------- the wiring is present
{
	my $root = root();
	like(read_file("$root/lib/JawnOS/Controller/mail_ws.pm"), qr/pen_room_senses/,
		'the websocket path computes the room senses');
	like(read_file("$root/lib/JawnOS/Controller/mail_ws.pm"), qr/senses => \$room_senses/,
		'and passes them to the runner');

	my $sections = read_file("$root/templates/pen/config.html.ep");
	like($sections, qr/pen_sense/, 'the sidebar has a sense control');
	like($sections, qr/pen_room_senses/, 'and asks which senses are available');
	like($sections, qr/'Senses'/, 'under a Senses label');
	my $shell = read_file("$root/templates/pen/sidebar.html.ep");
	like($shell, qr/sense => \$_->\{'key'\}/, 'the shell roster carries the enabled senses for @ autocomplete');
	like($sections, qr/setting="pen_coding_source"/, 'the sidebar has a coding thread source picker');

	like(read_file("$root/templates/apps/pen.html.ep"), qr/pen_senses/, 'the room bar names the enabled senses');

	my $js = read_file("$root/public/js/manager/pen.js");
	like($js, qr/\.pen_sense/, 'pen.js saves the sense toggles');
	like($js, qr/field: 'pen_senses'/, 'as the conversation pen_senses field');
	like($js, qr/pen_send_coding/, 'pen.js handles the Send to Coding agent button');
	like($js, qr{/manager/coding/heal}, 'and hands the change to the Coding agent run queue');
	like($js, qr/pen_watch_run/, 'and offers Watch this run after queueing');
	like($js, qr/penWatchRun\(conv, host\)/, 'opening the IDE agent thread');
	like($js, qr/ideAgentSelect\(conv, host\)/, 'selecting the new thread in the IDE');
	like($js, qr/sessionStorage.setItem\('ide_agent_selected'/, 'remembering the IDE thread for the boot');
	like($js, qr/source: source/, 'naming the IDE thread as the handoff settings source');
	like($js, qr/pen_uuid: uuid/, 'and naming the Pen room its answer comes back to');
	like($js, qr/will come back here/, 'telling the person the answer returns to the room');
	like($js, qr/select\[setting="pen_coding_source"\]/, 'pen.js reads the room picker before the IDE fallback');
	like(read_file("$root/lib/JawnOS/Controller/manager_misc11.pm"), qr/host => \$host/,
		'the heal route returns the host the run was queued on');
	like(read_file("$root/lib/JawnOS/Controller/manager_misc11.pm"), qr/coding_conversation_config_set\(\$conversation,/,
		'the handoff copies the IDE thread settings');
	like(read_file("$root/lib/JawnOS/Controller/manager_misc11.pm"), qr/agent_registry_note\('coding', \$conversation/,
		'and notes the new thread in the IDE rail');
	like($sections, qr/pen_consult/, 'the sidebar has the automatic-consult control');
	like(read_file("$root/templates/mail/message.html.ep"), qr/pen_send_coding/,
		'a sense answer offers Send to Coding agent');
	like(read_file("$root/lib/JawnOS/Domain/Sent.pm"), qr/pen_extract_consult_action/,
		'the room turn parses a consult action');

	like(read_file("$root/lib/JawnOS/Domain/Loader.pm"), qr/pen_room_senses/,
		'the domain loader knows the new subs');
}

done_testing();
