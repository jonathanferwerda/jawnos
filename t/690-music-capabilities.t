# tests-for: lib/JawnOS/Controller/voice_music_extra.pm lib/JawnOS/Routes/voice_music_extra.pm perl/gb/13_voice_actions_media.pl perl/gb/app_actions.jawncode public/js/music.js perl/help/topics_apps.pl
# covers:    The three Music capabilities a spoken turn can now use. The app
#            action rows declare the theatre, the video enhancement and the
#            equalizer; the routes reach controller actions that validate their
#            slots and write through the Music window's own setting path. The
#            theatre refuses while this window controls another machine; the
#            video request merges the keys it names into the current `video`
#            setting so quality and frame rate survive; the equalizer expands a
#            preset to its ten bands and adds a band's gain, marking the result
#            custom. The jawncode source and the browser's musicTheatreSet are
#            checked too.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON ();
use JawnOSTest;

require './perl/gb/13_voice_actions_media.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require 'JawnOS/Controller/voice_music_extra.pm';

&subs::preload($_) for qw(setting_grabber setting_setter);

package MusicCapabilityTestController;
sub new {
	my ($class, %params) = @_;
	return bless { params => \%params, rendered => undef }, $class;
}
sub param {
	my ($self, $name) = @_;
	return $self->{'params'}{$name};
}
sub render {
	my ($self, %arg) = @_;
	$self->{'rendered'} = $arg{'json'};
	return $self;
}

package main;

my %row;
for my $r ( @gb::app_actions_fallback ) {
	next unless ref $r eq 'HASH';
	$row{ ($r->{'app'} // '') . '/' . ($r->{'do'} // '') } = $r;
}

# ---- the app-action rows declare the capabilities ------------------------
for my $key (qw(music/theatre music/video_enhance music/equalizer)) {
	ok($row{$key}, "$key is declared as an app action");
}
is($row{'music/theatre'}{'route'}, '/manager/music/theatre', 'the theatre writes its own route');
is_deeply([ sort keys %{ $row{'music/theatre'}{'params'} || {} } ], ['value'],
	'the theatre takes one value slot');
ok($row{'music/theatre'}{'required'}{'value'}, 'the value is required');
like($row{'music/theatre'}{'params'}{'value'} // '', qr/on.*off/i,
	'and its description names on and off');

is($row{'music/video_enhance'}{'route'}, '/manager/music/video_enhance', 'the video enhancement has its route');
is_deeply([ sort keys %{ $row{'music/video_enhance'}{'params'} || {} } ], [qw(preset quality)],
	'it takes a preset and a quality slot');
like($row{'music/video_enhance'}{'params'}{'preset'} // '', qr/off.*clean.*hd.*cinema/i,
	'and names the presets');
like($row{'music/video_enhance'}{'params'}{'quality'} // '', qr/720p.*1080p.*2160p.*4320p/i,
	'and the qualities');

is($row{'music/equalizer'}{'route'}, '/manager/music/equalizer', 'the equalizer has its route');
is_deeply([ sort keys %{ $row{'music/equalizer'}{'params'} || {} } ], [qw(band gain preset)],
	'it takes a preset, a band and a gain');
like($row{'music/equalizer'}{'params'}{'preset'} // '', qr/flat.*rock.*pop.*jazz.*classical.*vocal.*bass/i,
	'and names the presets');
like($row{'music/equalizer'}{'params'}{'band'} // '', qr/31.*16000/, 'the band range is stated');
like($row{'music/equalizer'}{'params'}{'gain'} // '', qr/-12.*\+?12/, 'the gain range is stated');

# ---- the jawncode source carries the same capabilities -------------------
{
	my $source = read_file('perl/gb/app_actions.jawncode');
	for my $name (qw(music_theatre music_video_enhance music_equalizer)) {
		like($source, qr/\(define-capability \($name\)/, "$name is in the checked-in source");
	}
	like($source, qr/\(preset string[\s\S]*?\(quality string/, 'the video slots are in the source');
}

# ---- the routes reach the controller actions -----------------------------
{
	require 'JawnOS/Routes.pm';
	my %routes = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
	is($routes{'post /manager/music/theatre'}, 'action_99748', 'the theatre route names its action');
	is($routes{'post /manager/music/video_enhance'}, 'action_99749', 'the video route names its action');
	is($routes{'post /manager/music/equalizer'}, 'action_99760', 'the equalizer route names its action');
	for my $action (qw(action_99748 action_99749 action_99760)) {
		ok(defined &{"main::Manager::$action"}, "$action exists");
	}
}

# ---- the controller's behaviour -----------------------------------------
my %settings;
my @writes;
my @sent;
{
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $settings{ ($q->{'setting'} // '') };
	};
	local *Manager::music_remote_setting_write = sub {
		my ($setting, $value) = @_;
		push @writes, { setting => $setting, value => $value };
		return 1;
	};
	local *Websocket::send = sub { push @sent, [ @_ ]; };
	local *Websocket::console_command = sub {
		my ($cmd, @args) = @_;
		return { cmd => $cmd, args => \@args };
	};

	# -- theatre
	$settings{'remote_target'} = '';
	@sent = ();
	my $tc = MusicCapabilityTestController->new(value => 'on');
	Manager::action_99748($tc);
	is($tc->{'rendered'}{'ok'}, 1, 'the theatre turns on');
	is($tc->{'rendered'}{'value'}, 'on', 'and the answer says on');
	is(scalar @sent, 1, 'the player is told once');
	is($sent[0][1]{'console'}{'cmd'}, 'musicTheatre', 'through the theatre console command');
	is($sent[0][1]{'console'}{'args'}[0], 1, 'with on');

	@sent = ();
	$tc = MusicCapabilityTestController->new(value => 'off');
	Manager::action_99748($tc);
	is($tc->{'rendered'}{'ok'}, 1, 'the theatre turns off');
	is($sent[0][1]{'console'}{'args'}[0], 0, 'with off');

	$settings{'remote_target'} = 'peer-uuid';
	@sent = ();
	$tc = MusicCapabilityTestController->new(value => 'on');
	Manager::action_99748($tc);
	is($tc->{'rendered'}{'ok'}, 0, 'the theatre refuses while another machine is controlled');
	like($tc->{'rendered'}{'error'} // '', qr/another machine/i, 'and says why');
	is(scalar @sent, 0, 'and nothing reaches a player');

	$settings{'remote_target'} = 'local';
	@sent = ();
	$tc = MusicCapabilityTestController->new(value => 'on');
	Manager::action_99748($tc);
	is($tc->{'rendered'}{'ok'}, 1, 'the local chip is not another machine');

	$tc = MusicCapabilityTestController->new(value => 'maybe');
	Manager::action_99748($tc);
	is($tc->{'rendered'}{'ok'}, 0, 'an unknown value is refused');

	# -- video enhancement merges into the saved setting
	$settings{'video'} = '{"preset":"cinema","quality":"2160p","fps":30,"sharpen":40,"local_engine":"engine"}';
	@writes = ();
	my $vc = MusicCapabilityTestController->new(preset => 'hd');
	Manager::action_99749($vc);
	is($vc->{'rendered'}{'ok'}, 1, 'a preset alone is accepted');
	is(scalar @writes, 1, 'the setting is written once');
	is($writes[0]{'setting'}, 'video', 'as the video setting');
	my $video = Mojo::JSON::decode_json($writes[0]{'value'});
	is($video->{'preset'}, 'hd', 'the preset changed');
	is($video->{'quality'}, '2160p', 'the quality was kept');
	is($video->{'fps'}, 30, 'the frame rate was kept');
	is($video->{'sharpen'}, 40, 'the sharpness was kept');
	is($video->{'local_engine'}, 'engine', 'and every other key was kept');

	@writes = ();
	$vc = MusicCapabilityTestController->new(quality => '1080p');
	Manager::action_99749($vc);
	$video = Mojo::JSON::decode_json($writes[0]{'value'});
	is($video->{'quality'}, '1080p', 'a quality alone changes the quality');
	is($video->{'preset'}, 'cinema', 'and keeps the preset');

	for my $bad ({ preset => 'wild' }, { quality => '480p' }, {}) {
		@writes = ();
		my $bc = MusicCapabilityTestController->new(%{ $bad });
		Manager::action_99749($bc);
		is($bc->{'rendered'}{'ok'}, 0, 'a bad video request is refused (' . join(',', sort keys %{ $bad }) . ')');
		is(scalar @writes, 0, 'and nothing is written');
	}

	# -- equalizer presets and bands
	$settings{'equalizer'} = '{"bands":[0,0,0,0,0,0,0,0,0,0],"bass":0,"preset":"flat"}';
	@writes = ();
	my $ec = MusicCapabilityTestController->new(preset => 'rock');
	Manager::action_99760($ec);
	is($ec->{'rendered'}{'ok'}, 1, 'a preset is accepted');
	is($writes[0]{'setting'}, 'equalizer', 'as the equalizer setting');
	my $eq = Mojo::JSON::decode_json($writes[0]{'value'});
	is($eq->{'preset'}, 'rock', 'the preset is saved');
	is_deeply($eq->{'bands'}, [6, 4, 2, -1, -2, -1, 1, 3, 4, 5], 'and expanded to the rock curve');

	$settings{'equalizer'} = '{"bands":[0,0,0,0,0,0,0,0,0,0],"bass":4,"preset":"flat"}';
	@writes = ();
	$ec = MusicCapabilityTestController->new(preset => 'flat');
	Manager::action_99760($ec);
	$eq = Mojo::JSON::decode_json($writes[0]{'value'});
	is($eq->{'bass'}, 0, 'Flat clears the bass boost');

	$settings{'equalizer'} = '{"bands":[0,0,0,0,0,0,0,0,0,0],"bass":0,"preset":"flat"}';
	@writes = ();
	$ec = MusicCapabilityTestController->new(band => '4000', gain => '3');
	Manager::action_99760($ec);
	$eq = Mojo::JSON::decode_json($writes[0]{'value'});
	is($eq->{'bands'}[7], 3, 'a 4 kHz boost adds to the 4000 Hz band');
	is($eq->{'preset'}, 'custom', 'and marks the curve custom');

	@writes = ();
	$ec = MusicCapabilityTestController->new(band => '4000', gain => '20');
	Manager::action_99760($ec);
	$eq = Mojo::JSON::decode_json($writes[0]{'value'});
	is($eq->{'bands'}[7], 12, 'a wild boost is clamped to +12');

	$settings{'equalizer'} = '{"bands":[6,4,2,-1,-2,-1,1,3,4,5],"bass":0,"preset":"rock"}';
	@writes = ();
	$ec = MusicCapabilityTestController->new(band => '4000', gain => '-4');
	Manager::action_99760($ec);
	$eq = Mojo::JSON::decode_json($writes[0]{'value'});
	is($eq->{'bands'}[7], -1, 'a cut starts from the saved curve');
	is($eq->{'preset'}, 'custom', 'and the result is custom');

	for my $bad ( { band => '4000' }, { gain => '3' }, { preset => 'metal' }, { band => '10', gain => '3' }, {} ) {
		@writes = ();
		my $bc = MusicCapabilityTestController->new(%{ $bad });
		Manager::action_99760($bc);
		is($bc->{'rendered'}{'ok'}, 0, 'a bad equalizer request is refused (' . join(',', sort keys %{ $bad }) . ')');
		is(scalar @writes, 0, 'and nothing is written');
	}
}

# ---- the source pieces the console and the browser share -----------------
{
	my $js = read_file('public/js/music.js');
	like($js, qr/function musicTheatreSet\(on\)/, 'the browser exposes musicTheatreSet');
	like($js, qr/next_chapter/, 'the chapter actions reach the next-chapter button');
	like($js, qr/last_chapter/, 'and the previous-chapter button');
	like($js, qr/eq\.preset && music_eq_presets\[eq\.preset\]/,
		'the equalizer expands a preset sent without bands');
	like($js, qr/artist: current_entry \? \(current_entry\.display_artist/,
		'the player sends the artist to its controller');
}

TODO: {
	my %live = map {
		ref $_ eq 'HASH' ? (($_->{'app'} // '') . '/' . ($_->{'do'} // '') => 1) : ()
	} @gb::app_actions;
	ok($live{'music/theatre'}, 'the runtime registry carries music/theatre');
	ok($live{'music/video_enhance'}, 'the runtime registry carries music/video_enhance');
	ok($live{'music/equalizer'}, 'the runtime registry carries music/equalizer');
}

done_testing();
