# tests-for: perl/gb/10_voice_actions_comms.pl perl/gb/app_actions.jawncode lib/JawnOS/Controller/voice_music_extra.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Manager/Part29.pm perl/Music/09_remote_control.pl perl/help/topics_apps.pl
# covers:    The Music transport can target another machine. The app action
#            declares `machine` and `target` beside `action`; the controller
#            resolves the person's words with Manager::remote_machine_by_words,
#            checks the machine is reachable, and relays the action through the
#            same signed music relay the /music/transport route uses - it never
#            sends the command to this machine instead. A remote seek_delta is
#            refused with a clear answer rather than seeking here. With no
#            machine (or "local") the existing local transport is unchanged, and
#            the spoken answer names a targeted machine. The Guide's fast play
#            parser drops a trailing machine phrase from the query only when the
#            name is a real machine, so a title that contains "on the" survives.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);
use Mojo::Message::Request;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/10_voice_actions_comms.pl';
require './perl/help.pl';
require 'JawnOS/Controller/voice_music_extra.pm';
require 'JawnOS/Manager/Part29.pm';

# The remote relay and row helpers live in the Music part; a fake app keeps its
# route registrations from needing a live server.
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

package MusicTargetController;
sub new {
	my ($class, %params) = @_;
	my $req = Mojo::Message::Request->new;
	$req->method('POST');
	$req->url->path('/manager/music/transport');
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

package main;

# ---- the app action declares the target and speaks it -----------------------
my ($transport) = grep {
	($_->{'app'} // '') eq 'music' && ($_->{'do'} // '') eq 'transport'
} @gb::app_actions_fallback;
ok($transport, 'the music transport app action is declared');
ok(exists $transport->{'params'}{'machine'}, 'it declares a machine parameter');
ok(exists $transport->{'params'}{'target'}, 'it declares a target parameter');
ok(exists $transport->{'params'}{'value'}, 'it declares a value for volume and mute');
like($transport->{'params'}{'machine'} // '', qr/laptop|machine/i,
	'the machine description uses the person\'s words');
ok(!exists $transport->{'required'}{'machine'},
	'machine is not required for every transport action');

is($transport->{'speech'}->({ action => 'pause' }, { action => 'pause' }),
	'Paused.', 'the local answer is unchanged');
is($transport->{'speech'}->({ action => 'pause', machine => 'Laptop' }, { action => 'pause' }),
	"Paused the Laptop's music.", 'a targeted answer names the machine the route reached');
is($transport->{'speech'}->({ action => 'pause' }, { action => 'pause', machine => 'the laptop' }),
	"Paused the laptop's music.", 'the person\'s words name it when the route cannot');

# ---- a remote transport is not proved by this machine's player -------------
{
	my $local = $Manager::APP_VERIFY_SPEC->('music', 'transport', { action => 'pause' });
	ok(ref $local eq 'HASH' && ($local->{'field'} // '') eq 'playing',
		'a local transport still reads this player back');
	is($Manager::APP_VERIFY_SPEC->('music', 'transport', { action => 'pause', machine => 'the laptop' }),
		undef, 'a targeted transport skips this machine\'s read-back');
	is($Manager::APP_VERIFY_SPEC->('music', 'transport', { action => 'play', target => 'uuid-laptop' }),
		undef, 'a target uuid skips it too');
	ok(ref $Manager::APP_VERIFY_SPEC->('music', 'transport', { action => 'pause', machine => 'local' }) eq 'HASH',
		'the word local keeps the read-back');
}

# ---- no machine keeps the local transport exactly --------------------------
{
	my (@console, @relays, @local);
	local *Websocket::console_command = sub {
		my ($cmd, @args) = @_;
		push @console, [ $cmd, @args ];
		return 'console';
	};
	local *Websocket::send = sub { return 1 };
	local *Manager::music_remote_relay = sub { push @relays, 1; return { ok => 1 } };
	local *Manager::music_transport_local = sub {
		my ($action, $opts) = @_;
		push @local, { action => $action, opts => { %{ $opts || {} } } };
		return 1;
	};

	my $c = MusicTargetController->new(action => 'pause');
	Manager::action_99710($c);
	is($c->{'rendered'}{'ok'}, 1, 'a local pause is accepted');
	is($c->{'rendered'}{'action'}, 'pause', 'and names the action');
	is_deeply($console[0], [ 'musicTransportLocal', 'pause' ],
		'the local console command is unchanged');
	is(scalar @relays, 0, 'and nothing is relayed');

	@console = ();
	my $seek = MusicTargetController->new(action => 'seek_percent', percent => '50');
	Manager::action_99710($seek);
	is($seek->{'rendered'}{'ok'}, 1, 'a local seek is accepted');
	is(scalar @local, 1, 'and still calls the local transport');
	is($local[0]{'action'}, 'seek_percent', 'with the seek action');
	is($local[0]{'opts'}{'percent'}, 50, 'and the requested percent');

	@console = ();
	my $word = MusicTargetController->new(action => 'pause', machine => 'local');
	Manager::action_99710($word);
	is_deeply($console[0], [ 'musicTransportLocal', 'pause' ],
		'the word "local" keeps the command here');

	@console = ();
	@relays = ();
	my $relayed = MusicTargetController->new(action => 'pause', machine => 'the laptop', remoted => 'yes');
	Manager::action_99710($relayed);
	is_deeply($console[0], [ 'musicTransportLocal', 'pause' ],
		'a relayed request acts here, never again');
	is(scalar @relays, 0, 'and is not relayed onward');
}

# ---- a named machine resolves and relays -----------------------------------
{
	my @relayed;
	local *Manager::remote_machine_by_words = sub {
		my $w = lc($_[0] // '');
		$w =~ s/^\s*(?:the|my|a|an)\s+//;
		return $w eq 'laptop' ? 'uuid-laptop' : '';
	};
	local *Manager::music_remote_row = sub {
		my ($uuid) = @_;
		return $uuid eq 'uuid-laptop'
			? { uuid => 'uuid-laptop', hostname => 'Laptop', fqdn => 'laptop.local', signatorial => 'sig-laptop', connection => 'active' }
			: undef;
	};
	local *subs::signatorial_designer = sub { return 'sig-phone' };
	local *Manager::remote_relay_request = sub {
		my ($c) = @_;
		push @relayed, {
			uuid => $c->param('remote_uuid'),
			action => $c->param('action'),
			value => $c->param('value'),
			time => $c->param('time'),
			path => $c->req->url->path,
		};
		return encode_json({ ok => 1, action => $c->param('action') });
	};
	local *Manager::music_transport_local = sub { return 1 };

	my $c = MusicTargetController->new(action => 'pause', machine => 'the laptop');
	Manager::action_99710($c);
	is($c->{'rendered'}{'ok'}, 1, 'the peer answered');
	is($c->{'rendered'}{'machine'}, 'Laptop', 'the answer names the machine');
	is(scalar @relayed, 1, 'the action is relayed once');
	is($relayed[0]{'uuid'}, 'uuid-laptop', 'to the resolved machine');
	is($relayed[0]{'path'}, '/music/transport', 'through the target-aware transport route');
	is($relayed[0]{'action'}, 'pause', 'carrying the action');

	@relayed = ();
	my $volume = MusicTargetController->new(action => 'volume', value => '0.5', machine => 'laptop');
	Manager::action_99710($volume);
	is(scalar @relayed, 1, 'a remote volume is relayed');
	is($relayed[0]{'action'}, 'volume', 'as a volume action');
	is($relayed[0]{'value'}, '0.5', 'with the level');

	@relayed = ();
	my $seek = MusicTargetController->new(action => 'seek_time', time => '90', machine => 'laptop');
	Manager::action_99710($seek);
	is(scalar @relayed, 1, 'a remote seek time is relayed');
	is($relayed[0]{'action'}, 'seek_time', 'as a seek_time action');
	is($relayed[0]{'time'}, '90', 'with the position');

	@relayed = ();
	my $clock = MusicTargetController->new(action => 'seek_time', time => '2:30', machine => 'laptop');
	Manager::action_99710($clock);
	is($relayed[0]{'time'}, 150, 'a minutes:seconds seek is parsed before it is relayed');

	@relayed = ();
	my $bad_time = MusicTargetController->new(action => 'seek_time', time => 'soon', machine => 'laptop');
	Manager::action_99710($bad_time);
	is($bad_time->{'rendered'}{'ok'}, 0, 'a malformed remote seek time is refused');
	is(scalar @relayed, 0, 'and nothing is relayed');

	@relayed = ();
	my $mute = MusicTargetController->new(action => 'mute', value => '1', machine => 'laptop');
	Manager::action_99710($mute);
	is(scalar @relayed, 1, 'a remote mute is relayed');
	is($relayed[0]{'value'}, 1, 'with the mute switch');

	@relayed = ();
	my $bad_volume = MusicTargetController->new(action => 'volume', value => '2', machine => 'laptop');
	Manager::action_99710($bad_volume);
	is($bad_volume->{'rendered'}{'ok'}, 0, 'a remote volume outside 0 to 1 is refused');
	is(scalar @relayed, 0, 'and nothing is relayed');

	@relayed = ();
	my $target = MusicTargetController->new(action => 'next', target => 'uuid-laptop');
	Manager::action_99710($target);
	is(scalar @relayed, 1, 'a uuid in target is relayed too');
	is($relayed[0]{'uuid'}, 'uuid-laptop', 'to the target uuid');
}

# ---- a remote relative seek is refused, never acted on here ----------------
{
	my (@relayed, @local);
	local *Manager::remote_machine_by_words = sub { return 'uuid-laptop' };
	local *Manager::music_remote_row = sub {
		return { uuid => 'uuid-laptop', hostname => 'Laptop', signatorial => 'sig-laptop', connection => 'active' };
	};
	local *subs::signatorial_designer = sub { return 'sig-phone' };
	local *Manager::remote_relay_request = sub { push @relayed, 1; return encode_json({ ok => 1 }) };
	local *Manager::music_transport_local = sub { push @local, 1; return 1 };

	my $c = MusicTargetController->new(action => 'seek_delta', delta => '30', machine => 'laptop');
	Manager::action_99710($c);
	is($c->{'rendered'}{'ok'}, 0, 'a remote relative seek is refused');
	like($c->{'rendered'}{'error'} // '', qr/relative seek|percent or a time/i,
		'and the refusal says why');
	is(scalar @relayed, 0, 'nothing is relayed');
	is(scalar @local, 0, 'and nothing seeks on this machine');
}

# ---- an unknown machine is named back, never acted on ----------------------
{
	my @local;
	local *Manager::remote_machine_by_words = sub { return '' };
	local *Manager::music_remote_row = sub { return undef };
	local *Manager::music_transport_local = sub { push @local, 1; return 1 };

	my $c = MusicTargetController->new(action => 'pause', machine => 'the attic');
	Manager::action_99710($c);
	is($c->{'rendered'}{'ok'}, 0, 'an unknown machine is refused');
	like($c->{'rendered'}{'error'} // '', qr/could not find/i,
		'and the answer says which machine it could not find');
	is(scalar @local, 0, 'nothing acts on this machine');
}

# ---- the peer's transport carries a seek time ------------------------------
like(read_file(JawnOSTest::root() . '/perl/Music/09_remote_control.pl'),
	qr/time => \$c->param\('time'\)/,
	'the /music/transport route hands the peer player a seek time');

# ---- the fast play parser drops a real machine phrase ----------------------
require JawnOS::Domain::Loader;
subs::preload('guide_turn_action_fast');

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

	for my $case (
		[ 'play elliott smith on the laptop', 'elliott smith', 'uuid-laptop' ],
		[ 'play elliott smith in the kitchen', 'elliott smith', 'uuid-kitchen' ],
		[ 'play the test band on the laptop right now', 'the test band', 'uuid-laptop' ],
		[ 'play a song on the radio', 'a song on the radio', undef ],
		[ 'play on the road again', 'on the road again', undef ],
	) {
		my ($question, $want, $machine) = @{$case};
		my $fast = subs::guide_turn_action_fast({ question => $question });
		my $expect = { query => $want };
		$expect->{'machine'} = $machine if defined $machine;
		is_deeply($fast && $fast->{'params'}, $expect,
			qq{"$question" searches for "$want"});
	}

	is(subs::guide_turn_action_fast({ question => 'play in the kitchen' }), undef,
		'a machine phrase with nothing to play falls through instead of playing locally');
}

done_testing();
