# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideMusic.pm
# covers:    the fast path for player questions: spoken and typed
#           questions about playback state and position, the queue as
#           a list, the output, the effects rack and the settings'
#           current state settle without the model in the watch funnel,
#           the Guide's deterministic rule and its learned fast path,
#           while the parser declines bare and named transport (the
#           transport and play_music lanes), volume (the sound app),
#           gallery and media-library shapes (gallery_query and the
#           media answer), the media answer's own now-playing and
#           next-in-queue shapes, and every command.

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
my ($fh, $dbfile) = tempfile('jawnos-musicfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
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
setting('music', 'subtitles', 'existing');
setting('music', 'normalize', 'mild');
setting('music', 'equalizer', encode_json({ preset => 'rock', bands => [6, 4, 2, -1, -2, -1, 1, 3, 4, 5], bass => 4 }));
setting('music', 'video', encode_json({ preset => 'hd', quality => '1080p' }));
setting('music', 'mao', encode_json({ me => 'on' }));
setting('music', 'audio_fx', encode_json([
	{ name => 'reverb', bypass => 0, values => { Mix => 40, Decay => 20 } },
	{ name => 'flanger', bypass => 1, values => { Rate => 30 } },
]));
$gb::studio = {
	effects => {
		reverb => { label => 'Reverb', controls => [] },
		flanger => { label => 'Flanger', controls => [] },
		chorus => { label => 'Chorus', controls => [] },
	},
	palette => [qw(reverb flanger chorus)],
};

subs::preload($_) for qw(cache_get remote_machine_lister machine_name signatorial_designer device_hostname_better);
my @files = map { "/music/testing_band/testing_album/${_}_song.mp3" } qw(alpha beta gamma);
local *subs::cache_get = sub {
	my ($params) = @_;
	if (($params->{'context'} // '') eq 'player') {
		return {
			state => 1, file => $files[0], key => 'alpha',
			title => 'Alpha Song', artist => 'Testing Band', album => 'Testing Album',
			type => 'audio', currentTime => 75, duration => 245,
			muted => 0, fullscreen => 0, theatre_mode => 'on',
		};
	}
	return { files => [@files] } if ($params->{'context'} // '') eq 'queue';
	return {};
};
local *subs::remote_machine_lister = sub {
	return [
		{ hostname => 'Kitchen', fqdn => 'kitchen.local', ip => '192.0.2.10', signatorial => 'kitchensig', connection => 'active' },
	];
};
local *subs::machine_name = sub { return 'This machine' };
local *subs::signatorial_designer = sub { return 'testsig' };
local *subs::device_hostname_better = sub { return $_[0] };

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ music, spoken
my @music_questions = (
	[ 'How far into the song are we?', qr/is playing, 1m 15s in of 4m 5s; 2m 50s left/ ],
	[ 'Is it playing?', qr/Alpha Song.*is playing/ ],
	[ 'Is the music paused?', qr/is playing/ ],
	[ 'Show me the queue.', qr/Queue \(3 tracks\): Alpha Song.*\(now playing\)/s ],
	[ 'What is in the queue?', qr/Beta Song/ ],
	[ 'Which speaker is the music playing through?', qr/Music goes through This machine \(internal speaker\)\./ ],
	[ 'What speakers are available?', qr/Outputs: This machine/ ],
	[ 'What is the current output?', qr/Music goes through This machine/ ],
	[ 'What effects are in the rack?', qr/Effects rack \(2\): 1 Reverb \(on\)/ ],
	[ 'What is effect 2?', qr/Effect 2 Flanger \(bypassed\): Rate 30\./ ],
	[ 'Are the subtitles on?', qr/Subtitles are on \(existing\)\./ ],
	[ 'Is volume normalization on?', qr/Volume normalization is mild\./ ],
	[ 'Which equalizer preset is set?', qr/Equalizer preset: rock/ ],
	[ 'Is the picture full screen?', qr/The picture is not full screen\./ ],
	[ 'Is theatre mode on?', qr/Theatre mode is on\./ ],
	[ 'What video enhancement preset is on?', qr/Video enhancement: preset hd, quality 1080p\./ ],
	[ 'What is the player status?', qr/Playing Alpha Song.*2 effects in the rack; queue of 3\./s ],
	[ 'What album is this from?', qr/Playing Alpha Song by Testing Band from Testing Album\./ ],
	[ 'Who sings this song?', qr/Playing Alpha Song by Testing Band/ ],
);
foreach my $case (@music_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_music_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'music', "music fast path handles: $text");
	like($r->{'speech'} // '', $expect, "music fast path answers: $text");
}
foreach my $text (
	'Play the music.',
	'Play the testing song now.',
	'Pause it.',
	'Stop.',
	'Turn the volume up.',
	'What volume am I at?',
	'Show my latest photo.',
	'Play the next episode.',
	"What's playing right now?",
	"What's next in the queue?",
	'Turn the subtitles on.',
	'Set the equalizer preset to rock.',
	'How many unread emails do I have?',
	'What are the latest headlines?',
	'How is testing doing against its budget?',
) {
	my $r = eval { &subs::voice_funnel_music_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "music fast path declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('How far into the song are we?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'music', 'the chain hands the position question to music');
}
{
	my $r = eval { &subs::voice_funnel_fast('Are the subtitles on?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'music', 'the chain hands the subtitles-state question to music');
}
{
	my $r = eval { &subs::voice_funnel_fast("What's playing right now?", { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'music', 'the chain leaves the now-playing shape to the media answer');
}
{
	my $r = eval { &subs::voice_funnel_fast('Play the testing song now.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'music', 'the chain leaves a named play to play_music');
}
{
	my $r = eval { &subs::voice_funnel_fast('Turn the volume up.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'music', 'the chain leaves volume to the sound app');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') !~ /^(?:inventory|warehouse|budget|accounting|market|email|gallery|news|music)$/, 'a money question is not claimed by music (or any panel)');
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How far into the song are we?' }) };
	is($rule->{'action'} // '', 'music_query', 'the Guide rule routes the position question');
	is($rule->{'params'}->{'mode'} // '', 'playback', 'as playback');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Are the subtitles on?' }) };
	is($rule->{'action'} // '', 'music_query', 'the Guide rule routes the subtitles question');
	is($rule->{'params'}->{'mode'} // '', 'setting', 'as a setting read');
	is($rule->{'params'}->{'setting'} // '', 'subtitles', 'for subtitles');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What effects are in the rack?' }) };
	is($rule->{'action'} // '', 'music_query', 'the Guide rule routes the rack question');
}
foreach my $text (
	'Play the testing song now.',
	'Turn the volume up.',
	'Show my latest photo.',
	'Turn the subtitles on.',
	'What is the balance of my koho account?',
) {
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'music_query', "the Guide rule leaves it alone: $text");
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-mus-1', ?, 'act', 'how far into the song are we', 'Alpha Song is playing, 1m 15s in.', 'music_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-mus-2', ?, 'act', 'are the subtitles on', 'Subtitles are on (existing).', 'music_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'How far into the song are we?' }) };
	is($fast->{'action'} // '', 'music_query', 'a labelled music turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'playback', 'with the mode the extractor settled');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'Are the subtitles on?' }) };
	is($fast->{'action'} // '', 'music_query', 'a labelled subtitles turn makes the same question fast');
	is($fast->{'params'}->{'setting'} // '', 'subtitles', 'with the setting the extractor settled');
}

done_testing();
