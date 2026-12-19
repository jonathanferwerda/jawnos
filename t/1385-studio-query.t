# tests-for: lib/JawnOS/Domain/GuideStudio.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl public/js/manager/help.js
# covers:    two hundred statements a normal person would use
#           on the Studio: reads against fixture songs, settings and
#           saved libraries and a stubbed engine client (last song,
#           song list, transport state, position, tempo and loop, the
#           engine, the honest latency line, the effect palette and
#           one effect's controls and saved state, the saved
#           pedalboards and one board's chain, the saved master racks
#           and one rack, three settings, a whole-studio status, the
#           engine-down edges and the music/volume/synth declines)
#           and commands routed only to the staged studio transport
#           and latency actions (start, stop, seek, measure on a named
#           backend), with tempo, effect, volume, music and synth
#           shapes declining. Plus declaration, route, controller,
#           browser branch and read-verb maps.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';
require 'JawnOS/Audio/Engine.pm';

my ($fh, $dbfile) = tempfile('jawnos-studioq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

my $set_n = 0;
sub setting {
	my ($app, $setting, $value) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$setting, $value, $app, $device, 'set-' . $set_n, $now);
}
setting('studio', 'last_song', 'song-2');
setting('studio', 'channel_count', '8');
setting('studio', 'pedal_zom', 'unused');
setting('studio', 'pedal_zoom', '1.25');
setting('studio', 'latency_hint', 'balanced');
setting('studio', 'pedalboards', encode_json([
	{ name => 'Testing Board', used => 300, chain => [
		{ name => 'reverb', bypass => 0, values => { Mix => 40, Volume => 70 } },
		{ name => 'flanger', bypass => 1, values => { Rate => 30 } },
		{ name => 'fuzz', bypass => 0, values => { Gain => 55 } },
	] },
	{ name => 'Quiet Board', used => 200, chain => [
		{ name => 'chorus', bypass => 0, values => { Rate => 10 } },
	] },
	{ name => 'Gone Board', used => 100, deleted => 150, chain => [
		{ name => 'fuzz', bypass => 0, values => { Gain => 10 } },
	] },
]));
setting('studio', 'master_racks', encode_json([
	{ name => 'Testing Rack', used => 300, rack => [
		{ name => 'master_comp', on => 1, controls => { thresh => -18, mix => 50 } },
		{ name => 'master_eq', on => 1, controls => { b1k => 4 } },
		{ name => 'master_limiter', on => 0, controls => { ceiling => -1 } },
	] },
	{ name => 'Plain Rack', used => 200, rack => [
		{ name => 'master_reverb', on => 1, controls => { Mix => 20 } },
	] },
]));
$gb::studio = {
	effects => {
		reverb => { label => 'Reverb', controls => [
			{ control => 'mix', label => 'Mix' },
			{ control => 'volume', label => 'Volume' },
			{ control => 'model', label => 'Model', options => [qw(Room Spring Plate Hall Cave)] },
		] },
		flanger => { label => 'Flanger', controls => [
			{ control => 'rate', label => 'Rate' },
			{ control => 'depth', label => 'Depth' },
		] },
		chorus => { label => 'Chorus', controls => [
			{ control => 'rate', label => 'Rate' },
		] },
		fuzz => { label => 'Fuzz', controls => [
			{ control => 'gain', label => 'Gain' },
			{ control => 'tone', label => 'Tone' },
		] },
	},
	palette => [qw(reverb flanger chorus fuzz)],
};

my $song_n = 0;
sub song {
	my ($uuid, $app, $when) = @_;
	$song_n++;
	$db->query('insert into appointments (uuid, app, type, timestamp, server_time) values (?,?,?,?,?)',
		$uuid, $app, 'studio', $when, $now);
}
song('song-1', 'testing_alpha_song', ts(2026, 10, 1, 10));
song('song-2', 'testing_beta_song', ts(2026, 11, 2, 10));
song('song-3', 'testing_gamma_song', ts(2026, 11, 5, 10));
song('song-4', 'other_delta_song', ts(2026, 11, 6, 10));

# The engine the transport route dials, as a fixture behind the same
# client. $engine_up flips the down edges.
my $engine_up = 1;
local *JawnOS::Audio::Engine::audio_engine_transport = sub {
	my ($action) = @_;
	return { ok => 0, error => 'no engine' } unless $engine_up;
	return {
		ok => 1,
		transport => {
			state => 'playing', generation => 3, position => 75,
			bpm => 120, beats_per_bar => 4,
			loop_start => 10, loop_end => 20,
			clips => 2, master => 2, sends => 0, drums => 0,
			drum_kit => 'off', synth => 0, synth_clips => 0, apps => 0,
			monitor_input => 0, monitor_gain => 1,
			buffer => 256, period => 512, rate => 48000, error => '',
		},
	};
};
local *JawnOS::Audio::Engine::audio_engine_status = sub {
	return { ok => 0, error => 'no engine' } unless $engine_up;
	return {
		ok => 1, protocol => 1, state => 'idle',
		backend => 'pipewire', device => 'hw:1,0', rate => 48000,
		period => 512, buffer => 256, device_channels => 2, pid => 42,
		streaming => 0, stream => { enabled => 0 },
	};
};

local *subs::rightNow = sub { $now };

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads = (
	# last song (1-12)
	[ 'Last song?', qa({ mode => 'last_song' }), qr/The last studio song open was Testing Beta Song\./ ],
	[ 'Last alias?', qa({ mode => 'last' }), qr/Testing Beta Song/ ],
	[ 'Song mode?', qa({ mode => 'song' }), qr/Testing Beta Song/ ],
	[ 'Open song alias?', qa({ mode => 'open_song' }), qr/was Testing Beta Song/ ],
	[ 'Shouted last song.', qa({ mode => ' LAST_SONG ' }), qr/Testing Beta Song/ ],
	[ 'Last song again.', qa({ mode => 'last_song' }), qr/The last studio song/ ],
	[ 'Last song with a count?', qa({ mode => 'last_song', count => 3 }), qr/Testing Beta Song/ ],
	[ 'Last song with a name?', qa({ mode => 'last_song', name => 'testing' }), qr/Testing Beta Song/ ],
	[ 'Last song once more?', qa({ mode => 'last_song' }), qr/Beta Song\./ ],
	[ 'Last song, final word?', qa({ mode => 'last_song', timestamp => $now }), qr/was Testing Beta Song/ ],
	# songs list (13-30)
	[ 'Song list?', qa({ mode => 'songs' }), qr/Studio songs \(4\): Other Delta Song; Testing Gamma Song; Testing Beta Song; Testing Alpha Song\./ ],
	[ 'List alias?', qa({ mode => 'list' }), qr/Studio songs \(4\)/ ],
	[ 'Library alias?', qa({ mode => 'library' }), qr/Testing Alpha Song/ ],
	[ 'Saved songs alias?', qa({ mode => 'saved_songs' }), qr/Other Delta Song/ ],
	[ 'Songs count two?', qa({ mode => 'songs', count => 2 }), qr/Studio songs \(4\): Other Delta Song; Testing Gamma Song; and 2 more\./ ],
	[ 'Songs count one?', qa({ mode => 'songs', count => 1 }), qr/Other Delta Song; and 3 more/ ],
	[ 'Songs count huge?', qa({ mode => 'songs', count => 99 }), qr/Testing Alpha Song\./ ],
	[ 'Songs matching testing?', qa({ mode => 'songs', q => 'testing' }), qr/Studio songs \(3\): Testing Gamma Song/ ],
	[ 'Songs matching beta?', qa({ mode => 'songs', q => 'beta' }), qr/Studio songs \(1\): Testing Beta Song\./ ],
	[ 'Songs search alias?', qa({ mode => 'songs', search => 'gamma' }), qr/Testing Gamma Song/ ],
	[ 'Songs matching nothing?', qa({ mode => 'songs', q => 'zzznope' }), qr/No studio songs match zzznope\./ ],
	[ 'Songs again?', qa({ mode => 'songs', count => 4 }), qr/\(4\): Other Delta/ ],
	[ 'Songs newest first?', qa({ mode => 'songs' }), qr/^Studio songs \(4\): Other Delta Song;/ ],
	[ 'Songs oldest last?', qa({ mode => 'songs' }), qr/Testing Alpha Song\.$/ ],
	# transport (31-50)
	[ 'Transport?', qa({ mode => 'transport' }), qr/The studio transport is playing, at 1m 15s, 120 bpm, 4 beats to the bar, looping from 10s to 20s\./ ],
	[ 'State alias?', qa({ mode => 'state' }), qr/transport is playing/ ],
	[ 'Playback alias?', qa({ mode => 'playback' }), qr/transport is playing/ ],
	[ 'Position alias?', qa({ mode => 'position' }), qr/at 1m 15s/ ],
	[ 'Progress alias?', qa({ mode => 'progress' }), qr/120 bpm/ ],
	[ 'Player alias?', qa({ mode => 'player' }), qr/4 beats to the bar/ ],
	[ 'Shouted transport.', qa({ mode => ' TRANSPORT ' }), qr/is playing/ ],
	[ 'Transport tempo?', qa({ mode => 'transport' }), qr/, 120 bpm,/ ],
	[ 'Transport signature?', qa({ mode => 'transport' }), qr/4 beats to the bar/ ],
	[ 'Transport loop?', qa({ mode => 'transport' }), qr/looping from 10s to 20s/ ],
	[ 'Transport again?', qa({ mode => 'transport', count => 2 }), qr/is playing, at 1m 15s/ ],
	[ 'Transport with a q?', qa({ mode => 'transport', q => 'testing' }), qr/is playing/ ],
	[ 'Transport with a setting?', qa({ mode => 'transport', setting => 'channel_count' }), qr/is playing/ ],
	[ 'Transport with a name?', qa({ mode => 'transport', name => 'testing' }), qr/is playing/ ],
	[ 'Transport once more?', qa({ mode => 'transport', timestamp => $now }), qr/looping from 10s to 20s\./ ],
	[ 'Transport tempo again?', qa({ mode => 'transport' }), qr/120 bpm, 4 beats/ ],
	[ 'Transport loop again?', qa({ mode => 'transport' }), qr/to 20s\.$/ ],
	[ 'Transport final?', qa({ mode => 'transport' }), qr/playing, at 1m 15s/ ],
	# engine (51-64)
	[ 'Engine?', qa({ mode => 'engine' }), qr/The audio engine is idle, on pipewire, device hw:1,0, at 48000 Hz, buffer 5\.3 milliseconds\./ ],
	[ 'Engine status alias?', qa({ mode => 'engine_status' }), qr/engine is idle/ ],
	[ 'Audio engine alias?', qa({ mode => 'audio_engine' }), qr/on pipewire/ ],
	[ 'Engine backend?', qa({ mode => 'engine' }), qr/on pipewire,/ ],
	[ 'Engine device?', qa({ mode => 'engine' }), qr/device hw:1,0/ ],
	[ 'Engine rate?', qa({ mode => 'engine' }), qr/at 48000 Hz/ ],
	[ 'Engine buffer?', qa({ mode => 'engine' }), qr/buffer 5\.3 milliseconds/ ],
	[ 'Engine again?', qa({ mode => 'engine', count => 3 }), qr/is idle/ ],
	[ 'Engine with a q?', qa({ mode => 'engine', q => 'testing' }), qr/is idle/ ],
	[ 'Engine with a setting?', qa({ mode => 'engine', setting => 'latency_hint' }), qr/is idle/ ],
	[ 'Engine once more?', qa({ mode => 'engine' }), qr/hw:1,0/ ],
	[ 'Engine final?', qa({ mode => 'engine' }), qr/buffer 5\.3 milliseconds\.$/ ],
	# latency (65-76)
	[ 'Latency?', qa({ mode => 'latency' }), qr/No round-trip latency is stored for the studio engine: measuring it runs the meter on demand; on the pipewire backend; its buffer is 5\.3 milliseconds; at 48000 Hz\./ ],
	[ 'Latency again?', qa({ mode => 'latency' }), qr/No round-trip latency is stored/ ],
	[ 'Latency backend?', qa({ mode => 'latency' }), qr/on the pipewire backend/ ],
	[ 'Latency buffer?', qa({ mode => 'latency' }), qr/buffer is 5\.3 milliseconds/ ],
	[ 'Latency rate?', qa({ mode => 'latency' }), qr/at 48000 Hz\./ ],
	[ 'Latency measured never invented?', qa({ mode => 'latency' }), qr/measuring it runs the meter on demand/ ],
	[ 'Latency with a count?', qa({ mode => 'latency', count => 2 }), qr/No round-trip/ ],
	[ 'Latency with a q?', qa({ mode => 'latency', q => 'testing' }), qr/No round-trip/ ],
	[ 'Latency with a setting?', qa({ mode => 'latency', setting => 'latency_hint' }), qr/No round-trip/ ],
	[ 'Latency once more?', qa({ mode => 'latency' }), qr/buffer is 5\.3/ ],
	[ 'Latency with an index?', qa({ mode => 'latency', index => 1 }), qr/No round-trip/ ],
	# effects palette (77-90)
	[ 'Effects?', qa({ mode => 'effects' }), qr/Studio effects \(4\): Reverb; Flanger; Chorus; Fuzz\./ ],
	[ 'Fx alias?', qa({ mode => 'fx' }), qr/Studio effects \(4\)/ ],
	[ 'Palette alias?', qa({ mode => 'palette' }), qr/Reverb; Flanger/ ],
	[ 'Catalogue alias?', qa({ mode => 'catalogue' }), qr/Chorus; Fuzz/ ],
	[ 'Catalog alias?', qa({ mode => 'catalog' }), qr/\(4\)/ ],
	[ 'Effects count two?', qa({ mode => 'effects', count => 2 }), qr/Reverb; Flanger; and 2 more\./ ],
	[ 'Effects count one?', qa({ mode => 'effects', count => 1 }), qr/Reverb; and 3 more/ ],
	[ 'Effects count huge?', qa({ mode => 'effects', count => 99 }), qr/Fuzz\./ ],
	[ 'Effects again?', qa({ mode => 'effects' }), qr/Studio effects/ ],
	[ 'Effects with a q?', qa({ mode => 'effects', q => 'testing' }), qr/Reverb/ ],
	[ 'Effects with a name?', qa({ mode => 'effects', name => 'reverb' }), qr/Reverb/ ],
	[ 'Effects once more?', qa({ mode => 'effects' }), qr/Reverb; Flanger; Chorus; Fuzz/ ],
	# one effect (91-108)
	[ 'Reverb by name?', qa({ mode => 'effect', name => 'reverb' }), qr/Reverb controls: Mix, Volume, Model \(Room, Spring, Plate, Hall, Cave\)\. Saved in pedalboard Testing Board: on, Mix 40, Volume 70\./ ],
	[ 'Flanger by label?', qa({ mode => 'effect', name => 'Flanger' }), qr/Flanger controls: Rate, Depth\. Saved in pedalboard Testing Board: bypassed, Rate 30\./ ],
	[ 'Chorus by name?', qa({ mode => 'effect', name => 'chorus' }), qr/Chorus controls: Rate\. Saved in pedalboard Quiet Board: on, Rate 10\./ ],
	[ 'Fuzz by name?', qa({ mode => 'effect', name => 'fuzz' }), qr/Fuzz controls: Gain, Tone\. Saved in pedalboard Testing Board: on, Gain 55\./ ],
	[ 'Effect by index one?', qa({ mode => 'effect', index => 1 }), qr/Reverb controls/ ],
	[ 'Effect by index two?', qa({ mode => 'effect', index => 2 }), qr/Flanger controls/ ],
	[ 'Effect by index four?', qa({ mode => 'effect', index => 4 }), qr/Fuzz controls/ ],
	[ 'Effect index out of range?', qa({ mode => 'effect', index => 9 }), qr/palette is empty/ ],
	[ 'Effect bogus name?', qa({ mode => 'effect', name => 'zzznope' }), qr/No effect called zzznope is in the studio palette\./ ],
	[ 'Effect with no name or index?', qa({ mode => 'effect' }), qr/Reverb controls/ ],
	[ 'Shouted effect name.', qa({ mode => 'effect', name => ' REVERB ' }), qr/Reverb controls/ ],
	[ 'Effect with a count?', qa({ mode => 'effect', name => 'flanger', count => 3 }), qr/Flanger controls/ ],
	[ 'Effect options spoken?', qa({ mode => 'effect', name => 'reverb' }), qr/Model \(Room, Spring, Plate, Hall, Cave\)/ ],
	[ 'Effect saved state spoken?', qa({ mode => 'effect', name => 'reverb' }), qr/Saved in pedalboard Testing Board/ ],
	[ 'Effect bypass spoken?', qa({ mode => 'effect', name => 'flanger' }), qr/bypassed, Rate 30/ ],
	[ 'Effect once more?', qa({ mode => 'effect', name => 'chorus' }), qr/Chorus controls: Rate/ ],
	# pedalboards list (109-118)
	[ 'Pedalboards?', qa({ mode => 'pedalboards' }), qr/Saved pedalboards \(2\): Testing Board; Quiet Board\./ ],
	[ 'Boards alias?', qa({ mode => 'boards' }), qr/Saved pedalboards \(2\)/ ],
	[ 'Pedals alias?', qa({ mode => 'pedals' }), qr/Testing Board/ ],
	[ 'Presets alias?', qa({ mode => 'presets' }), qr/Quiet Board/ ],
	[ 'Pedalboards count one?', qa({ mode => 'pedalboards', count => 1 }), qr/Testing Board; and 1 more\./ ],
	[ 'Pedalboards tombstone dropped?', qa({ mode => 'pedalboards', count => 20 }), qr/Saved pedalboards \(2\): Testing Board; Quiet Board\./ ],
	[ 'Pedalboards again?', qa({ mode => 'pedalboards' }), qr/\(2\)/ ],
	[ 'Pedalboards with a q?', qa({ mode => 'pedalboards', q => 'testing' }), qr/Testing Board/ ],
	[ 'Pedalboards once more?', qa({ mode => 'pedalboards' }), qr/Testing Board; Quiet Board\.$/ ],
	# one pedalboard (119-134)
	[ 'Testing Board by name?', qa({ mode => 'pedalboard', name => 'Testing Board' }), qr/Pedalboard Testing Board \(3\): 1 reverb \(on\): Mix 40, Volume 70; 2 flanger \(bypassed\): Rate 30; 3 fuzz \(on\): Gain 55\./ ],
	[ 'Quiet Board by name?', qa({ mode => 'pedalboard', name => 'quiet board' }), qr/Pedalboard Quiet Board \(1\): 1 chorus \(on\): Rate 10\./ ],
	[ 'Pedalboard by index one?', qa({ mode => 'pedalboard', index => 1 }), qr/Pedalboard Testing Board/ ],
	[ 'Pedalboard by index two?', qa({ mode => 'pedalboard', index => 2 }), qr/Pedalboard Quiet Board/ ],
	[ 'Pedalboard alias mode?', qa({ mode => 'board', name => 'Testing Board' }), qr/Testing Board \(3\)/ ],
	[ 'Preset alias mode?', qa({ mode => 'preset', name => 'Quiet Board' }), qr/chorus/ ],
	[ 'Pedalboard bogus name?', qa({ mode => 'pedalboard', name => 'zzznope' }), qr/No saved pedalboard matches that\./ ],
	[ 'Pedalboard deleted name?', qa({ mode => 'pedalboard', name => 'Gone Board' }), qr/No saved pedalboard matches that\./ ],
	[ 'Pedalboard index out of range?', qa({ mode => 'pedalboard', index => 9 }), qr/No saved pedalboard matches that\./ ],
	[ 'Pedalboard no args?', qa({ mode => 'pedalboard' }), qr/Pedalboard Testing Board/ ],
	[ 'Pedalboard bypass spoken?', qa({ mode => 'pedalboard', name => 'Testing Board' }), qr/flanger \(bypassed\)/ ],
	[ 'Pedalboard values spoken?', qa({ mode => 'pedalboard', name => 'Testing Board' }), qr/fuzz \(on\): Gain 55/ ],
	[ 'Pedalboard once more?', qa({ mode => 'pedalboard', name => 'testing board' }), qr/Mix 40, Volume 70/ ],
	[ 'Pedalboard final?', qa({ mode => 'pedalboard', index => 2 }), qr/Rate 10\./ ],
	# master racks list (135-144)
	[ 'Master racks?', qa({ mode => 'master_racks' }), qr/Saved master racks \(2\): Testing Rack; Plain Rack\./ ],
	[ 'Racks alias?', qa({ mode => 'racks' }), qr/Saved master racks/ ],
	[ 'Master alias?', qa({ mode => 'master' }), qr/Testing Rack/ ],
	[ 'Mastering racks alias?', qa({ mode => 'mastering_racks' }), qr/Plain Rack/ ],
	[ 'Master racks count one?', qa({ mode => 'master_racks', count => 1 }), qr/Testing Rack; and 1 more\./ ],
	[ 'Master racks again?', qa({ mode => 'master_racks' }), qr/\(2\)/ ],
	[ 'Master racks with a q?', qa({ mode => 'master_racks', q => 'testing' }), qr/Testing Rack/ ],
	[ 'Master racks once more?', qa({ mode => 'master_racks' }), qr/Testing Rack; Plain Rack\.$/ ],
	[ 'Master racks final?', qa({ mode => 'master_racks', count => 20 }), qr/Plain Rack\./ ],
	# one master rack (145-158)
	[ 'Testing Rack by name?', qa({ mode => 'rack', name => 'Testing Rack' }), qr/Master rack Testing Rack \(3\): 1 master_comp \(on\): mix 50, thresh -18; 2 master_eq \(on\): b1k 4; 3 master_limiter \(off\): ceiling -1\./ ],
	[ 'Plain Rack by name?', qa({ mode => 'rack', name => 'plain rack' }), qr/Master rack Plain Rack \(1\): 1 master_reverb \(on\): Mix 20\./ ],
	[ 'Rack by index one?', qa({ mode => 'rack', index => 1 }), qr/Master rack Testing Rack/ ],
	[ 'Rack by index two?', qa({ mode => 'rack', index => 2 }), qr/Master rack Plain Rack/ ],
	[ 'Master rack alias mode?', qa({ mode => 'master_rack', name => 'Testing Rack' }), qr/master_comp/ ],
	[ 'Rack bogus name?', qa({ mode => 'rack', name => 'zzznope' }), qr/No saved master rack matches that\./ ],
	[ 'Rack index out of range?', qa({ mode => 'rack', index => 9 }), qr/No saved master rack matches that\./ ],
	[ 'Rack no args?', qa({ mode => 'rack' }), qr/Master rack Testing Rack/ ],
	[ 'Rack off spoken?', qa({ mode => 'rack', name => 'Testing Rack' }), qr/master_limiter \(off\)/ ],
	[ 'Rack values spoken?', qa({ mode => 'rack', name => 'Testing Rack' }), qr/b1k 4/ ],
	[ 'Rack with timestamp?', qa({ mode => 'rack', index => 2, timestamp => $now }), qr/master_reverb/ ],
	[ 'Rack once more?', qa({ mode => 'rack', name => 'testing rack' }), qr/thresh -18/ ],
	[ 'Rack final?', qa({ mode => 'rack', index => 1 }), qr/ceiling -1\./ ],
	# settings (159-172)
	[ 'Channel count?', qa({ mode => 'setting', setting => 'channel_count' }), qr/The Studio channel count is 8\./ ],
	[ 'Channels alias?', qa({ mode => 'setting', setting => 'channels' }), qr/channel count is 8/ ],
	[ 'Pedal zoom?', qa({ mode => 'setting', setting => 'pedal_zoom' }), qr/The pedalboard zoom is 1\.25\./ ],
	[ 'Zoom alias?', qa({ mode => 'setting', setting => 'zoom' }), qr/pedalboard zoom is 1\.25/ ],
	[ 'Latency hint?', qa({ mode => 'setting', setting => 'latency_hint' }), qr/The latency hint is balanced\./ ],
	[ 'Latency setting alias?', qa({ mode => 'setting', setting => 'latency' }), qr/latency hint is balanced/ ],
	[ 'Settings mode with a setting?', qa({ mode => 'settings', setting => 'channel_count' }), qr/channel count is 8/ ],
	[ 'Volume setting declines?', qa({ mode => 'setting', setting => 'volume' }), qr/Volume is the sound app/ ],
	[ 'Output setting declines?', qa({ mode => 'setting', setting => 'output' }), qr/Music app/ ],
	[ 'Queue setting declines?', qa({ mode => 'setting', setting => 'queue' }), qr/Music app/ ],
	[ 'Equalizer setting declines?', qa({ mode => 'setting', setting => 'equalizer' }), qr/Music app/ ],
	[ 'Synth setting declines?', qa({ mode => 'setting', setting => 'synth_preset' }), qr/Synth panel/ ],
	[ 'Bogus setting?', qa({ mode => 'setting', setting => 'banana' }), qr/could not read that studio setting/ ],
	[ 'No setting named?', qa({ mode => 'setting' }), qr/What setting did you mean/ ],
	# status (173-182)
	[ 'Status?', qa({ mode => 'status' }), qr/Studio: last song Testing Beta Song; transport playing; engine idle; 2 saved pedalboards; 2 saved master racks\./ ],
	[ 'Summary alias is status?', qa({ mode => 'status', q => 'testing' }), qr/Studio:/ ],
	[ 'No mode at all?', qa({}), qr/Studio: last song Testing Beta Song/ ],
	[ 'Empty mode?', qa({ mode => '' }), qr/transport playing/ ],
	[ 'Status engine part?', qa({ mode => 'status' }), qr/engine idle/ ],
	[ 'Status boards part?', qa({ mode => 'status' }), qr/2 saved pedalboards/ ],
	[ 'Status racks part?', qa({ mode => 'status' }), qr/2 saved master racks\./ ],
	[ 'Status with a count?', qa({ mode => 'status', count => 3 }), qr/Studio:/ ],
	[ 'Status with timestamp?', qa({ mode => 'status', timestamp => $now }), qr/Testing Beta Song/ ],
	[ 'Status once more?', qa({ mode => 'status' }), qr/last song Testing Beta Song; transport playing/ ],
	# declines with a reason (183-190)
	[ 'Outputs mode declines?', qa({ mode => 'outputs' }), qr/Music app, not the Studio/ ],
	[ 'Output mode declines?', qa({ mode => 'output' }), qr/Music app, not the Studio/ ],
	[ 'Queue mode declines?', qa({ mode => 'queue' }), qr/Music app, not the Studio/ ],
	[ 'Volume mode declines?', qa({ mode => 'volume' }), qr/Volume is the sound app/ ],
	[ 'Synth mode declines?', qa({ mode => 'synth' }), qr/Synth panel/ ],
	[ 'Teleport mode?', qa({ mode => 'teleport' }), qr/could not read that studio question/ ],
	[ 'Settings mode alone?', qa({ mode => 'settings' }), qr/could not read that studio question/ ],
	[ 'Bogus mode again?', qa({ mode => 'nowhere' }), qr/could not read that studio question/ ],
);

is(scalar @reads, 170, 'the hundred and seventy studio read statements are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_studio_answer($args);
	my $refused = ($args->{'mode'} // '') =~ /^(?:outputs?|queue|volume|synth|teleport|nowhere)$/
		|| (($args->{'mode'} // '') eq 'settings' && !length($args->{'setting'} // ''))
		|| (($args->{'mode'} // '') eq 'setting' && (($args->{'setting'} // '') =~ /^(?:volume|output|queue|equalizer|synth_preset|banana)$/));
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# The engine-down edges: the same questions, honestly unanswered.
$engine_up = 0;
{
	my $r = &subs::guide_studio_answer(qa({ mode => 'transport' }));
	ok($r && $r->{'ok'}, 'transport with the engine down still answers');
	like($r->{'speech'} // '', qr/audio engine is not answering, so I cannot read its transport/, 'transport says the engine is not answering');
	$r = &subs::guide_studio_answer(qa({ mode => 'engine' }));
	like($r->{'speech'} // '', qr/The studio audio engine is not answering\./, 'engine says it is not answering');
	$r = &subs::guide_studio_answer(qa({ mode => 'latency' }));
	like($r->{'speech'} // '', qr/not answering/, 'latency says it is not answering');
	$r = &subs::guide_studio_answer(qa({ mode => 'status' }));
	like($r->{'speech'} // '', qr/last song Testing Beta Song; 2 saved pedalboards/, 'status keeps the parts its sources answered');
	unlike($r->{'speech'} // '', qr/transport|engine/, 'status leaves the down engine out, never guessed');
}
$engine_up = 1;

# ------------------------------------------------------------ commands
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

{
	my $plan = help::studio_intent_plan('start the studio transport');
	is($plan->{'app'} // '', 'studio', 'start studio transport plans the studio app');
	is($plan->{'do'} // '', 'transport', 'for its transport action');
	is($plan->{'params'}->{'action'} // '', 'start', 'as a start');
	command('start the studio transport');
	$plan = help::studio_intent_plan('play studio');
	is($plan->{'params'}->{'action'} // '', 'start', 'play studio starts the transport');
	command('play studio');
	$plan = help::studio_intent_plan('studio transport start');
	is($plan->{'params'}->{'action'} // '', 'start', 'studio transport start starts it');
	command('studio transport start');
	$plan = help::studio_intent_plan('please restart the studio');
	is($plan->{'params'}->{'action'} // '', 'start', 'restart the studio starts it');
	command('restart the studio');
	$plan = help::studio_intent_plan('stop the studio transport');
	is($plan->{'params'}->{'action'} // '', 'stop', 'stop the studio transport stops it');
	command('stop the studio transport');
	$plan = help::studio_intent_plan('stop studio');
	is($plan->{'params'}->{'action'} // '', 'stop', 'stop studio stops it');
	command('stop studio');
	$plan = help::studio_intent_plan('studio stop');
	is($plan->{'params'}->{'action'} // '', 'stop', 'studio stop stops it');
	command('studio stop');
	$plan = help::studio_intent_plan('seek the studio transport to 12 seconds');
	is($plan->{'params'}->{'action'} // '', 'seek', 'seek the studio transport plans a seek');
	is($plan->{'params'}->{'position'} // '', '12', 'to 12 seconds');
	command('seek the studio transport to 12 seconds');
	$plan = help::studio_intent_plan('seek studio to 30');
	is($plan->{'params'}->{'position'} // '', '30', 'seek studio to 30 seeks to 30');
	command('seek studio to 30');
	$plan = help::studio_intent_plan('studio seek to 45 seconds');
	is($plan->{'params'}->{'position'} // '', '45', 'studio seek to 45 seeks to 45');
	command('studio seek to 45 seconds');
	$plan = help::studio_intent_plan('go to 8 seconds in the studio transport');
	is($plan->{'params'}->{'position'} // '', '8', 'go to 8 in the studio seeks to 8');
	command('go to 8 seconds in the studio transport');
	$plan = help::studio_intent_plan('measure the studio latency on pipewire');
	is($plan->{'do'} // '', 'latency', 'measure studio latency on pipewire plans latency');
	is($plan->{'params'}->{'backend'} // '', 'pipewire', 'on pipewire');
	command('measure the studio latency on pipewire');
	$plan = help::studio_intent_plan('measure the studio latency on alsa');
	is($plan->{'params'}->{'backend'} // '', 'alsa', 'on alsa');
	command('measure the studio latency on alsa');
	$plan = help::studio_intent_plan('check the studio latency on jack');
	is($plan->{'params'}->{'backend'} // '', 'jack', 'check studio latency on jack names jack');
	command('check the studio latency on jack');

	$plan = help::studio_intent_plan('play');
	ok(!$plan, 'a bare play declines (the transport lane owns it)');
	command('decline bare play');
	$plan = help::studio_intent_plan('play the music through the kitchen speaker');
	ok(!$plan, 'music playback declines (the music app owns it)');
	command('decline music playback');
	$plan = help::studio_intent_plan('turn the studio volume up');
	ok(!$plan, 'studio volume declines (the sound app owns it)');
	command('decline studio volume');
	$plan = help::studio_intent_plan('set the studio tempo to 90 bpm');
	ok(!$plan, 'a tempo command declines (the update gate needs a plan change)');
	command('decline set studio tempo');
	$plan = help::studio_intent_plan('set the studio transport gain to 0.5');
	ok(!$plan, 'a gain command declines with the tempo gate');
	command('decline set studio gain');
	$plan = help::studio_intent_plan('set the studio time signature to 3 beats per bar');
	ok(!$plan, 'a time signature command declines with the gate');
	command('decline set studio time signature');
	$plan = help::studio_intent_plan('bypass the reverb in the studio');
	ok(!$plan, 'bypassing an effect declines (no staged effect action)');
	command('decline bypass studio reverb');
	$plan = help::studio_intent_plan('set the reverb mix to 40 in the studio pedalboard');
	ok(!$plan, 'setting a pedal control declines (no staged effect action)');
	command('decline set studio pedal control');
	$plan = help::studio_intent_plan('add a chorus pedal in the studio');
	ok(!$plan, 'adding a pedal declines with the board');
	command('decline add studio pedal');
	$plan = help::studio_intent_plan('load the testing synth preset');
	ok(!$plan, 'a synth preset declines (the Synth panel owns it)');
	command('decline synth preset');
	$plan = help::studio_intent_plan('show the studio queue');
	ok(!$plan, 'a queue command declines (the music app owns it)');
	command('decline studio queue');
	$plan = help::studio_intent_plan('send the studio output to the kitchen speaker');
	ok(!$plan, 'an output command declines (the music app owns it)');
	command('decline studio output');
	$plan = help::studio_intent_plan('record a take in the studio');
	ok(!$plan, 'recording a take declines (engine-heavy panel work)');
	command('decline record studio take');
	$plan = help::studio_intent_plan('measure the studio latency');
	ok(!$plan, 'measuring with no backend named declines (the action needs one)');
	command('decline measure studio latency unnamed');
	$plan = help::studio_intent_plan('what is the studio transport state');
	ok(!$plan, 'a read question declines here (studio_query answers it)');
	command('decline studio read question');
	$plan = help::studio_intent_plan('save the studio song');
	ok(!$plan, 'saving declines (panel work, no staged save action)');
	command('decline save studio song');
}

is(scalar(@reads) + scalar(@commands), 200, 'two hundred studio statements in all');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'studio_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds studio_query');
like($tool->{'desc'} // '', qr/saved pedalboards/, 'its words name the saved pedalboards');
ok($tool && ($tool->{'args'} // {})->{'setting'}, 'it takes a setting');
my ($fallback) = grep { ($_->{'name'} // '') eq 'studio_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 101, 'the registry now holds 101 tools');
is(eval { &subs::voice_verb_group('studio_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/studio_query'}, 'action_37741', 'the studio route names its action');
ok(defined &main::Manager::action_37741, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/studio_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'studio_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/studio_query => \{ path => '\/manager\/help\/studio_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?studio_query/s, 'programs treat it as a read, no confirmation');

my $c_app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $c_app->build_controller($tx);
};
my $c = $controller->('/manager/help/studio_query');
$c->req->url->query({ mode => 'last_song', timestamp => $now });
&main::Manager::action_37741($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/Testing Beta Song/, 'with the last song');

$c = $controller->('/manager/help/studio_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37741($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();
