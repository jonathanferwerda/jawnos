# tests-for: perl/Music/09_remote_control.pl lib/JawnOS/Controller/voice_music_extra.pm lib/JawnOS/Routes/voice_music_extra.pm perl/gb/13_voice_actions_media.pl public/js/music.js perl/help/topics_apps.pl
# covers:    The Music audio-effects rack is the `music` app's `audio_fx`
#            setting: a JSON array of { name, bypass, values } whose values are
#            the Studio contract's 0..100 sliders or dropdown indexes. The
#            Guide reads it through music/effects and changes it through
#            music/effect (a confirmed write); a controller uses the same
#            helpers over GET /music/remote_effects and POST /music/remote_effect.
#            Every write saves the setting and sends musicSettingApply so the
#            open Music window applies it at once.

use strict;
use warnings;
use utf8;
no warnings 'once', 'redefine';

use FindBin;
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);

my $root = "$FindBin::Bin/..";
my $remote    = read_file("$root/perl/Music/09_remote_control.pl");
my $routes    = read_file("$root/lib/JawnOS/Routes/voice_music_extra.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/voice_music_extra.pm");
my $actions   = read_file("$root/perl/gb/13_voice_actions_media.pl");
my $music     = read_file("$root/public/js/music.js");
my $help      = read_file("$root/perl/help/topics_apps.pl");

# ---------------------------------------------------------------- the surfaces
for my $route (qw(/music/remote_effects /music/remote_effect)) {
	like($remote, qr{\Q$route\E}, "the remote control route $route is registered");
}
like($remote, qr/musicSettingApply', 'audio_fx'/, 'the rack is applied through the setting channel');
like($remote, qr/sub music_audio_fx_read/, 'one reader serves both surfaces');
like($remote, qr/sub music_audio_fx_apply/, 'one writer serves both surfaces');
like($remote, qr/\$mode eq 'add'/, 'the writer can add an effect');
like($remote, qr/\$mode eq 'set'/, 'and set a control');
like($remote, qr/\$mode eq 'bypass'/, 'and bypass or un-bypass it');
like($remote, qr/\$mode eq 'remove'/, 'and remove it');
like($remote, qr/sub music_audio_fx_save[\s\S]*?setting => 'audio_fx'/, 'the writer saves the audio_fx setting');

like($routes, qr{\[99746, 'get', '/manager/music/remote_effects', 'action_99746'\]},
	'the app bridge has a rack read route');
like($routes, qr{\[99747, 'post', '/manager/music/remote_effect', 'action_99747'\]},
	'and a rack write route');
like($controller, qr/sub action_99746/, 'the read action exists');
like($controller, qr/sub action_99747/, 'the write action exists');

# ---------------------------------------------------------------- the Guide
require "$root/perl/gb/03_engines_and_tools.pl";
require "$root/perl/gb/13_voice_actions_media.pl";
require "$root/perl/help.pl";

my ($read) = grep { ($_->{'app'} // '') eq 'music' && ($_->{'do'} // '') eq 'effects' } @gb::app_actions;
ok($read, 'the Guide has a music/effects read');
is($read->{'kind'}, 'read', 'it is a read');
is($read->{'method'}, 'get', 'it reads with GET');
is($read->{'route'}, '/manager/music/remote_effects', 'it reaches the rack read route');
like($read->{'desc'} // '', qr/catalogue/i, 'its description names the catalogue');

my ($write) = grep { ($_->{'app'} // '') eq 'music' && ($_->{'do'} // '') eq 'effect' } @gb::app_actions;
ok($write, 'the Guide has a music/effect write');
is($write->{'kind'}, 'write', 'it is a write');
is($write->{'method'}, 'post', 'it posts');
is($write->{'route'}, '/manager/music/remote_effect', 'it reaches the rack write route');
ok(defined $write->{'confirm'} && length $write->{'confirm'}, 'the write waits for a confirmation');
like($write->{'confirm'}, qr/Confirm/i, 'and asks the person to confirm');
ok($write->{'required'}{'mode'}, 'it requires a mode');
for my $param (qw(mode name index control value bypass)) {
	ok(exists $write->{'params'}{$param}, "the write declares $param");
}
is(help::app_action_find('music', 'effects'), $read, 'the app-action lookup finds the read');
is(help::app_action_find('music', 'effect'), $write, 'and the write');
my $caps = help::capability_contract('music');
my @names = map { $_->{'name'} } @{ $caps->{'capabilities'} };
ok(scalar(grep { $_ eq 'music/effect' } @names), 'the capability contract lists music/effect as a confirmed write');

# ---------------------------------------------------------------- the helpers
package FakeMusicApp;
sub new { bless {}, shift }
sub routes { return bless {}, 'FakeMusicRoutes' }
package FakeMusicRoutes;
sub get { return 1 }
sub post { return 1 }
package main;
{
	no warnings 'redefine';
	local *Manager::app = sub { return FakeMusicApp->new };
	require "$root/perl/Music/09_remote_control.pl";
}

$gb::studio = {
	effects => {
		reverb => { label => 'Reverb', controls => [
			{ control => 'mix', label => 'Mix' },
			{ control => 'model', label => 'Model', options => [ qw(Room Spring Plate Hall Cave) ] },
		] },
		flanger => { label => 'Flanger', controls => [
			{ control => 'rate', label => 'Rate' },
		] },
		stereowidener => { label => 'Stereo Widener', controls => [
			{ control => 'width', label => 'Width' },
		] },
	},
	palette => [ qw(reverb flanger stereowidener) ],
};

my $current = encode_json([ { name => 'reverb', bypass => 0, values => { mix => 40 } } ]);
my (@writes, @sent);
local *subs::setting_grabber = sub { return $current };
local *subs::setting_setter = sub {
	my ($req) = @_;
	push @writes, { %{ $req || {} } };
	$current = $req->{'value'} if ($req->{'setting'} // '') eq 'audio_fx';
	return 1;
};
local *Websocket::send = sub { push @sent, [ @_ ] };
local *Websocket::console_command = sub { return 'cmd(' . join(',', @_) . ')' };

my $readback = Manager::music_audio_fx_read();
is($readback->{'ok'}, 1, 'the rack reads');
is(scalar @{ $readback->{'rack'} }, 1, 'the stored effect is returned');
is($readback->{'rack'}[0]{'name'}, 'reverb', 'with its name');
is($readback->{'rack'}[0]{'values'}{'mix'}, 40, 'and its 0..100 value untouched');
ok(!exists $readback->{'effects'}{'stereowidener'}, 'the browser-only widener is not offered for an engine rack');
ok((grep { $_ eq 'reverb' } @{ $readback->{'palette'} }), 'the palette names the effects that can be added');
is($readback->{'effects'}{'reverb'}{'controls'}[1]{'options'}[1], 'Spring', 'a dropdown carries its options');

# add by label
{
	@writes = (); @sent = ();
	my $r = Manager::music_audio_fx_apply({ mode => 'add', name => 'Flanger' });
	ok($r->{'ok'}, 'an effect can be added by its label');
	is($r->{'rack'}[1]{'name'}, 'flanger', 'the wire name is stored');
	is($r->{'rack'}[1]{'bypass'}, 0, 'it starts un-bypassed');
	is(scalar @writes, 1, 'the rack is written once');
	is($writes[0]{'app'}, 'music', 'to the music app');
	is($writes[0]{'setting'}, 'audio_fx', 'as the audio_fx setting');
	is(scalar @sent, 1, 'the open window is told once');
	like($sent[0][1]{'console'}, qr/^cmd\(musicSettingApply,audio_fx,/, 'through the setting-apply instruction');
}
# a browser-only effect is refused
{
	my $r = Manager::music_audio_fx_apply({ mode => 'add', name => 'stereowidener' });
	ok(!$r->{'ok'}, 'the browser-only widener cannot be added');
	like($r->{'error'}, qr/audio effects/i, 'and the answer says why');
}
# set clamps a slider to 0..100
{
	my $r = Manager::music_audio_fx_apply({ mode => 'set', name => 'reverb', control => 'Mix', value => '250' });
	ok($r->{'ok'}, 'a control can be set by its label');
	is($r->{'value'}, 100, 'a slider is clamped to 100');
	is($r->{'rack'}[0]{'values'}{'mix'}, 100, 'and stored clamped');
	is($r->{'control'}, 'mix', 'the wire control name is stored');
}
# set clamps a dropdown to its option range
{
	my $r = Manager::music_audio_fx_apply({ mode => 'set', index => 1, control => 'model', value => '99' });
	ok($r->{'ok'}, 'a dropdown can be set by the card index');
	is($r->{'value'}, 4, 'its value is an option index, clamped to the last option');
}
# an unknown control is refused
{
	my $r = Manager::music_audio_fx_apply({ mode => 'set', name => 'reverb', control => 'nope', value => 10 });
	ok(!$r->{'ok'}, 'an effect refuses a control it does not have');
}
# bypass toggles and then un-bypasses
{
	my $r = Manager::music_audio_fx_apply({ mode => 'bypass', name => 'reverb' });
	ok($r->{'ok'}, 'bypass runs');
	is($r->{'bypass'}, 1, 'the first press bypasses');
	$current = $r->{'audio_fx'};
	$r = Manager::music_audio_fx_apply({ mode => 'bypass', name => 'reverb' });
	is($r->{'bypass'}, 0, 'the second press plays it again');
	$current = $r->{'audio_fx'};
	$r = Manager::music_audio_fx_apply({ mode => 'bypass', name => 'reverb', bypass => '1' });
	is($r->{'bypass'}, 1, 'an explicit bypass value is honoured');
}
# remove by 1-based index
{
	my $r = Manager::music_audio_fx_apply({ mode => 'remove', index => 2 });
	ok($r->{'ok'}, 'an effect can be removed');
	is($r->{'name'}, 'flanger', 'the removed effect is named');
	is(scalar @{ $r->{'rack'} }, 1, 'and the rack shrinks');
}
# a missing operation is refused
{
	my $r = Manager::music_audio_fx_apply({ mode => 'dance' });
	ok(!$r->{'ok'}, 'an unknown mode is refused');
	like($r->{'error'}, qr/add, set, bypass or remove/, 'and names the four operations');
}

# ---------------------------------------------------------------- the controller actions
require "$root/lib/JawnOS/Controller/voice_music_extra.pm";

package FakeMusicCtl;
sub new { my ($class, $params) = @_; bless { params => $params || {}, rendered => undef }, $class }
sub param { my ($self, $key) = @_; return $self->{'params'}{$key}; }
sub render { my ($self, @args) = @_; my %args = @args; $self->{'rendered'} = $args{'json'}; return 1; }
package main;

{
	$current = encode_json([ { name => 'reverb', bypass => 0, values => { mix => 40 } } ]);
	my $c = FakeMusicCtl->new({});
	Manager::action_99746($c);
	is($c->{'rendered'}{'ok'}, 1, 'the controller read answers JSON');
	is($c->{'rendered'}{'rack'}[0]{'name'}, 'reverb', 'with the rack');

	my $w = FakeMusicCtl->new({ mode => 'add', name => 'flanger' });
	Manager::action_99747($w);
	is($w->{'rendered'}{'ok'}, 1, 'the controller write runs');
	is($w->{'rendered'}{'rack'}[1]{'name'}, 'flanger', 'and returns the changed rack');
}

# ---------------------------------------------------------------- the window applies it
like($music, qr/if \(setting == 'audio_fx'\)/, 'the Music window handles the pushed rack');
like($music, qr/music_audio_fx = Array\.isArray\(fx\)/, 'it replaces its own rack');
like($music, qr/musicAudioFxPaint\(\);[\s\S]{0,200}?musicVideoMseAudioFx\(\)/, 'repaints the cards and re-sends the engine rack');
like($music, qr/jawnosT\('Play or bypass this effect'\)/, 'the bypass control carries one hint');
like($music, qr/jawnosT\('Set this effect control'\)/, 'the effect control carries one');
like($music, qr/jawnosT\('Remove this effect from the rack'\)/, 'and the remove button carries one');

# ---------------------------------------------------------------- the help topic
like($help, qr/'Play or bypass this effect', 'Set this effect control', 'Remove this effect from the rack'/,
	'the help topic lists the rack controls');
like($help, qr/The Guide and a controller can read the same rack/, 'the Music help names the Guide and controller');
like($help, qr/add an effect, set one of its controls, bypass or un-bypass it, or remove it/,
	'and names every operation');

done_testing();
