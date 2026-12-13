# tests-for: lib/JawnOS/Domain/Guide.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl lib/JawnOS/Manager/Part28.pm perl/Music/09_remote_control.pl lib/JawnOS/Controller/manager_help.pm
# covers:    A named play can target another machine. The fast play parser
#            returns the cleaned query with the resolved machine, so a title
#            that merely contains "on the" is kept. The generated play_music
#            tool declares `machine`. remote_command_execute resolves the name
#            and relays a named play to the peer's /music/play_search over the
#            signed music relay, never searching or playing here; a bare play
#            with a machine resumes that machine's /music/transport. An unknown
#            machine is refused by name. The peer route searches its own
#            library/archive and starts the match with the browser's own
#            console commands, then reads its player back so the caller knows
#            whether it actually started. A lost relay reply is recovered from
#            the peer's player state; one that still cannot be confirmed is
#            unverified, never reported as unreachable. The Guide window's fast
#            play runs a targeted play server-side instead of handing it to this
#            browser, and both server paths record the answer and outcome on the
#            turn so a client that lost the response can follow up.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json);
use Mojo::Message::Request;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Controller/manager_help.pm';
require JawnOS::Domain::Loader;
subs::preload($_) for qw(
	guide_turn_action_fast guide_turn_open update_database
);

# The remote relay, row and play-search helpers live in the Music part; a fake
# app keeps its route registrations from needing a live server.
my $remote_file = JawnOSTest::root() . '/perl/Music/09_remote_control.pl';
{
	package FakeMusicApp;
	sub new { return bless {}, shift }
	sub routes { return bless {}, 'FakeMusicRoutes' }
	package FakeMusicRoutes;
	sub get { return 1 }
	sub post { return 1 }
	package main;

	no warnings 'redefine';
	local *Manager::app = sub { return FakeMusicApp->new };
	require $remote_file;
}

package PlayTargetController;
sub new {
	my ($class, %params) = @_;
	my $req = Mojo::Message::Request->new;
	$req->method('POST');
	$req->url->path('/manager/help/act');
	return bless { params => { %params }, rendered => undef, req => $req }, $class;
}
sub param {
	my ($self, $name, $value) = @_;
	if (@_ >= 3) {
		$self->{'params'}{$name} = $value;
		return $value;
	}
	return $self->{'params'}{$name};
}
sub render {
	my ($self, %arg) = @_;
	$self->{'rendered'} = $arg{'json'};
	return $self;
}
sub req { return $_[0]{'req'} }
sub session { return undef }

package main;

# ---- the fast parser carries the machine with the cleaned query -------------
{
	# A canned confident score lets the test reach the play parser without a
	# guide-turn ledger. Only a real machine name resolves.
	local *subs::_guide_turn_action_score = sub {
		return { action => 'play_music', score => 1, margin => 1 };
	};
	local *Manager::remote_machine_by_words = sub {
		my $w = lc($_[0] // '');
		$w =~ s/^\s*(?:the|my|a|an)\s+//;
		return 'uuid-laptop' if $w eq 'laptop';
		return 'uuid-kitchen' if $w eq 'kitchen';
		return '';
	};

	my $fast = subs::guide_turn_action_fast({ question => 'play elliott smith on the laptop' });
	is($fast && $fast->{'action'}, 'play_music', 'a named play is the fast action');
	is_deeply($fast && $fast->{'params'}, { query => 'elliott smith', machine => 'uuid-laptop' },
		'the query is clean and the resolved machine rides along');

	my $title = subs::guide_turn_action_fast({ question => 'play a song on the radio' });
	is_deeply($title && $title->{'params'}, { query => 'a song on the radio' },
		'a title with "on the" is untouched when the name is not a machine');

	my $road = subs::guide_turn_action_fast({ question => 'play on the road again' });
	is_deeply($road && $road->{'params'}, { query => 'on the road again' },
		'a non-machine phrase stays in the query');

	my $empty = subs::guide_turn_action_fast({ question => 'play in the kitchen' });
	is($empty, undef, 'a machine phrase with nothing to play falls through');
}

# ---- the generated play_music tool declares the machine --------------------
my ($tool) = grep { ($_->{'name'} // '') eq 'play_music' } @gb::guide_tools;
ok($tool, 'play_music is a declared guide tool');
ok(exists $tool->{'args'}{'machine'}, 'the generated play_music tool declares machine');
like($tool->{'desc'} // '', qr/machine/i, 'and its description names the machine');

# ---- the relay names the peer route and carries the form -------------------
{
	my @relays;
	local *Manager::music_remote_row = sub {
		return { uuid => 'uuid-laptop', hostname => 'Laptop', connection => 'active' };
	};
	local *subs::signatorial_designer = sub { return 'sig-phone' };
	local *Manager::remote_relay_request = sub {
		my ($c, $extra) = @_;
		push @relays, $extra;
		return encode_json({ ok => 1, title => 'Elliott Smith', count => 1, add => 0 });
	};

	my $reply = Manager::music_remote_send(
		PlayTargetController->new, 'uuid-laptop', '/music/play_search',
		{ query => 'elliott smith', shuffle => 0, add => 0 },
	);
	is($reply->{'ok'}, 1, 'the relay answer is decoded');
	is(scalar @relays, 1, 'one relay is made');
	is($relays[0]{'url'}, '/music/play_search', 'it posts to the peer search route');
	is($relays[0]{'remote_uuid'}, 'uuid-laptop', 'to the named machine');
	is($relays[0]{'override'}, 'manual', 'over the manual signed relay');
	is($relays[0]{'type'}, 'post', 'as a post');
	is($relays[0]{'params'}{'query'}, 'elliott smith', 'the query rides along');
	is($relays[0]{'params'}{'shuffle'}, 0, 'with shuffle');
	is($relays[0]{'params'}{'add'}, 0, 'and add');
	is($relays[0]{'params'}{'remoted'}, 'yes', 'marked as a relayed request');
	is($relays[0]{'params'}{'source_signatorial'}, 'sig-phone', 'and names the caller');
}

# ---- the peer route searches its own library and starts the match ----------
{
	my (@searches, @console, @sends, @reads);
	local *Manager::help_music_file = sub {
		my ($c, $q, $shuffle, $add) = @_;
		push @searches, { q => $q, shuffle => $shuffle, add => $add };
		return {
			found => 1, kind => 'track', title => 'Elliott Smith',
			file => '/music/elliott/song.mp3', files => [ '/music/elliott/song.mp3' ],
			start => '/music/elliott/song.mp3', same_order => 1, add => ($add ? 1 : 0),
		};
	};
	local *Manager::music_transport_state = sub {
		push @reads, 1;
		return { playing => 1, title => 'Elliott Smith', file => '/music/elliott/song.mp3' };
	};
	local *Websocket::console_command = sub {
		my ($cmd, @args) = @_;
		push @console, [ $cmd, @args ];
		return 'console';
	};
	local *Websocket::send = sub { push @sends, [ @_ ]; return 1; };

	my $r = Manager::music_play_search_local(PlayTargetController->new, 'elliott smith', 0, 0);
	is($r->{'ok'}, 1, 'the peer search succeeds');
	is($r->{'title'}, 'Elliott Smith', 'and names the match');
	is($r->{'count'}, 1, 'with its track');
	is($r->{'playing'}, 1, 'and reads the player back as playing');
	is($r->{'playing_title'}, 'Elliott Smith', 'naming what the player reports');
	is(scalar @reads, 1, 'one player read-back proves it');
	is(scalar @searches, 1, 'the peer searched its own library');
	is($searches[0]{'q'}, 'elliott smith', 'for the cleaned query');
	is($console[0][0], 'musicPlayTrack', 'and sent the local player the track');
	is(scalar @sends, 1, 'over the peer server console');
}

# ---- a peer play that never starts says so, rather than claiming playback --
{
	local *Manager::help_music_file = sub {
		return {
			found => 1, kind => 'track', title => 'Elliott Smith',
			file => '/music/elliott/song.mp3', files => [ '/music/elliott/song.mp3' ],
			start => '/music/elliott/song.mp3', same_order => 1, add => 0,
		};
	};
	local *Manager::music_transport_state = sub { return { playing => 0 } };
	local *Websocket::console_command = sub { return 'console' };
	local *Websocket::send = sub { return 1; };

	my $r = Manager::music_play_search_local(PlayTargetController->new, 'elliott smith', 0, 0);
	is($r->{'ok'}, 1, 'the search still answers ok');
	is($r->{'playing'}, 0, 'but reports that the player did not start');
	ok(!exists $r->{'playing_title'}, 'and names no playing title');
}

# ---- an add is not read back: it has nothing to start ----------------------
{
	local *Manager::help_music_file = sub {
		return {
			found => 1, kind => 'track', title => 'Elliott Smith',
			file => '/music/elliott/song.mp3', files => [ '/music/elliott/song.mp3' ],
			start => '/music/elliott/song.mp3', same_order => 1, add => 1,
		};
	};
	my $reads = 0;
	local *Manager::music_transport_state = sub { $reads++; return { playing => 1 } };
	local *Websocket::console_command = sub { return 'console' };
	local *Websocket::send = sub { return 1; };

	my $r = Manager::music_play_search_local(PlayTargetController->new, 'elliott smith', 0, 1);
	is($r->{'ok'}, 1, 'the add answers ok');
	is($reads, 0, 'and never reads the player back');
	ok(!exists $r->{'playing'}, 'with no playback claim');
}

# ---- a named play resolves and relays, never playing here ------------------
{
	my (@sent, @local_searches, @console);
	local *Manager::guide_resolve_action = sub { return $_[0] };
	local *help::learned_verbs = sub { return [] };
	local *help::binding_verb_names = sub { return [] };
	local *Manager::_guide_definition_lookup = sub { return undef };
	local *Manager::remote_machine_by_words = sub {
		my $w = lc($_[0] // '');
		$w =~ s/^\s*(?:the|my|a|an)\s+//;
		return $w eq 'laptop' ? 'uuid-laptop' : '';
	};
	local *Manager::music_remote_row = sub {
		return { uuid => 'uuid-laptop', hostname => 'Laptop', fqdn => 'laptop.local', signatorial => 'sig-laptop', connection => 'active' };
	};
	local *subs::signatorial_designer = sub { return 'sig-phone' };
	local *Manager::music_remote_send = sub {
		my ($c, $uuid, $path, $params) = @_;
		push @sent, { uuid => $uuid, path => $path, params => { %{ $params || {} } } };
		return { ok => 1, title => 'Elliott Smith', count => 1, add => 0 };
	};
	local *Manager::help_music_file = sub {
		push @local_searches, 1;
		return { found => 1, kind => 'track', title => 'Local Wrong',
			file => '/music/local.mp3', files => [ '/music/local.mp3' ], start => '/music/local.mp3' };
	};
	local *Websocket::console_command = sub {
		my ($cmd, @args) = @_;
		push @console, [ $cmd, @args ];
		return 'console';
	};
	local *Websocket::send = sub { return 1 };

	my $said = Manager::remote_command_execute(PlayTargetController->new, {
		action => 'play_music', query => 'elliott smith', machine => 'the laptop',
	});
	is($said, 'now playing Elliott Smith on Laptop', 'the named play answers with the peer match');
	is(scalar @sent, 1, 'one relay is made');
	is($sent[0]{'path'}, '/music/play_search', 'to the peer search route');
	is($sent[0]{'params'}{'query'}, 'elliott smith', 'carrying the query');
	is($sent[0]{'params'}{'shuffle'}, 0, 'with shuffle');
	is($sent[0]{'params'}{'add'}, 0, 'and add');
	is(scalar @local_searches, 0, 'this machine never searched its own library');
	is(scalar @console, 0, 'and never played here');
}

# ---- a bare play with a machine resumes that machine's player --------------
{
	my @sent;
	local *Manager::guide_resolve_action = sub { return $_[0] };
	local *help::learned_verbs = sub { return [] };
	local *help::binding_verb_names = sub { return [] };
	local *Manager::_guide_definition_lookup = sub { return undef };
	local *Manager::remote_machine_by_words = sub { return 'uuid-laptop' };
	local *Manager::music_remote_row = sub {
		return { uuid => 'uuid-laptop', hostname => 'Laptop', signatorial => 'sig-laptop', connection => 'active' };
	};
	local *subs::signatorial_designer = sub { return 'sig-phone' };
	local *Manager::music_remote_send = sub {
		my ($c, $uuid, $path, $params) = @_;
		push @sent, { uuid => $uuid, path => $path, params => { %{ $params || {} } } };
		return { ok => 1, action => 'play' };
	};

	my $said = Manager::remote_command_execute(PlayTargetController->new, {
		action => 'play_music', query => 'music', machine => 'the laptop',
	});
	is($said, 'Resumed the music on Laptop.', 'a bare play resumes the peer');
	is($sent[0]{'path'}, '/music/transport', 'through the peer transport route');
	is($sent[0]{'params'}{'action'}, 'play', 'with the play action');
}

# ---- an unknown machine is refused by name, never played locally ----------
{
	my (@sent, @local_searches);
	local *Manager::guide_resolve_action = sub { return $_[0] };
	local *help::learned_verbs = sub { return [] };
	local *help::binding_verb_names = sub { return [] };
	local *Manager::_guide_definition_lookup = sub { return undef };
	local *Manager::remote_machine_by_words = sub { return '' };
	local *Manager::music_remote_row = sub { return undef };
	local *Manager::music_remote_send = sub { push @sent, 1; return { ok => 1 } };
	local *Manager::help_music_file = sub { push @local_searches, 1; return { found => 1 } };

	my $said = Manager::remote_command_execute(PlayTargetController->new, {
		action => 'play_music', query => 'elliott smith', machine => 'the attic',
	});
	like($said, qr/could not find a reachable machine called "the attic"/,
		'the unknown machine is named back');
	is(scalar @sent, 0, 'nothing is relayed');
	is(scalar @local_searches, 0, 'and nothing plays here');
}

# ---- the Guide window's fast play runs a targeted play server-side ---------
{
	subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'play-target-test' });
	subs::update_database({});

	my @exec;
	local *help::live_verb_names = sub { return { play_music => 1 } };
	local *subs::_guide_turn_action_score = sub {
		return { action => 'play_music', score => 1, margin => 1 };
	};
	local *Manager::remote_machine_by_words = sub { return 'uuid-laptop' };
	local *Manager::remote_command_execute = sub {
		my ($c, $action) = @_;
		push @exec, { %{ $action || {} } };
		return 'now playing Elliott Smith on Laptop.';
	};

	my $c = PlayTargetController->new(
		model => 'test-model', topic => '', context => '{}', page => '',
		transcript => encode_json([ { role => 'user', content => 'play elliott smith on the laptop' } ]),
	);
	Manager::action_34818($c);
	my $r = $c->{'rendered'};
	is($r->{'action'}{'action'}, 'say', 'the fast targeted play answers in words');
	is($r->{'action'}{'text'}, 'now playing Elliott Smith on Laptop.', 'with the executor speech');
	is(scalar @exec, 1, 'the server executor runs once');
	is($exec[0]{'action'}, 'play_music', 'as play_music');
	is($exec[0]{'machine'}, 'uuid-laptop', 'with the resolved machine');
}

# ---- the Guide window's model path also runs a targeted play server-side ---
sub run_model_act {
	my ($question, $reply, $remote_result) = @_;
	my @exec;
	local $subs::device = 'guide-test';
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::guide_turn_action_rule = sub { return undef };
	local *subs::guide_turn_action_fast = sub { return undef };
	local *subs::guide_turn_prune = sub { return 0 };
	local *subs::voice_funnel_resolve = sub { return { ok => 0 } };
	local *subs::clock_zone_house = sub { return 'UTC' };
	local *subs::clock_zone_text = sub { return 'Sunday, December 06 2026, 12:00pm UTC' };
	local *subs::ai_role_thinking_effective = sub { return 0 };
	local *subs::ai_chat_parts_with_fallback = sub {
		return ([ { type => 'text', text => $reply } ], undef);
	};
	local *subs::render_in_subprocess = sub {
		my ($cc, $job, $cb) = @_;
		$cb->($cc, $job->());
	};
	local *help::actions_prompt = sub { return '' };
	local *help::prompt_tool_set = sub { return undef };
	local *help::data_plan_question = sub { return undef };
	local *help::media_intent_plan = sub { return undef };
	local *help::quick_reply_plan = sub { return undef };
	local *help::_rule_intent_plan = sub { return undef };
	local *help::money_spend_plan = sub { return undef };
	local *help::binding_verb_names = sub { return [] };
	local *help::live_verb_names = sub { return { play_music => 1, say => 1 } };
	local *Manager::guide_resolve_action = sub { return $_[0] };
	local *Manager::_guide_music_now = sub { return '' };
	local *Manager::remote_command_execute = sub {
		my ($c, $action) = @_;
		push @exec, { %{ $action || {} } };
		return defined $remote_result ? $remote_result : 'now playing Elliott Smith on Laptop.';
	};

	my $c = PlayTargetController->new(
		model => 'test-model', topic => '', context => '{}', page => '',
		transcript => encode_json([ { role => 'user', content => $question } ]),
	);
	Manager::action_34818($c);
	return ($c->{'rendered'} || {}, \@exec);
}

{
	my ($r, $exec) = run_model_act('play elliott smith on the laptop',
		'{"action":"play_music","query":"elliott smith","machine":"uuid-laptop"}');
	is($r->{'action'}{'action'}, 'say', 'the model path answers a targeted play in words');
	is($r->{'action'}{'text'}, 'now playing Elliott Smith on Laptop.', 'with the executor speech');
	is(scalar @{$exec}, 1, 'the model action runs server-side once');
	is($exec->[0]{'action'}, 'play_music', 'as play_music');
	is($exec->[0]{'machine'}, 'uuid-laptop', 'with the machine');
}

{
	my ($r, $exec) = run_model_act('play elliott smith',
		'{"action":"play_music","query":"elliott smith"}');
	is($r->{'action'}{'action'}, 'play_music', 'a no-machine model play is still handed to the browser');
	is($r->{'action'}{'query'}, 'elliott smith', 'with its query');
	is(scalar @{$exec}, 0, 'and no server executor runs');
}

# ---- a server-run play records its answer and outcome on the turn ----------
{
	my ($r, $exec) = run_model_act(
		'play star trek on the laptop',
		'{"action":"play_music","query":"Star Trek","machine":"Laptop"}',
		{ ok => 1, verified => 1, speech => 'now playing Star Trek on Laptop.' },
	);
	is($r->{'action'}{'action'}, 'say', 'a verified named play answers in words');
	is(scalar @{$exec}, 1, 'the action runs server-side once');
	my $turn = $r->{'turn'};
	ok($turn, 'the turn is named in the answer');
	my $row = subs::db_query(
		'select answer, action_ok, action_app, outcome from guide_turn where uuid = ?', $turn,
	)->hashes->[0];
	is($row->{'answer'}, 'now playing Star Trek on Laptop.',
		'the spoken answer is persisted for a client that lost it');
	is($row->{'action_ok'}, '1', 'the turn records that the play worked');
	is($row->{'action_app'}, 'music', 'and names Music');
	is($row->{'outcome'}, 'verified', 'with the player read-back as verified');
}

{
	my ($r, $exec) = run_model_act(
		'play star trek on the laptop',
		'{"action":"play_music","query":"Star Trek","machine":"Laptop"}',
		{ ok => 1, uncertain => 1,
			speech => 'I sent it to Laptop, but it did not confirm in time.' },
	);
	my $row = subs::db_query(
		'select outcome from guide_turn where uuid = ?', $r->{'turn'},
	)->hashes->[0];
	is($row->{'outcome'}, 'unverified',
		'a play that could not be confirmed is unverified, not verified');
}

# ---- the structured result parts keep a real refusal apart from a timeout --
{
	local *Manager::remote_command_execute = sub {
		return { ok => 0, error => 'found nothing to play' };
	};
	my ($speech, $ok, $outcome, $error) =
		Manager::_guide_remote_play_execute(PlayTargetController->new, {
			action => 'play_music', query => 'nothing', machine => 'Laptop',
		});
	is($speech, 'found nothing to play', 'a real refusal is spoken');
	is($ok, 0, 'and is not ok');
	is($outcome, 'failed', 'a real refusal is a failed outcome');
	is($error, 'found nothing to play', 'and lands as the named error');
}

{
	local *Manager::remote_command_execute = sub {
		return { ok => 1, uncertain => 1,
			speech => 'I sent it to Laptop, but it did not confirm in time.' };
	};
	my ($speech, $ok, $outcome, $error) =
		Manager::_guide_remote_play_execute(PlayTargetController->new, {
			action => 'play_music', query => 'Star Trek', machine => 'Laptop',
		});
	is($ok, 1, 'a timed-out play stays ok');
	is($outcome, 'unverified', 'but is unverified');
	ok(!defined $error, 'with no named refusal');
}

# ---- the follow-up reads the turn the client started, not an older one -----
{
	subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'followup-test' });
	subs::update_database({});
	my $conversation = 'followup-test-conversation';
	my $started = 1_800_000_000_000;
	my $uuid = subs::guide_turn_open({
		surface => 'act', path => 'model', device => 'mobile',
		conversation => $conversation,
		question => 'Play Star Trek on the laptop.',
		answer => 'now playing Star Trek on Laptop.',
		action => 'play_music', action_ok => 1, outcome => 'verified',
		timestamp => $started + 4000,
	});
	my $row = Manager::guide_followup_answer(
		$conversation, $started, 'Play Star Trek on the laptop.');
	ok($row, 'the lost turn is found');
	is($row->{'text'}, 'now playing Star Trek on Laptop.', 'with the answer it spoke');
	is($row->{'uuid'}, $uuid, 'and its own turn uuid');
	is(Manager::guide_followup_answer($conversation, $started, 'A different question'),
		undef, 'a different question never collects that answer');
	is(Manager::guide_followup_answer('another thread', $started, 'Play Star Trek on the laptop.'),
		undef, 'and neither does another conversation');
}

# ---- the follow-up request answers from the ledger, without a second run ---
{
	my $base = 'followup-branch';
	my $key = subs::guide_conversation_key({
		base => $base, person => undef, device => subs::device_setter(), app => '',
	});
	my $since = 1_800_000_100_000;
	subs::guide_turn_open({
		surface => 'act', path => 'model', device => 'mobile',
		conversation => $key,
		question => 'Play Star Trek on the laptop.',
		answer => 'now playing Star Trek on Laptop.',
		action => 'play_music', action_ok => 1, outcome => 'verified',
		timestamp => $since + 3000,
	});

	my $c = PlayTargetController->new(
		followup => 1, conversation => $base, since => $since,
		question => 'Play Star Trek on the laptop.',
	);
	Manager::action_34818($c);
	my $r = $c->{'rendered'} || {};
	is($r->{'followup'}, 1, 'the follow-up request is answered from the ledger');
	is($r->{'action'}{'action'}, 'say', 'as a spoken answer');
	is($r->{'action'}{'text'}, 'now playing Star Trek on Laptop.',
		'with the answer the lost turn recorded');

	my $c2 = PlayTargetController->new(
		followup => 1, conversation => $base, since => $since,
		question => 'A different question.',
	);
	Manager::action_34818($c2);
	is(($c2->{'rendered'} || {})->{'followup'}, 0,
		'a different question is not answered from that turn');
}

# ---- a lost relay reply is recovered by reading the peer's player ----------
{
	local *Manager::remote_machine_by_words = sub { return 'uuid-laptop' };
	local *Manager::music_remote_row = sub {
		return { uuid => 'uuid-laptop', hostname => 'Laptop', fqdn => 'laptop.local',
			signatorial => 'sig-laptop', connection => 'active' };
	};
	local *subs::signatorial_designer = sub { return 'sig-phone' };
	local *Manager::music_remote_send = sub {
		return { ok => 0, error => 'that machine did not answer' };
	};
	local *Manager::music_remote_get = sub {
		my ($c, $uuid, $path) = @_;
		is($path, '/music/transport_state', 'the follow-up reads the peer player');
		return { ok => 1, playing => 1, title => 'Star Trek', file => '/music/star-trek.mp4' };
	};
	my $result = Manager::guide_play_music_machine_result(PlayTargetController->new,
		{ query => 'Star Trek', machine => 'the laptop' });
	is($result->{'ok'}, 1, 'a lost reply is not a failed play');
	is($result->{'verified'}, 1, 'the player read-back verifies it');
	is($result->{'recovered'}, 1, 'and says the reply was the part that was lost');
	like($result->{'speech'}, qr/now playing Star Trek on Laptop/,
		'speaking the track the player actually reports');
}

# ---- when the follow-up cannot confirm, the answer says so, not "unreachable"
{
	local *Manager::remote_machine_by_words = sub { return 'uuid-laptop' };
	local *Manager::music_remote_row = sub {
		return { uuid => 'uuid-laptop', hostname => 'Laptop', fqdn => 'laptop.local',
			signatorial => 'sig-laptop', connection => 'active' };
	};
	local *subs::signatorial_designer = sub { return 'sig-phone' };
	local *Manager::music_remote_send = sub {
		return { ok => 0, error => 'that machine did not answer' };
	};
	local *Manager::music_remote_get = sub { return { ok => 0, error => 'no answer' } };
	my $result = Manager::guide_play_music_machine_result(PlayTargetController->new,
		{ query => 'Star Trek', machine => 'the laptop' });
	is($result->{'ok'}, 1, 'an unconfirmed play is not a failure');
	is($result->{'uncertain'}, 1, 'it is marked uncertain');
	like($result->{'speech'}, qr/did not confirm in time/,
		'and the speech says the confirmation was missing');
	unlike($result->{'speech'}, qr/could not reach/i,
		'without claiming the machine was unreachable');
}

# ---- a peer that found the track but did not start it is read back again ---
{
	local *Manager::remote_machine_by_words = sub { return 'uuid-laptop' };
	local *Manager::music_remote_row = sub {
		return { uuid => 'uuid-laptop', hostname => 'Laptop', fqdn => 'laptop.local',
			signatorial => 'sig-laptop', connection => 'active' };
	};
	local *subs::signatorial_designer = sub { return 'sig-phone' };
	local *Manager::music_remote_send = sub {
		return { ok => 1, title => 'Star Trek', count => 1, playing => 0, add => 0 };
	};
	local *Manager::music_remote_get = sub {
		return { ok => 1, playing => 1, title => 'Star Trek' };
	};
	my $result = Manager::guide_play_music_machine_result(PlayTargetController->new,
		{ query => 'Star Trek', machine => 'the laptop' });
	is($result->{'ok'}, 1, 'the play is ok');
	is($result->{'verified'}, 1, 'and verified once the player catches up');
	like($result->{'speech'}, qr/now playing Star Trek on Laptop/,
		'speaking the confirmed track');
}

done_testing();
