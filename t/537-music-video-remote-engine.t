# tests-for: perl/Music/03_remote_video.pl perl/Music/04_music_websockets.pl
#            templates/apps/music/audio.html.ep templates/apps/music/music.html.ep
#            public/js/music.js perl/help/topics_apps.pl
# covers:    the Music Video section's Remote picture choice: `remote_engine`
#            in the music `video` setting, the helper that reads it, the engine
#            plan's sinks (stream only by default, stream plus the MJPEG
#            broadcast sink when the engine is chosen), and the source route's
#            engine relay with the pump as its fallback. The Perl half loads the
#            real files with a stubbed setting and a fake route table; the
#            template and JavaScript half is pinned by its on-screen contract.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Cwd qw(abs_path);
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json);

my $root = abs_path("$FindBin::Bin/..");

# --- the setting the two files read -----------------------------------------
# `music_video_engine_remote` asks subs::setting_grabber for the Music `video`
# setting; the table below sets the JSON it returns.
package subs;
our $video_json;
our $live_manager;
our $secure_port;
sub setting_grabber { return $video_json }
sub random_string_creator { return 'remote-engine-test' }
sub media_path_allowed { return 1 }
sub rightNow { return int(time * 1000) }
sub peer_live_manager { return $live_manager }
sub peer_secure_url {
	my ($rm, $url) = @_;
	return ($url, 0, undef) unless defined $secure_port && length $secure_port;
	# Model the resolver: it answers with the listener port it proved, which is
	# not the row's ws_port. A dialling caller must use this URL.
	my $secure = $url;
	$secure =~ s{^(wss?://[^/:]+)(?::\d+)?}{$1 . ':' . $secure_port}e;
	return ($secure, 1, $secure_port);
}

package main;

# --- load the real source files ---------------------------------------------
# Both files register routes, so the fake route table exists before either one
# is compiled.
{
	package RemoteEngineFakeRoutes;
	sub new { my ($class, $app) = @_; return bless { app => $app }, $class }
	sub websocket {
		my ($self, $path, $cb) = @_;
		$self->{app}{routes}{$path} = $cb;
		return $self;
	}
	sub get  { my $self = shift; return $self->websocket(@_) }
	sub post { my $self = shift; return $self->websocket(@_) }
}
{
	package RemoteEngineFakeApp;
	sub new { return bless { routes => {} }, shift }
	sub routes { return RemoteEngineFakeRoutes->new(shift) }
}

my $app = RemoteEngineFakeApp->new;
*Manager::app = sub { $app };

my $loaded_remote = do "$root/perl/Music/03_remote_video.pl";
is($@, '', 'the remote-video file compiles');
ok($loaded_remote, 'the remote-video file loads');

my $loaded_ws = do "$root/perl/Music/04_music_websockets.pl";
is($@, '', 'the music websocket file compiles');
ok($loaded_ws, 'the music websocket file loads');
ok($app->{'routes'}{'/manager/music/video'}, 'the Music video source route is registered');

# --- table: what the setting means ------------------------------------------
my @setting_cases = (
	[ 'no setting at all',              undef,                       0 ],
	[ 'an empty object',                '{}',                        0 ],
	[ 'remote_engine 0',                '{"remote_engine":0}',       0 ],
	[ 'remote_engine false',            '{"remote_engine":false}',   0 ],
	[ 'remote_engine 1',                '{"remote_engine":1}',       1 ],
	[ 'remote_engine true',             '{"remote_engine":true}',    1 ],
	[ 'remote_engine "on"',             '{"remote_engine":"on"}',    1 ],
	[ 'other video settings only',      '{"quality":"1080p"}',       0 ],
	[ 'malformed JSON',                 '{not json',                 0 ],
	[ 'a JSON array',                   '[]',                        0 ],
	[ 'JSON null',                      'null',                      0 ],
);

for my $case (@setting_cases) {
	my ($name, $json, $want) = @$case;
	$subs::video_json = $json;
	is(Manager::music_video_engine_remote(), $want, "setting: $name");
}

# --- table: the source URI dials the stable route ---------------------------
# `ip` is one last-confirmed address and can be observed flipping between a
# peer's LAN and tailnet. The source must dial the route peer_live_manager
# chooses (the stored manager/name), not the raw ip; the regression row is the
# first one, where the old code dialled the flapping tailnet literal.
$Manager::music_config = { ws_port => 45546 };
my @uri_cases = (
	[ 'a flapping ip still dials the manager host',
		{ ip => '100.64.0.1', manager => 'https://192.168.1.147:45545', fqdn => 'table.example', ws_port => 45546 },
		'https://192.168.1.147:45545',
		'wss://192.168.1.147:45546/manager/music/video' ],
	[ 'the manager name is used when it is the live route',
		{ ip => '192.168.1.147', manager => 'https://table.example:45545', fqdn => 'table.example', ws_port => 45546 },
		'https://table.example:45545',
		'wss://table.example:45546/manager/music/video' ],
	[ 'a row with no manager falls back to its ip',
		{ ip => '10.0.0.9', ws_port => 45546 },
		'',
		'wss://10.0.0.9:45546/manager/music/video' ],
	[ 'the resolver port wins over a stale ws_port',
		{ ip => '100.64.0.1', manager => 'https://100.64.0.1:45545', fqdn => 'table.example', ws_port => 45546, connection => 'active' },
		'https://100.64.0.1:45545',
		'wss://100.64.0.1:45551/manager/music/video',
		45551 ],
);
for my $case (@uri_cases) {
	my ($name, $row, $live, $want, $resolver_port) = @$case;
	$subs::live_manager = $live;
	$subs::secure_port = $resolver_port;
	my ($uri) = Manager::music_video_source_uri($row);
	is($uri, $want, "uri: $name");
}
$subs::live_manager = '';
$subs::secure_port = undef;

# --- table: the engine plan's sinks -----------------------------------------
# The default plan is the stream sink the Music MSE route has always planned.
# Choosing the engine adds the MJPEG broadcast sink the peer receiver reads; it
# must never replace the local stream.
my @plan_cases = (
	[ 'default plan',  '{}',                   [qw(stream)],            'pump' ],
	[ 'engine plan',   '{"remote_engine":1}', [qw(stream broadcast)],  'engine' ],
);

for my $case (@plan_cases) {
	my ($name, $json, $want_kinds, $choice) = @$case;
	$subs::video_json = $json;
	my $sinks = Manager::music_video_plan_sinks();
	is(ref $sinks, 'ARRAY', "$name: the plan is a sink list");
	is_deeply([ map { $_->{'kind'} } @$sinks ], $want_kinds, "$name: the sink kinds");
	my ($stream) = grep { $_->{'kind'} eq 'stream' } @$sinks;
	is($stream->{'format'}, 'fmp4', "$name: the local stream is fMP4");
	is($stream->{'port'}, 0, "$name: the local stream asks for a port");
	if ($choice eq 'engine') {
		my ($broadcast) = grep { $_->{'kind'} eq 'broadcast' } @$sinks;
		is($broadcast->{'format'}, 'mjpeg', "$name: the peer sink is MJPEG");
		is($broadcast->{'port'}, 0, "$name: the peer sink asks for a port");
		is($broadcast->{'profile'}, 'high', "$name: the broadcast starts at the default tier");
		is($broadcast->{'quality'}, 5, "$name: the default q is 5");
		is($broadcast->{'height'}, 720, "$name: the default height cap is 720");
	}
}

# --- table: a re-plan starts at the current tier ----------------------------
# The manager remembers the tier the ladder last applied; a seek or a fresh
# MSE route plans the broadcast at that tier, not back at High.
$subs::video_json = '{"remote_engine":1}';
$Manager::music_video_quality_current = 2;
my $lowered = Manager::music_video_plan_sinks();
my ($lowered_broadcast) = grep { $_->{'kind'} eq 'broadcast' } @$lowered;
is($lowered_broadcast->{'profile'}, 'low', 'a re-plan carries the current tier name');
is($lowered_broadcast->{'quality'}, 12, 'a re-plan carries the current q');
is($lowered_broadcast->{'height'}, 480, 'a re-plan carries the current height cap');
$Manager::music_video_quality_current = 0;

# --- table: the source route's producer contract ----------------------------
# These are the decisions the route makes for a playing video: read the choice
# once, prefer the engine's broadcast sink, dial only a Music run, forward the
# frames the receiver already understands, stop the pump before the relay
# sends, and fall back to the pump when the engine is absent.
my $ws = read_file("$root/perl/Music/04_music_websockets.pl");
my $remote = read_file("$root/perl/Music/03_remote_video.pl");

my @route_contract = (
	[ 'the source reads the choice once, at connect',
		qr/my \$engine_wanted = \(defined &music_video_engine_remote && &music_video_engine_remote\(\)\) \? 1 : 0;/ ],
	[ 'the hello takes the engine branch before the pump',
		qr/if \(\$engine_wanted\) \{\s*my \$time = \$d->\{'time'\};.*?\$relay_ensure->\(\);\s*\}\s*else \{ &music_video_pump_sync/s ],
	[ 'the relay polls the engine broadcast port',
		qr/studio_video_broadcast_port\(\$status\)/ ],
	[ 'the relay only takes a Music run, not a Studio broadcast',
		qr/studio_video_has_stream_sink\(\$status\)/ ],
	[ 'the relay forwards the frames the peer receiver draws',
		qr/music_video_program_forward\(\$st, \$frame\)/ ],
	[ 'the pump stops when the engine relay opens',
		qr/\$st->\{'engine_relay'\} = \$stream;.*?music_video_pump_stop\(\$st\);/s ],
	[ 'the fallback is the existing pump',
		qr/\$relay_fallback = sub \{.*?music_video_pump_sync\(/s ],
	[ 'a pause stops forwarding without stopping the engine',
		qr/\$st->\{'engine_paused'\}/ ],
	[ 'a closed relay asks for the new sink before the pump',
		qr/\$stream->on\(close => sub \{.*?music_video_engine_relay_stop\(\$st\);.*?\$relay_ensure->\(\);/s ],
);

for my $case (@route_contract) {
	my ($name, $pattern) = @$case;
	like($ws, $pattern, $name);
}

# --- table: the in-place seek -----------------------------------------------
# A seek on a running Music run must not stop and rebuild the engine. The
# helper seeks the worker in place and keeps this route's relay (the sink keeps
# its loopback client and drops only its encoder); it announces the new start
# before the seek so the browser resets MSE first. Only an absent relay re-dials
# the remembered port, and the full rebuild stays the last fallback.
my ($in_place) = $ws =~ /my \$seek_in_place = sub \{(.*?)\n\t\};/s;
ok(defined $in_place, 'the route has an in-place seek helper');
$in_place = '' unless defined $in_place;

my @seek_contract = (
	[ 'a seek tries the in-place path before the rebuild',
		qr/\$seek_in_place->\(\$t\) or \$begin->\(\$t\);/, $ws ],
	[ 'in-place needs a run this route started and a remembered port',
		qr/\$st->\{'started'\} && !\$st->\{'closed'\} && \$st->\{'port'\}/, $in_place ],
	[ 'in-place keeps the live relay, not just the loopback',
		qr/my \$kept = \$st->\{'stream'\} \? 1 : 0;/, $in_place ],
	[ 'in-place records the new start for the reply',
		qr/\$st->\{'time'\} = \$time;/, $in_place ],
	[ 'in-place announces the new start before seeking',
		qr/\$announce_stream->\(\$opts\) if \$kept;.*?video_engine_seek/s, $in_place ],
	[ 'in-place seeks the running worker',
		qr/video_engine_seek\(int\(\$time \* 48000\), 48000\)/, $in_place ],
	[ 'in-place re-dials only when the relay is absent',
		qr/\$open_stream->\(\$gen, \$st->\{'port'\}, 1\) unless \$kept;/, $in_place ],
	[ 'the relay remembers the bound port',
		qr/\$st->\{'port'\} = \$port;/, $ws ],
	[ 'the relay announces only when asked',
		qr/\$announce_stream->\(\) if \$announce;/, $ws ],
	[ 'the announce frame carries the new start',
		qr/my \$announce_stream = sub \{.*?start  => 0 \+ \$st->\{'time'\},/s, $ws ],
);

for my $case (@seek_contract) {
	my ($name, $pattern, $text) = @$case;
	like($text, $pattern, $name);
}

unlike($in_place, qr/\$close_stream->\(\);/, 'in-place does not close the relay');
unlike($in_place, qr/video_engine_status/, 'in-place does not poll status');
unlike($in_place, qr/video_engine_stop/, 'in-place never stops the engine');
unlike($in_place, qr/video_engine_plan/, 'in-place never replans the program');
unlike($in_place, qr/video_engine_start/, 'in-place never restarts the worker');
like($ws, qr/\$stop_engine->\(\);/, 'the full rebuild path still stops the engine');

like($remote, qr/sub music_video_engine_relay_stop.*?\$st->\{'engine_gen'\}/s,
	'the relay stop helper moves the generation so a late dial cannot reopen it');
like($remote, qr/sub music_video_source_close.*?music_video_engine_relay_stop\(\$st\);/s,
	'the source close stops the engine relay beside the pump');

# --- table: the on-screen contract ------------------------------------------
my $audio = read_file("$root/templates/apps/music/audio.html.ep");
my $music = read_file("$root/templates/apps/music/music.html.ep");
my $js = read_file("$root/public/js/music.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

my @ui_contract = (
	[ $audio, qr/id="music_video_remote_engine"/,                  'the drawer has the Remote picture select' ],
	[ $audio, qr/value="pump".*?Compatible picture/s,               'pump is the compatible choice' ],
	[ $audio, qr/value="engine".*?Engine picture/s,                 'engine is the engine choice' ],
	[ $music, qr/remote_engine="<%= \$video->\{'remote_engine'\} \? 1 : 0 %>"/, 'the Music page carries the saved choice' ],
	[ $js,    qr/remote_engine: 0/,                                 'the player state defaults to the pump' ],
	[ $js,    qr/v\.remote_engine/,                                 'the setting is read back' ],
	[ $js,    qr/remote_engine: music_video\.remote_engine \? 1 : 0/, 'the choice is saved as 1 or 0' ],
	[ $js,    qr/musicPick\('#music_video_remote_engine'\)\.val/,          'the control is painted from the state' ],
	[ $js,    qr/on\('change', '#music_video_remote_engine'/,       'a change restarts the remote producer' ],
	[ $help,  qr/Remote picture choice/,                            'the help topic names the choice' ],
);

for my $case (@ui_contract) {
	my ($text, $pattern, $name) = @$case;
	like($text, $pattern, $name);
}

# The t/11 auditor checks that every listed control still exists on screen, so
# the new one belongs in the Music topic's inventory.
like($help, qr/'Remote picture'/, 'the Music help inventory lists the new control');

done_testing();
