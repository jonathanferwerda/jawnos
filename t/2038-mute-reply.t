# tests-for: lib/JawnOS/Domain/Say.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_sound.pm lib/JawnOS/Routes/manager_sound.pm public/js/manager/voice_card.js public/js/manager/thejawn_companion.js public/js/manager/websocket/01_message_handler.js templates/manager.html.ep public/css/manager.css desktop/jawnos_desktop/voice.py desktop/jawnos_desktop/widget.py desktop/tests/test_voice.py perl/help/topics_features.pl docs/voice-funnel.md docs/voice-inputs.md
# covers:    Muting a reply that is already speaking: the voice card's and speech
#            bubble's Mute controls call the /manager/say/mute route, which kills
#            the current say_it child, stops browser speech, writes the token the
#            desktop wake listener watches to stop its Piper playback, and lets a
#            wake word while speaking interrupt the reply.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

&subs::preload($_) for qw(say_current_path say_current_mark say_mute);

my $tmp = tempdir(CLEANUP => 1);
local *subs::home = sub {
	my ($path) = @_;
	$path = '' unless defined $path;
	$path =~ s{^~}{$tmp/home};
	return $path;
};
{
	local *JawnOS::Platform::Paths::state_dir = sub { return $tmp };
	local @Websocket::SENT = ();
	no warnings 'redefine';
	local *Websocket::send = sub { push @Websocket::SENT, [@_]; return 1 };

	my $token = &subs::say_current_mark();
	ok(defined $token && length $token, 'say_speak marks the current speech process');
	my $path = &subs::say_current_path();
	ok(-f $path, 'the marker file is written');
	my $rec = eval { decode_json(read_file($path, binmode => ':raw')) };
	is(ref $rec, 'HASH', 'the marker is JSON');
	is($rec->{'pid'}, $$, 'and names the speaking process');
	my $stopped = &subs::say_mute();
	is($stopped, 0, 'muting does not signal the caller itself');
	ok(!-e $path, 'the marker is removed');
	ok(scalar(grep { ($_->[1]{'type'} // '') eq 'speech_stop' } @Websocket::SENT),
		'every page is told to stop browser speech');
	my $mute = "$tmp/voice-mute";
	ok(-f $mute && length read_file($mute), 'the desktop wake listener gets a mute token');
	my $legacy = "$tmp/home/.local/state/jawnos/voice-mute";
	ok(-f $legacy && length read_file($legacy),
		'and the fixed ~/.local/state/jawnos path gets it too for a systemd listener');

	# A dead pid is never killed, and its stale marker is cleaned away.
	write_file($path, encode_json({ pid => 999999, start => '', pgid => 0, token => 'dead' }));
	is(&subs::say_mute(), 0, 'a dead marker does not signal anything');
	ok(!-e $path, 'and is unlinked');
}

{
	local *JawnOS::Platform::Paths::state_dir = sub { return $tmp };
	no warnings 'redefine';
	local *Websocket::send = sub { return 1 };
	my $start = &JawnOS::Platform::Process::start_time($$);
	write_file("$tmp/say-current.json", encode_json({
		pid => $$, start => $start, pgid => 0, token => 'self',
	}));
	is(&subs::say_mute(), 0, 'the current process is refused even with a matching start token');
}

my $root = root();
my $say = read_file("$root/lib/JawnOS/Domain/Say.pm");
like($say, qr/^sub say_mute\b/m, 'Say.pm owns the mute helper');
like($say, qr/speech_stop/, 'it sends a browser speech stop frame');
like($say, qr/voice-mute/, 'and writes the desktop listener mute token');
like($say, qr/~\/\.local\/state\/jawnos/, 'to the fixed legacy path as well as the state dir');
like($say, qr/say-current\.json/, 'it tracks the speaking process');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/say_current_path say_current_mark say_mute/,
	'the speech mute helpers are in the domain loader map');

my $routes = read_file("$root/lib/JawnOS/Routes/manager_sound.pm");
like($routes, qr/\[53063,\s*'post',\s*'\/manager\/say\/mute',\s*'action_53063'\]/,
	'the mute route is registered');
my $sound = read_file("$root/lib/JawnOS/Controller/manager_sound.pm");
like($sound, qr/^sub action_53063\b/m, 'and has its controller action');
like($sound, qr/say_mute\(\)/, 'which calls the speech mute helper');

my $card = read_file("$root/public/js/manager/voice_card.js");
like($card, qr/jawn_voice_card_mute/, 'the voice card carries a Mute button next to Hide');
like($card, qr/function jawnVoiceMute\b/, 'with a shared mute helper');
like($card, qr{/manager/say/mute}, 'that posts to the mute route');

my $companion = js_source('public/js/manager/thejawn_companion.js');
like($companion, qr/thejawn_bubble_mute/, 'the speech bubble wires its Mute button');
like($companion, qr/jawnVoiceMute\(\)/, 'to the same mute helper');
like($companion, qr/typeof jawnVoiceMute === 'function'/, 'and does not silently no-op when the helper is absent');
like($companion, qr/\$\.post\('\/manager\/say\/mute', \{\}\);/, 'posting the mute route itself as the fallback');

my $mgr = read_file("$root/templates/manager.html.ep");
like($mgr, qr/class="thejawn_bubble_mute"/, 'the page speech bubble has a Mute control');
like($mgr, qr/thejawn_bubble_mute[\s\S]*thejawn_bubble_close/, 'next to the close control');

my $css = read_file("$root/public/css/manager.css");
like($css, qr/\.jawn_voice_card_mute/, 'the voice card Mute control is styled');
like($mgr, qr/thejawn_bubble_top \.thejawn_bubble_mute/, 'the bubble Mute control is styled');

my $ws = read_file("$root/public/js/manager/websocket/01_message_handler.js");
like($ws, qr/function jawnosSpeechStop\b/, 'the page can stop the clip and streamed buffers');
like($ws, qr/speech_stop/, 'the speech_stop frame stops browser speech');

my $voice = read_file("$root/desktop/jawnos_desktop/voice.py");
like($voice, qr/^def mute_path\b/m, 'the listener watches a mute token path');
like($voice, qr/def _poll_mute_signal\b/, 'polls the mute signal');
like($voice, qr/def _mute_speech\b/, 'and cancels the speaking reply without dropping the turn');
like($voice, qr/def _request_speech_mute\b/, 'a wake word asks the manager to stop server or page speech');
like($voice, qr{/manager/say/mute}, 'through the mute route');

my $widget = read_file("$root/desktop/jawnos_desktop/widget.py");
like($widget, qr/jawn_bubble_mute/, 'the native speech bubble carries Mute next to close');
like($widget, qr/def _bubble_mute\b/, 'and its handler posts the mute route');
like($widget, qr{/manager/say/mute}, 'to /manager/say/mute');
like($widget, qr/def signal_speech_mute\b/, 'and writes the local voice-mute token directly');
like($widget, qr/"voice-mute"/, 'so the desktop listener stops even if the manager route cannot answer');
like($widget, qr/def _bubble_mute[\s\S]{0,500}signal_speech_mute\(\)/, 'the Mute handler calls it');

my $features = read_file("$root/perl/help/topics_features.pl");
like($features, qr/Mute/, 'the help topic names the Mute control');
my $funnel = read_file("$root/docs/voice-funnel.md");
like($funnel, qr/Mute/, 'the voice funnel doc names the mute control');
my $inputs = read_file("$root/docs/voice-inputs.md");
like($inputs, qr/Mute/, 'the voice inputs doc names the mute control');

done_testing();
