# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideStudio.pm
# covers:    the fast path for studio questions: spoken and typed
#           questions about the last song and the song list, the
#           transport, the engine, the latency line, the effect
#           palette and one pedal, the saved pedalboards and master
#           racks and three settings settle without the model in the
#           watch funnel, the Guide's deterministic rule and its
#           learned fast path, while the parser declines music
#           playback, queue and output shapes (music_query and the
#           media answer), volume (the sound app), synth presets
#           (the Synth panel), bare transport, measuring the latency
#           and every effect command (their staged lanes, planned on
#           the Guide screen by studio_intent_plan).

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use JawnOSTest;

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-studiofp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table people (app text, name text, status text)');
$db->query('create table notes (uuid text, timestamp text, server_time text, app text, device text, text text, ost text, category text, status text)');
$db->query('create table mailbox (uuid text, timestamp text, status text, subject text, body text, seen text, starred text)');
$db->query('create table magazine (uuid text, timestamp text, server_time text, category text, content text, status text, title text, warranty text, teaser text)');
$db->query('create table warehouse (uuid text, timestamp text, server_time text, item text, quantity text, place text)');
$db->query('create table guide_turn (uuid text, timestamp text, server_time text, device text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, verdict text, outcome text)');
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
setting('studio', 'pedal_zoom', '1.25');
setting('studio', 'latency_hint', 'balanced');
setting('studio', 'pedalboards', encode_json([
	{ name => 'Testing Board', used => 300, chain => [
		{ name => 'reverb', bypass => 0, values => { Mix => 40, Volume => 70 } },
		{ name => 'flanger', bypass => 1, values => { Rate => 30 } },
	] },
	{ name => 'Quiet Board', used => 200, chain => [
		{ name => 'chorus', bypass => 0, values => { Rate => 10 } },
	] },
]));
setting('studio', 'master_racks', encode_json([
	{ name => 'Testing Rack', used => 300, rack => [
		{ name => 'master_comp', on => 1, controls => { thresh => -18 } },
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
	},
	palette => [qw(reverb flanger chorus)],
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

require 'JawnOS/Audio/Engine.pm';
local *JawnOS::Audio::Engine::audio_engine_transport = sub {
	return {
		ok => 1,
		transport => {
			state => 'playing', generation => 3, position => 75,
			bpm => 120, beats_per_bar => 4,
			loop_start => 10, loop_end => 20,
			clips => 2, master => 1, sends => 0, drums => 0,
			drum_kit => 'off', synth => 0, synth_clips => 0, apps => 0,
			monitor_input => 0, monitor_gain => 1,
			buffer => 256, period => 512, rate => 48000, error => '',
		},
	};
};
local *JawnOS::Audio::Engine::audio_engine_status = sub {
	return {
		ok => 1, protocol => 1, state => 'idle',
		backend => 'pipewire', device => 'hw:1,0', rate => 48000,
		period => 512, buffer => 256, device_channels => 2, pid => 42,
		streaming => 0, stream => { enabled => 0 },
	};
};

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ studio, spoken
my @studio_questions = (
	[ 'What was the last studio song open?', qr/The last studio song open was Testing Beta Song\./ ],
	[ 'How many studio songs are there?', qr/Studio songs \(3\)/ ],
	[ 'List the studio songs.', qr/Testing Gamma Song; Testing Beta Song; Testing Alpha Song/ ],
	[ 'What is the studio transport state?', qr/The studio transport is playing, at 1m 15s, 120 bpm/ ],
	[ 'Is the studio transport playing?', qr/transport is playing/ ],
	[ 'How far into the studio song are we?', qr/at 1m 15s, 120 bpm/ ],
	[ 'What tempo is the studio transport at?', qr/120 bpm/ ],
	[ 'What is the audio engine state?', qr/The audio engine is idle, on pipewire/ ],
	[ 'Which backend is the studio engine using?', qr/on pipewire, device hw:1,0/ ],
	[ 'What is the studio latency?', qr/No round-trip latency is stored for the studio engine/ ],
	[ 'Is a round-trip latency stored for the studio?', qr/measuring it runs the meter on demand/ ],
	[ 'Which effects does the studio offer?', qr/Studio effects \(3\): Reverb; Flanger; Chorus\./ ],
	[ 'How many effects are in the studio palette?', qr/Studio effects \(3\)/ ],
	[ 'What are the reverb effect controls in the studio?', qr/Reverb controls: Mix, Volume, Model/ ],
	[ 'What is effect 2 in the studio?', qr/Flanger controls: Rate, Depth/ ],
	[ 'What pedalboards are saved?', qr/Saved pedalboards \(2\): Testing Board; Quiet Board\./ ],
	[ 'What is in the Testing Board pedalboard?', qr/Pedalboard Testing Board \(2\): 1 reverb \(on\)/ ],
	[ 'Show the second pedalboard.', qr/Pedalboard Quiet Board/ ],
	[ 'What master racks are saved?', qr/Saved master racks \(2\): Testing Rack; Plain Rack\./ ],
	[ 'What is in the Testing Rack master rack?', qr/Master rack Testing Rack \(1\): 1 master_comp \(on\): thresh -18\./ ],
	[ 'Show the first master rack.', qr/Master rack Testing Rack/ ],
	[ 'What is the studio channel count?', qr/The Studio channel count is 8\./ ],
	[ 'What is the pedalboard zoom?', qr/The pedalboard zoom is 1\.25\./ ],
	[ 'What is the studio latency hint?', qr/The latency hint is balanced\./ ],
	[ 'What is the studio status?', qr/Studio: last song Testing Beta Song; transport playing; engine idle/ ],
);
foreach my $case (@studio_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_studio_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'studio', "studio fast path handles: $text");
	like($r->{'speech'} // '', $expect, "studio fast path answers: $text");
}
foreach my $text (
	'Play the music.',
	'Play the studio transport.',
	'Play the testing song now.',
	'Turn the volume up.',
	'What is the volume in the studio?',
	"What's playing right now?",
	'What is next in the studio queue?',
	'Which speaker is the studio playing through?',
	'Load the testing synth preset.',
	'What synth preset is loaded?',
	'Is the music playing?',
	'Measure the studio latency on pipewire.',
	'Bypass the reverb effect in the studio.',
	'Set the studio tempo to 90 bpm.',
	'What appointments do I have today?',
	'How many unread emails do I have?',
	'What are the latest headlines?',
) {
	my $r = eval { &subs::voice_funnel_studio_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "studio fast path declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('What is the studio transport state?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'studio', 'the chain hands the transport question to studio');
}
{
	my $r = eval { &subs::voice_funnel_fast('What was the last studio song open?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'studio', 'the chain hands the last-song question to studio');
}
{
	my $r = eval { &subs::voice_funnel_fast('What pedalboards are saved?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'studio', 'the chain hands the saved-boards question to studio');
}
{
	my $r = eval { &subs::voice_funnel_fast("What's playing right now?", { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'studio', 'the chain leaves the now-playing shape to the media answer');
}
{
	my $r = eval { &subs::voice_funnel_fast('Play the testing song now.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'studio', 'the chain leaves a named play to play_music');
}
{
	my $r = eval { &subs::voice_funnel_fast('Turn the volume up.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'studio', 'the chain leaves volume to the sound app');
}
{
	my $r = eval { &subs::voice_funnel_fast('Load my last song.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'studio', 'the chain leaves load-my-last-song to the media answer');
}
{
	my $r = eval { &subs::voice_funnel_fast('Load the testing synth preset.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'studio', 'the chain leaves synth presets to the Synth panel');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') !~ /^(?:inventory|warehouse|budget|accounting|market|email|gallery|news|music|studio)$/, 'a money question is not claimed by studio (or any panel)');
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is the studio transport state?' }) };
	is($rule->{'action'} // '', 'studio_query', 'the Guide rule routes the transport question');
	is($rule->{'params'}->{'mode'} // '', 'transport', 'as transport');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What was the last studio song open?' }) };
	is($rule->{'action'} // '', 'studio_query', 'the Guide rule routes the last-song question');
	is($rule->{'params'}->{'mode'} // '', 'last_song', 'as last_song');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What pedalboards are saved?' }) };
	is($rule->{'action'} // '', 'studio_query', 'the Guide rule routes the saved-boards question');
	is($rule->{'params'}->{'mode'} // '', 'pedalboards', 'as pedalboards');
}
foreach my $text (
	'Play the testing song now.',
	'Turn the volume up.',
	'Load the testing synth preset.',
	'Measure the studio latency on pipewire.',
	'What is the balance of my koho account?',
) {
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'studio_query', "the Guide rule leaves it alone: $text");
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-stu-1', ?, 'act', 'what is the studio transport state', 'The studio transport is playing.', 'studio_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-stu-2', ?, 'act', 'what was the last studio song', 'The last studio song open was Testing Beta Song.', 'studio_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'What is the studio transport state?' }) };
	is($fast->{'action'} // '', 'studio_query', 'a labelled studio turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'transport', 'with the mode the extractor settled');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'What was the last studio song?' }) };
	is($fast->{'action'} // '', 'studio_query', 'a labelled last-song turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'last_song', 'with the last_song mode the extractor settled');
}

done_testing();
