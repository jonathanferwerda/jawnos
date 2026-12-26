# tests-for: lib/JawnOS/Stage/Decks.pm lib/JawnOS/Stage/Store.pm lib/JawnOS/Stage/Devices.pm lib/JawnOS/Stage/Show.pm lib/JawnOS/Controller/manager_stage.pm lib/JawnOS/Routes/manager_stage.pm
# covers:    Stage's console deck read model: the Audio deck reads the house
#            plan, its manage switch, uplink, Music routing map and player
#            cache transport; the Video deck reads the per-screen mvo map with
#            its quality caps and the video producer setting; the Lights deck
#            lists only the pin/relay/pwm/light devices and says the engine is
#            not built; the cue row reads the stored shows and this machine's
#            cue position and held flag; and GET /manager/stage/state returns
#            the stored rooms, devices, scenes, modes, shows, cross-machine runs
#            and the decks without running a scene or writing a row.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;
use JawnOS::Stage::Store ();
use JawnOS::Stage::Devices ();
use JawnOS::Stage::Show ();
use JawnOS::Stage::Decks ();

subs::preload($_) for qw(
	ui format_name unformat_name sound_house_level
	setting_grabber setting_setter rightNow signatorial_designer access_app_for_path
	db_query db_insert db_update db_delete random_string_creator tombstone_writer
	cache_get audio_plan_read audio_manage_read audio_uplink_read
);

local *subs::signatorial_designer = sub { return 'stage-deck-test-machine' };
local *subs::cache_get = sub {
	my ($params) = @_;
	return {} unless ref $params eq 'HASH' && ($params->{'app'} // '') eq 'music'
		&& ($params->{'context'} // '') eq 'player';
	return {
		state       => 'playing',
		file        => '/music/test.mp3',
		key         => 'k1',
		title       => 'Test Song',
		artist      => 'Test Artist',
		album       => 'Test Album',
		currentTime => 42.5,
		duration    => 180,
	};
};

require JawnOS::Audio::Plan;

subs::setting_setter({
	app => 'sound', setting => 'audio_plan', device => 'all',
	value => encode_json(JawnOS::Audio::Plan::audio_plan_default()),
});
subs::setting_setter({
	app => 'sound', setting => 'audio_manage', device => 'all', value => '1',
});
subs::setting_setter({
	app => 'sound', setting => 'audio_uplink', device => 'all', value => 'server:7060',
});
subs::setting_setter({
	app => 'music', setting => 'mao', value => encode_json({ music => 'stereo', app => 'off' }),
});
subs::setting_setter({
	app => 'music', setting => 'mvo',
	value => encode_json({
		me => 'on',
		'laptop-uuid' => { on => 1, cap => 'low' },
		'phone-uuid' => { on => 0, cap => 'high' },
		'bad-cap' => { on => 1, cap => 'ultra' },
	}),
});
subs::setting_setter({
	app => 'music', setting => 'video',
	value => encode_json({ remote_engine => 1 }),
});

# ---------------------------------------------------------------- device fixtures
JawnOS::Stage::Devices::stage_device_save({
	name => 'Living Lights', room => 'Living Room', kind => 'lights',
	driver => 'light', chip_id => 'chip-1', pin => 4, component => 'led',
	capabilities => [ 'power' ],
});
JawnOS::Stage::Devices::stage_device_save({
	name => 'Stage Relay', room => 'Stage', kind => 'relay',
	driver => 'relay', chip_id => 'chip-1', pin => 5,
	capabilities => [ 'power' ],
});
JawnOS::Stage::Devices::stage_device_save({
	name => 'Dimmer PWM', room => 'Stage', kind => 'lights',
	driver => 'pwm', chip_id => 'chip-1', pin => 6,
	capabilities => [ 'power' ],
});
JawnOS::Stage::Devices::stage_device_save({
	name => 'Denon Receiver', room => 'Living Room', kind => 'receiver',
	driver => 'network', address => 'denon.test', capabilities => [ 'power' ],
});

# ---------------------------------------------------------------- show fixture
my $show = JawnOS::Stage::Store::stage_show_save({
	name => 'Band Set',
	room => 'Stage',
	cues => [
		{ name => 'Open', scene => 'watch_movie', room => 'Living Room', mode => 'movie',
			follow => { at => 12.5 } },
		{ name => 'Close', scene => 'party', critical => 0 },
	],
});
ok($show->{'ok'}, 'the show fixture saves');
my $machine = JawnOS::Stage::Store::stage_store_machine();
subs::setting_setter({
	app => 'stage', setting => 'show_position', device => $machine,
	value => encode_json({ band_set => { last => 0, held => 1 } }),
});

# ---------------------------------------------------------------- the deck read
my $decks = JawnOS::Stage::Decks::stage_deck_read();
ok($decks->{'ok'}, 'the deck read answers ok');
is($decks->{'source'}, 'stored', 'and names itself a stored reading');

# audio
is($decks->{'audio'}{'manage'}, 1, 'the audio deck reads the manage switch');
is($decks->{'audio'}{'uplink'}, 'server:7060', 'and the house uplink');
ok(ref $decks->{'audio'}{'plan'} eq 'HASH', 'the audio plan is carried');
is($decks->{'audio'}{'counts'}{'master'}, 4, 'the plan counts its master rack slots');
is($decks->{'audio'}{'mao'}{'music'}, 'stereo', 'the Music routing map is read');
is($decks->{'audio'}{'mao'}{'app'}, 'off', 'with every stored value');
is($decks->{'audio'}{'transport'}{'playing'}, 1, 'the player cache transport is playing');
is($decks->{'audio'}{'transport'}{'title'}, 'Test Song', 'with its title');
is($decks->{'audio'}{'transport'}{'currentTime'}, 42.5, 'and its position');
is($decks->{'audio'}{'transport'}{'duration'}, 180, 'and duration');

# video
is($decks->{'video'}{'count'}, 4, 'the video deck lists every screen key');
is($decks->{'video'}{'enabled'}, 3, 'counting the enabled screens');
my %screen = map { $_->{'key'} => $_ } @{ $decks->{'video'}{'screens'} };
is($screen{'me'}{'enabled'}, 1, 'this machine screen is on');
is($screen{'laptop-uuid'}{'cap'}, 'low', 'a peer cap is read');
is($screen{'phone-uuid'}{'enabled'}, 0, 'a disabled peer stays off');
is($screen{'bad-cap'}{'cap'}, 'auto', 'an unknown cap falls back to auto');
is($decks->{'video'}{'engine'}{'remote'}, 1, 'the video producer choice is read');

# lights
is($decks->{'lights'}{'engine'}, 0, 'the lighting engine is named not built');
is($decks->{'lights'}{'count'}, 3, 'three light-capable devices are listed');
my %light = map { $_->{'name'} => $_ } @{ $decks->{'lights'}{'devices'} };
ok($light{'living_lights'}, 'the light driver device is in the lights deck');
ok($light{'stage_relay'}, 'the relay driver device is in the lights deck');
ok($light{'dimmer_pwm'}, 'the pwm driver device is in the lights deck');
ok(!$light{'denon_receiver'}, 'a network receiver is not in the lights deck');
is($light{'dimmer_pwm'}{'driver'}, 'pwm', 'each entry names its driver');

# cue
is($decks->{'cue'}{'count'}, 1, 'the cue deck lists the stored show');
my $listed = $decks->{'cue'}{'shows'}[0];
is($listed->{'name'}, 'band_set', 'under its stored name');
is($listed->{'cues'}, 2, 'with its cue count');
is($listed->{'cue_list'}[0]{'scene'}, 'watch_movie', 'with each cue scene');
is($listed->{'cue_list'}[0]{'follow'}{'at'}, 12.5, 'and a follow marker');
is($listed->{'cue_list'}[1]{'critical'}, 0, 'and a non-critical flag');
is($decks->{'cue'}{'states'}{'band_set'}{'last'}, 0, 'the cue row carries this machine position');
is($decks->{'cue'}{'states'}{'band_set'}{'held'}, 1, 'and its held flag');

# A two-way receiver's current state is part of the deck read model (00000204).
{
	JawnOS::Stage::Devices::stage_device_save({
		name => 'Two Way Denon', room => 'Living Room', kind => 'receiver',
		driver => 'network', protocol => 'denon', address => 'denon.test',
		capabilities => [ 'power', 'input', 'volume' ],
	});
	require JawnOS::Stage::Driver;
	local *JawnOS::Stage::Driver::_denon_read = sub {
		return { ok => 1, state => { power => 'on', input => 'TV', volume => 35, mute => 'off' } };
	};
	my $read = JawnOS::Stage::Decks::stage_deck_read();
	is(ref $read->{'receivers'} eq 'ARRAY' ? scalar @{ $read->{'receivers'} } : -1, 1,
		'the deck read lists the two-way receiver');
	is($read->{'receivers'}[0]{'name'}, 'two_way_denon', 'by its stored name');
	ok($read->{'receivers'}[0]{'ok'}, 'with its read-back ok');
	is($read->{'receivers'}[0]{'state'}{'input'}, 'TV', 'carrying its current input');
	is($read->{'receivers'}[0]{'state'}{'volume'}, 35, 'and current volume');
	is(scalar @{ JawnOS::Stage::Decks::stage_receiver_states('Living Room') }, 1,
		'room narrowing finds it');
	is(scalar @{ JawnOS::Stage::Decks::stage_receiver_states('Kitchen') }, 0,
		'and another room has no receiver');
	JawnOS::Stage::Devices::stage_device_delete({ name => 'Two Way Denon' });
}

# ---------------------------------------------------------------- the state route
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_stage.pm';

{
	package FakeStageStateC;
	sub new { my ($class, $params) = @_; return bless { params => { %{ $params || {} } }, json => undef }, $class; }
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
	sub render { my ($self, %args) = @_; $self->{'json'} = $args{'json'}; return $self; }
}
package main;

my $c = FakeStageStateC->new({});
Manager::action_53127($c);
my $state = $c->{'json'};
ok($state->{'ok'}, 'the state route answers ok');
is($state->{'machine'}, 'stage-deck-test-machine', 'and names this machine');
ok(ref $state->{'rooms'} eq 'ARRAY', 'rooms are listed');
ok(ref $state->{'devices'} eq 'ARRAY', 'devices are listed');
is(scalar @{ $state->{'devices'} }, 4, 'the stored devices are in the state');
ok(ref $state->{'scenes'} eq 'ARRAY', 'scenes are listed');
ok(ref $state->{'modes'} eq 'ARRAY', 'modes are listed');
ok(ref $state->{'shows'} eq 'ARRAY', 'shows are listed');
ok(ref $state->{'runs'} eq 'HASH', 'runs use the cross-machine view');
ok(ref $state->{'decks'} eq 'HASH' && $state->{'decks'}{'ok'}, 'the decks are carried');
is($state->{'decks'}{'lights'}{'count'}, 3, 'with the lights deck read');
is($state->{'decks'}{'cue'}{'count'}, 1, 'and the cue deck read');

# ---------------------------------------------------------------- route and source wiring
{
	my $routes = do { local $/; open my $fh, '<:encoding(UTF-8)', 'lib/JawnOS/Routes/manager_stage.pm' or die $!; <$fh> };
	like($routes, qr{53127.*'/manager/stage/state'}, 'the state route row is 53127');
	my $controller = do { local $/; open my $fh, '<:encoding(UTF-8)', 'lib/JawnOS/Controller/manager_stage.pm' or die $!; <$fh> };
	like($controller, qr/sub action_53127[\s\S]*stage_deck_read/, 'the controller carries the state action');
}

done_testing();
