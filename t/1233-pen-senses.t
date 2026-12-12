# tests-for: lib/JawnOS/Domain/Sent.pm lib/JawnOS/Controller/mail_ws.pm templates/mail/pen_sections.html.ep templates/apps/pen.html.ep public/js/manager/pen.js lib/JawnOS/Domain/Loader.pm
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
use File::Slurp qw(read_file);
use JawnOSTest;

require JawnOS::Domain::Loader;

subs::preload($_) for qw(
	pen_room_senses pen_room_sense_answer pen_room_sense_mentions
	pen_room_schedule pen_room_run pen_room_participants
	random_string_creator rightNow manager_file_maker html_text
	db_query db_insert db_update setting_grabber setting_setter suds_grabber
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
	ok(!$by{'code'}{'available'} && !$by{'code'}{'enabled'}, 'code is off when the index is off');
	like($by{'code'}{'why'}, qr/code index/, 'and says why');

	my $only = subs::pen_room_senses({ pen_senses => 'coding' }, { available => $avail });
	my %only = map { $_->{'key'} => $_ } @$only;
	ok($only{'coding'}{'enabled'}, 'an explicit pen_senses list keeps the named sense');
	ok(!$only{'semantic'}{'enabled'}, 'and turns the others off');
	ok($only{'semantic'}{'available'}, 'without pretending they are unavailable');

	my $none = subs::pen_room_senses({ pen_senses => '' }, { available => $avail });
	is(scalar(grep { $_->{'enabled'} } @$none), 0, 'an empty pen_senses list turns every sense off');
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
}

# ---------------------------------------------------------------- the answers
{
	local *subs::coding_consult = sub { return { ok => 1, text => 'the seek control is in Music' } };
	local *subs::semantic_query = sub {
		return { ok => 1, matches => [ { title => 'Music', app => 'music', kind => 'topic', score => 0.9 } ] };
	};
	local *subs::code_index_query = sub {
		return { ok => 1, matches => [ { path => 'lib/X.pm', start => 1, end => 9, kind => 'sub', name => 'foo', score => 0.8 } ] };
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
	is($settings{"mail\x1fpen_active_room-sense"}, '', 'the running stamp clears');
}

# ---------------------------------------------------------------- the wiring is present
{
	my $root = root();
	like(read_file("$root/lib/JawnOS/Controller/mail_ws.pm"), qr/pen_room_senses/,
		'the websocket path computes the room senses');
	like(read_file("$root/lib/JawnOS/Controller/mail_ws.pm"), qr/senses => \$room_senses/,
		'and passes them to the runner');

	my $sections = read_file("$root/templates/mail/pen_sections.html.ep");
	like($sections, qr/pen_sense/, 'the sidebar has a sense control');
	like($sections, qr/pen_room_senses/, 'and asks which senses are available');
	like($sections, qr/'Senses'/, 'under a Senses label');
	like($sections, qr/sense => \$_->\{'key'\}/, 'the roster data carries the enabled senses for @ autocomplete');

	like(read_file("$root/templates/apps/pen.html.ep"), qr/pen_senses/, 'the room bar names the enabled senses');

	my $js = read_file("$root/public/js/manager/pen.js");
	like($js, qr/\.pen_sense/, 'pen.js saves the sense toggles');
	like($js, qr/field: 'pen_senses'/, 'as the conversation pen_senses field');

	like(read_file("$root/lib/JawnOS/Domain/Loader.pm"), qr/pen_room_senses/,
		'the domain loader knows the new subs');
}

done_testing();
