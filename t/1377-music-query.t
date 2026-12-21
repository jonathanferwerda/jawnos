# tests-for: lib/JawnOS/Domain/GuideMusic.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl public/js/manager/help.js
# covers:    two hundred statements a normal person would use on the
#           Music panel: 159 reads against a fixture player (now
#           playing, playback state and position, the queue list and
#           what comes next, outputs and the current output, the
#           effects rack and one effect in it, subtitles, normalization,
#           full screen, theatre, equalizer preset and video preset and
#           quality state, a whole-player status, and the edges) and
#           41 commands routed to their staged music app actions (output,
#           subtitles, normalize, fullscreen, theatre, video_enhance,
#           equalizer, effect, transport seek_percent, plus the named-play
#           and volume declines). Plus declaration, route, controller,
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

my ($fh, $dbfile) = tempfile('jawnos-musicq-XXXXXX', TMPDIR => 1, UNLINK => 1);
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

# The player the controllers read, as fixtures behind the same cache and
# settings sources their helpers read.
subs::preload($_) for qw(cache_get remote_machine_lister machine_name signatorial_designer device_hostname_better);
my @files = map { "/music/testing_band/testing_album/${_}_song.mp3" } qw(alpha beta gamma delta epsilon zeta);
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

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads = (
	# now playing (1-16)
	[ 'What is playing?', qa({ mode => 'now_playing' }), qr/Playing Alpha Song by Testing Band from Testing Album\./ ],
	[ 'What song is playing?', qa({ mode => 'playing' }), qr/Playing Alpha Song/ ],
	[ 'Current track?', qa({ mode => 'current' }), qr/Playing Alpha Song/ ],
	[ 'Now mode?', qa({ mode => 'now' }), qr/Playing Alpha Song/ ],
	[ 'Now playing with no mode?', qa({}), qr/Playing Alpha Song by Testing Band/ ],
	[ 'Now playing, shouted mode.', qa({ mode => ' NOW_PLAYING ' }), qr/Playing Alpha Song/ ],
	[ 'Now playing again.', qa({ mode => 'now_playing' }), qr/from Testing Album\./ ],
	[ 'Now playing, the title only?', qa({ mode => 'now_playing' }), qr/^Playing Alpha Song/ ],
	[ 'Now playing by artist?', qa({ mode => 'playing' }), qr/by Testing Band/ ],
	[ 'Now playing from album?', qa({ mode => 'current' }), qr/from Testing Album/ ],
	[ 'Now playing default again?', qa({ mode => '' }), qr/Playing Alpha Song/ ],
	[ 'Now playing with a count?', qa({ mode => 'now_playing', count => 3 }), qr/Playing Alpha Song/ ],
	[ 'Now playing with a timestamp?', qa({ mode => 'playing', timestamp => $now }), qr/Playing Alpha Song/ ],
	[ 'Now playing once more?', qa({ mode => 'now_playing' }), qr/Alpha Song by Testing Band from Testing Album/ ],
	[ 'Now playing, another turn?', qa({ mode => 'current' }), qr/Playing/ ],
	[ 'Now playing, and again?', qa({ mode => 'now' }), qr/Alpha Song/ ],
	# playback (17-30)
	[ 'Is it playing?', qa({ mode => 'playback' }), qr/Alpha Song by Testing Band from Testing Album is playing, 1m 15s in of 4m 5s; 2m 50s left\./ ],
	[ 'Playback state?', qa({ mode => 'state' }), qr/is playing, 1m 15s in/ ],
	[ 'Playback position?', qa({ mode => 'position' }), qr/of 4m 5s; 2m 50s left/ ],
	[ 'Playback progress?', qa({ mode => 'progress' }), qr/Alpha Song.*is playing/ ],
	[ 'How far in is it?', qa({ mode => 'playback' }), qr/1m 15s in of 4m 5s/ ],
	[ 'How much is left?', qa({ mode => 'playback' }), qr/2m 50s left/ ],
	[ 'Is it paused?', qa({ mode => 'state' }), qr/is playing/ ],
	[ 'Playback again?', qa({ mode => 'playback' }), qr/Alpha Song/ ],
	[ 'Playback with a count?', qa({ mode => 'position', count => 2 }), qr/1m 15s in/ ],
	[ 'Playback with a timestamp?', qa({ mode => 'state', timestamp => $now }), qr/2m 50s left/ ],
	[ 'Playback, shouted mode.', qa({ mode => ' PLAYBACK ' }), qr/is playing/ ],
	[ 'Playback once more?', qa({ mode => 'playback' }), qr/from Testing Album is playing/ ],
	[ 'Playback by state again?', qa({ mode => 'state' }), qr/Alpha Song by Testing Band/ ],
	[ 'Playback, how far again?', qa({ mode => 'progress' }), qr/1m 15s in of 4m 5s; 2m 50s left/ ],
	# the queue as a list (31-52)
	[ 'Show my queue.', qa({ mode => 'queue' }), qr/Queue \(6 tracks\): Alpha Song by Testing Band from Testing Album \(now playing\); Beta Song/ ],
	[ 'List the queue.', qa({ mode => 'queue', count => 6 }), qr/Zeta Song/ ],
	[ 'The queue, two of them.', qa({ mode => 'queue', count => 2 }), qr/Beta Song.*and 4 more/s ],
	[ 'The queue, one of them.', qa({ mode => 'queue', count => 1 }), qr/Queue \(6 tracks\): Alpha Song.*\(now playing\)/ ],
	[ 'The queue, three.', qa({ mode => 'queue', count => 3 }), qr/Gamma Song.*and 3 more/s ],
	[ 'The queue, four.', qa({ mode => 'queue', count => 4 }), qr/Delta Song.*and 2 more/s ],
	[ 'The queue, five (default).', qa({ mode => 'queue', count => 5 }), qr/Epsilon Song.*and 1 more/s ],
	[ 'The queue, twenty asked.', qa({ mode => 'queue', count => 20 }), qr/Zeta Song/ ],
	[ 'The queue, ninety-nine asked.', qa({ mode => 'queue', count => 99 }), qr/Zeta Song/ ],
	[ 'The queue, zero asked.', qa({ mode => 'queue', count => 0 }), qr/Queue \(6 tracks\): Alpha Song/ ],
	[ 'The queue, bogus count.', qa({ mode => 'queue', count => 'banana' }), qr/Epsilon Song.*and 1 more/s ],
	[ 'The queue, no count.', qa({ mode => 'queue' }), qr/Queue \(6 tracks\):/ ],
	[ 'The queue around the playing track?', qa({ mode => 'queue', count => 3 }), qr/\(now playing\); Beta Song by Testing Band from Testing Album; Gamma Song/s ],
	[ 'The queue names the current one?', qa({ mode => 'queue', count => 2 }), qr/Alpha Song by Testing Band from Testing Album \(now playing\)/ ],
	[ 'The queue with a timestamp?', qa({ mode => 'queue', timestamp => $now }), qr/Beta Song/ ],
	[ 'The queue, shouted mode.', qa({ mode => ' QUEUE ' }), qr/Queue \(6 tracks\):/ ],
	[ 'The queue lists artists?', qa({ mode => 'queue', count => 6 }), qr/Beta Song by Testing Band/ ],
	[ 'The queue lists albums?', qa({ mode => 'queue', count => 6 }), qr/from Testing Album/ ],
	[ 'The queue whole?', qa({ mode => 'queue', count => 20 }), qr/Alpha Song.*Zeta Song/s ],
	[ 'The queue again?', qa({ mode => 'queue' }), qr/and 1 more/ ],
	[ 'The queue one more time?', qa({ mode => 'queue', count => 4 }), qr/and 2 more/ ],
	# what comes next (53-62)
	[ 'What comes next?', qa({ mode => 'next' }), qr/Next in the queue: Beta Song by Testing Band from Testing Album\./ ],
	[ 'Queue next mode?', qa({ mode => 'queue_next' }), qr/Next in the queue: Beta Song/ ],
	[ 'Coming up mode?', qa({ mode => 'coming_up' }), qr/Next in the queue: Beta Song/ ],
	[ 'Next again?', qa({ mode => 'next' }), qr/Beta Song by Testing Band/ ],
	[ 'Next with a count?', qa({ mode => 'next', count => 9 }), qr/Beta Song/ ],
	[ 'Next with a timestamp?', qa({ mode => 'next', timestamp => $now }), qr/Beta Song/ ],
	[ 'Next, shouted mode.', qa({ mode => ' NEXT ' }), qr/Next in the queue:/ ],
	[ 'Next names the album?', qa({ mode => 'next' }), qr/from Testing Album/ ],
	[ 'Next once more?', qa({ mode => 'queue_next' }), qr/Beta Song by Testing Band from Testing Album/ ],
	[ 'Next one more time?', qa({ mode => 'next' }), qr/Next in the queue: Beta Song/ ],
	# outputs, the list (63-72)
	[ 'Which speakers are there?', qa({ mode => 'outputs' }), qr/Outputs: This machine \(internal speaker\) \(on\) - current; Server \(off\); Kitchen \(off\)\./ ],
	[ 'Speakers mode?', qa({ mode => 'speakers' }), qr/Outputs:/ ],
	[ 'Rooms mode?', qa({ mode => 'rooms' }), qr/Kitchen \(off\)/ ],
	[ 'Outputs again?', qa({ mode => 'outputs' }), qr/This machine.*Server.*Kitchen/s ],
	[ 'Outputs with a count?', qa({ mode => 'outputs', count => 2 }), qr/Server \(off\)/ ],
	[ 'Outputs with a timestamp?', qa({ mode => 'outputs', timestamp => $now }), qr/current/ ],
	[ 'Outputs, shouted mode.', qa({ mode => ' OUTPUTS ' }), qr/Outputs:/ ],
	[ 'Outputs mark the current one?', qa({ mode => 'outputs' }), qr/\(internal speaker\) \(on\) - current/ ],
	[ 'Outputs once more?', qa({ mode => 'speakers' }), qr/Kitchen/ ],
	[ 'Outputs one more time?', qa({ mode => 'outputs' }), qr/Server \(off\)/ ],
	# the current output (73-82)
	[ 'Which speaker is the music on?', qa({ mode => 'output' }), qr/Music goes through This machine \(internal speaker\)\./ ],
	[ 'Speaker mode?', qa({ mode => 'speaker' }), qr/Music goes through/ ],
	[ 'Music output mode?', qa({ mode => 'music_output' }), qr/This machine/ ],
	[ 'Current output again?', qa({ mode => 'output' }), qr/Music goes through This machine \(internal speaker\)\./ ],
	[ 'Current output with a count?', qa({ mode => 'output', count => 4 }), qr/Music goes through/ ],
	[ 'Current output with a timestamp?', qa({ mode => 'output', timestamp => $now }), qr/internal speaker/ ],
	[ 'Current output, shouted mode.', qa({ mode => ' OUTPUT ' }), qr/Music goes through/ ],
	[ 'Current output names the room?', qa({ mode => 'output' }), qr/This machine \(internal speaker\)/ ],
	[ 'Current output once more?', qa({ mode => 'speaker' }), qr/Music goes through This machine/ ],
	[ 'Current output one more time?', qa({ mode => 'output' }), qr/Music goes through/ ],
	# the effects rack (83-98)
	[ 'What effects are in the rack?', qa({ mode => 'effects' }), qr/Effects rack \(2\): 1 Reverb \(on\): Decay 20, Mix 40; 2 Flanger \(bypassed\): Rate 30\. Palette: reverb, flanger, chorus\./ ],
	[ 'Fx mode?', qa({ mode => 'fx' }), qr/Effects rack \(2\):/ ],
	[ 'Rack mode?', qa({ mode => 'rack' }), qr/1 Reverb \(on\)/ ],
	[ 'Effects again?', qa({ mode => 'effects' }), qr/2 Flanger \(bypassed\)/ ],
	[ 'Effects with a count of one?', qa({ mode => 'effects', count => 1 }), qr/Effects rack \(2\): 1 Reverb/ ],
	[ 'Effects with a count of twenty?', qa({ mode => 'effects', count => 20 }), qr/Rate 30/ ],
	[ 'Effects with a timestamp?', qa({ mode => 'effects', timestamp => $now }), qr/Palette: reverb, flanger, chorus/ ],
	[ 'Effects, shouted mode.', qa({ mode => ' EFFECTS ' }), qr/Effects rack/ ],
	[ 'Effects name the bypassed one?', qa({ mode => 'effects' }), qr/Flanger \(bypassed\)/ ],
	[ 'Effects name the values?', qa({ mode => 'effects' }), qr/Mix 40/ ],
	[ 'Effects name the palette?', qa({ mode => 'fx' }), qr/Palette:/ ],
	[ 'Effects once more?', qa({ mode => 'rack' }), qr/Decay 20, Mix 40/ ],
	[ 'Effects one more time?', qa({ mode => 'effects' }), qr/Effects rack \(2\)/ ],
	[ 'Effects, bogus count?', qa({ mode => 'effects', count => 'banana' }), qr/Flanger/ ],
	[ 'Effects with count zero?', qa({ mode => 'effects', count => 0 }), qr/Reverb/ ],
	[ 'Effects, and again?', qa({ mode => 'effects' }), qr/1 Reverb \(on\): Decay 20, Mix 40/ ],
	# one effect (99-114)
	[ 'Effect one?', qa({ mode => 'effect', index => 1 }), qr/Effect 1 Reverb \(on\): Decay 20, Mix 40\./ ],
	[ 'Effect two?', qa({ mode => 'effect', index => 2 }), qr/Effect 2 Flanger \(bypassed\): Rate 30\./ ],
	[ 'Effect nine?', qa({ mode => 'effect', index => 9 }), qr/The effects rack is empty\./ ],
	[ 'Effect zero?', qa({ mode => 'effect', index => 0 }), qr/^Effect 1 Reverb/ ],
	[ 'Effect by name reverb?', qa({ mode => 'effect', name => 'reverb' }), qr/Effect 1 Reverb \(on\)/ ],
	[ 'Effect by name Reverb?', qa({ mode => 'effect', name => 'Reverb' }), qr/Effect 1 Reverb/ ],
	[ 'Effect by name flanger?', qa({ mode => 'effect', name => 'flanger' }), qr/Effect 2 Flanger \(bypassed\)/ ],
	[ 'Effect by name nope?', qa({ mode => 'effect', name => 'nope' }), qr/No effect called nope is in the rack\./ ],
	[ 'Effect with no index or name?', qa({ mode => 'effect' }), qr/^Effect 1 Reverb/ ],
	[ 'Effect one again?', qa({ mode => 'effect', index => 1 }), qr/Decay 20, Mix 40/ ],
	[ 'Effect two again?', qa({ mode => 'effect', index => 2 }), qr/Rate 30/ ],
	[ 'Effect by name, spaced?', qa({ mode => 'effect', name => ' reverb ' }), qr/Effect 1 Reverb/ ],
	[ 'Effect by bogus index?', qa({ mode => 'effect', index => 'banana' }), qr/^Effect 1 Reverb/ ],
	[ 'Effect with a count?', qa({ mode => 'effect', index => 2, count => 1 }), qr/Flanger/ ],
	[ 'Effect with a timestamp?', qa({ mode => 'effect', name => 'flanger', timestamp => $now }), qr/Effect 2 Flanger/ ],
	[ 'Effect, shouted mode.', qa({ mode => ' EFFECT ', index => 1 }), qr/Effect 1 Reverb/ ],
	# subtitles, normalize (115-125)
	[ 'Are subtitles on?', qa({ mode => 'setting', setting => 'subtitles' }), qr/Subtitles are on \(existing\)\./ ],
	[ 'Subtitles again?', qa({ mode => 'setting', setting => 'subtitles' }), qr/Subtitles are on/ ],
	[ 'Subtitles with a timestamp?', qa({ mode => 'setting', setting => 'subtitles', timestamp => $now }), qr/on \(existing\)/ ],
	[ 'Subtitles, shouted setting?', qa({ mode => 'setting', setting => ' SUBTITLES ' }), qr/Subtitles are on/ ],
	[ 'Subtitles, settings mode?', qa({ mode => 'settings', setting => 'subtitles' }), qr/Subtitles are on \(existing\)\./ ],
	[ 'Subtitles one more time?', qa({ mode => 'setting', setting => 'subtitles' }), qr/Subtitles are on \(existing\)\./ ],
	[ 'Is normalization on?', qa({ mode => 'setting', setting => 'normalize' }), qr/Volume normalization is mild\./ ],
	[ 'Normalize, American spelling?', qa({ mode => 'setting', setting => 'normalization' }), qr/Volume normalization is mild\./ ],
	[ 'Normalize again?', qa({ mode => 'setting', setting => 'normalize' }), qr/normalization is mild/ ],
	[ 'Normalize with a timestamp?', qa({ mode => 'setting', setting => 'normalize', timestamp => $now }), qr/mild/ ],
	[ 'Normalize one more time?', qa({ mode => 'settings', setting => 'normalize' }), qr/Volume normalization is mild\./ ],
	# full screen and theatre (126-133)
	[ 'Is it full screen?', qa({ mode => 'setting', setting => 'fullscreen' }), qr/The picture is not full screen\./ ],
	[ 'Full screen again?', qa({ mode => 'setting', setting => 'fullscreen' }), qr/not full screen/ ],
	[ 'Full screen with a timestamp?', qa({ mode => 'setting', setting => 'fullscreen', timestamp => $now }), qr/The picture is not full screen\./ ],
	[ 'Full screen one more time?', qa({ mode => 'settings', setting => 'fullscreen' }), qr/The picture is not full screen\./ ],
	[ 'Is theatre on?', qa({ mode => 'setting', setting => 'theatre' }), qr/Theatre mode is on\./ ],
	[ 'Theatre, American spelling?', qa({ mode => 'setting', setting => 'theater' }), qr/Theatre mode is on\./ ],
	[ 'Theatre again?', qa({ mode => 'setting', setting => 'theatre' }), qr/Theatre mode is on/ ],
	[ 'Theatre one more time?', qa({ mode => 'settings', setting => 'theatre' }), qr/Theatre mode is on\./ ],
	# equalizer and video (134-145)
	[ 'Which equalizer preset?', qa({ mode => 'setting', setting => 'equalizer' }), qr/Equalizer preset: rock \(10 bands moved\), bass boost 4\./ ],
	[ 'Equalizer again?', qa({ mode => 'setting', setting => 'equalizer' }), qr/preset: rock/ ],
	[ 'Equalizer with a timestamp?', qa({ mode => 'setting', setting => 'equalizer', timestamp => $now }), qr/bass boost 4/ ],
	[ 'Equalizer, settings mode?', qa({ mode => 'settings', setting => 'equalizer' }), qr/Equalizer preset: rock/ ],
	[ 'Equalizer one more time?', qa({ mode => 'setting', setting => 'equalizer' }), qr/10 bands moved/ ],
	[ 'Equalizer, shouted setting?', qa({ mode => 'setting', setting => ' EQUALIZER ' }), qr/Equalizer preset: rock/ ],
	[ 'What video preset and quality?', qa({ mode => 'setting', setting => 'video' }), qr/Video enhancement: preset hd, quality 1080p\./ ],
	[ 'Video again?', qa({ mode => 'setting', setting => 'video' }), qr/video|Video enhancement/ ],
	[ 'Video with a timestamp?', qa({ mode => 'setting', setting => 'video', timestamp => $now }), qr/quality 1080p/ ],
	[ 'Video, settings mode?', qa({ mode => 'settings', setting => 'video' }), qr/Video enhancement: preset hd/ ],
	[ 'Video one more time?', qa({ mode => 'setting', setting => 'video' }), qr/Video enhancement: preset hd, quality 1080p\./ ],
	[ 'Video, shouted setting?', qa({ mode => 'setting', setting => ' VIDEO ' }), qr/Video enhancement/ ],
	# the whole player (146-152)
	[ 'Player status?', qa({ mode => 'status' }), qr/Playing Alpha Song by Testing Band from Testing Album; through This machine \(internal speaker\); 2 effects in the rack; queue of 6\./ ],
	[ 'Summary mode?', qa({ mode => 'summary' }), qr/Playing Alpha Song/ ],
	[ 'Player mode?', qa({ mode => 'player' }), qr/queue of 6/ ],
	[ 'Status again?', qa({ mode => 'status' }), qr/2 effects in the rack/ ],
	[ 'Status with a timestamp?', qa({ mode => 'status', timestamp => $now }), qr/through This machine/ ],
	[ 'Status, shouted mode.', qa({ mode => ' STATUS ' }), qr/Playing Alpha Song/ ],
	[ 'Status one more time?', qa({ mode => 'summary' }), qr/from Testing Album; through/ ],
	# edges (153-160)
	[ 'A mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that music question/ ],
	[ 'Volume is not a player setting.', qa({ mode => 'setting', setting => 'volume' }), qr/Volume is the sound app/ ],
	[ 'A bogus setting.', qa({ mode => 'setting', setting => 'banana' }), qr/could not read that player setting/ ],
	[ 'No setting named.', qa({ mode => 'setting' }), qr/What setting did you mean/ ],
	[ 'Settings mode with no setting?', qa({ mode => 'settings' }), qr/could not read that music question/ ],
	[ 'Next after the last track mode?', qa({ mode => 'next', index => 99 }), qr/Next in the queue: Beta Song/ ],
	[ 'Queue mode with a setting?', qa({ mode => 'queue', setting => 'subtitles' }), qr/Queue \(6 tracks\):/ ],
	[ 'Effect with a bogus name again?', qa({ mode => 'effect', name => 'zzznope' }), qr/No effect called zzznope is in the rack\./ ],
);

is(scalar @reads, 159, 'the hundred and fifty-nine music read statements are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_music_answer($args);
	my $refused = ($args->{'mode'} // '') eq 'teleport' || (($args->{'mode'} // '') eq 'settings' && !length($args->{'setting'} // ''))
		|| (($args->{'setting'} // '') =~ /^(?:volume|banana)$/ && ($args->{'mode'} // '') eq 'setting');
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ 40 commands
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

{
	my $plan = help::music_intent_plan('set the output to the kitchen speaker');
	is($plan->{'do'} // '', 'output', 'set output to kitchen plans an output');
	is($plan->{'params'}->{'output'} // '', 'kitchen.local', 'for the kitchen output');
	command('set the output to the kitchen speaker');
	$plan = help::music_intent_plan('set the speaker to server');
	is($plan->{'params'}->{'output'} // '', 'srv', 'set speaker to server names srv');
	command('set the speaker to server');
	$plan = help::music_intent_plan('use the kitchen speaker');
	is($plan->{'params'}->{'output'} // '', 'kitchen.local', 'use the kitchen speaker names it');
	command('use the kitchen speaker');
	$plan = help::music_intent_plan('send the music to the kitchen speaker');
	is($plan->{'params'}->{'output'} // '', 'kitchen.local', 'send music to kitchen names it');
	command('send the music to the kitchen speaker');
	$plan = help::music_intent_plan('play the music through the kitchen speaker');
	is($plan->{'params'}->{'output'} // '', 'kitchen.local', 'play through kitchen names it');
	command('play the music through the kitchen speaker');
	$plan = help::music_intent_plan('set the output to the zzz nowhere');
	ok(!$plan, 'an output that settles nowhere declines');
	command('decline set output nowhere');
	$plan = help::music_intent_plan('switch the output to this machine');
	is($plan->{'params'}->{'output'} // '', 'me', 'switch output to this machine names me');
	command('switch the output to this machine');

	$plan = help::music_intent_plan('turn the subtitles on');
	is($plan->{'do'} // '', 'subtitles', 'turn subtitles on plans subtitles');
	is($plan->{'params'}->{'value'} // '', 'showing', 'turned showing');
	command('turn the subtitles on');
	$plan = help::music_intent_plan('turn off the subtitles');
	is($plan->{'params'}->{'value'} // '', 'hidden', 'turned hidden');
	command('turn off the subtitles');
	$plan = help::music_intent_plan('show the captions');
	is($plan->{'params'}->{'value'} // '', 'showing', 'show captions is showing');
	command('show the captions');
	$plan = help::music_intent_plan('hide captions');
	is($plan->{'params'}->{'value'} // '', 'hidden', 'hide captions is hidden');
	command('hide captions');

	$plan = help::music_intent_plan('turn normalization on');
	is($plan->{'do'} // '', 'normalize', 'turn normalization on plans normalize');
	command('turn normalization on');
	$plan = help::music_intent_plan('disable normalization');
	is($plan->{'params'}->{'value'} // '', 'off', 'disable normalization is off');
	command('disable normalization');
	$plan = help::music_intent_plan('turn off normalize');
	is($plan->{'params'}->{'value'} // '', 'off', 'turn off normalize is off');
	command('turn off normalize');

	$plan = help::music_intent_plan('go full screen');
	is($plan->{'do'} // '', 'fullscreen', 'go full screen plans fullscreen');
	command('go full screen');
	$plan = help::music_intent_plan('exit full screen');
	is($plan->{'params'}->{'value'} // '', '0', 'exit full screen is 0');
	command('exit full screen');
	$plan = help::music_intent_plan('make the video fill the screen');
	is($plan->{'params'}->{'value'} // '', '1', 'fill the screen is 1');
	command('make the video fill the screen');

	$plan = help::music_intent_plan('switch the theatre on');
	is($plan->{'do'} // '', 'theatre', 'switch theatre on plans theatre');
	command('switch the theatre on');
	$plan = help::music_intent_plan('enter the theatre');
	is($plan->{'params'}->{'value'} // '', 'on', 'enter theatre is on');
	command('enter the theatre');
	$plan = help::music_intent_plan('leave the theatre');
	is($plan->{'params'}->{'value'} // '', 'off', 'leave theatre is off');
	command('leave the theatre');

	$plan = help::music_intent_plan('set the video preset to cinema');
	is($plan->{'do'} // '', 'video_enhance', 'set video preset plans video_enhance');
	is($plan->{'params'}->{'preset'} // '', 'cinema', 'to cinema');
	command('set the video preset to cinema');
	$plan = help::music_intent_plan('set the picture preset to hd');
	is($plan->{'params'}->{'preset'} // '', 'hd', 'picture preset to hd');
	command('set the picture preset to hd');
	$plan = help::music_intent_plan('set the quality to 720p');
	is($plan->{'params'}->{'quality'} // '', '720p', 'quality to 720p');
	command('set the quality to 720p');
	$plan = help::music_intent_plan('set the video to off');
	is($plan->{'params'}->{'preset'} // '', 'off', 'video to off is the off preset');
	command('set the video to off');

	$plan = help::music_intent_plan('set the equalizer preset to rock');
	is($plan->{'do'} // '', 'equalizer', 'set equalizer preset plans equalizer');
	is($plan->{'params'}->{'preset'} // '', 'rock', 'to rock');
	command('set the equalizer preset to rock');
	$plan = help::music_intent_plan('set the equalizer to jazz');
	is($plan->{'params'}->{'preset'} // '', 'jazz', 'equalizer to jazz');
	command('set the equalizer to jazz');
	$plan = help::music_intent_plan('boost 4000 by 3');
	is($plan->{'params'}->{'band'} // '', '4000', 'boost names the 4000 band');
	is($plan->{'params'}->{'gain'} // '', '3', 'by 3');
	command('boost 4000 by 3');
	$plan = help::music_intent_plan('cut 125 by 2');
	is($plan->{'params'}->{'gain'} // '', '-2', 'cut 125 by 2 is -2');
	command('cut 125 by 2');
	$plan = help::music_intent_plan('boost 4khz by 2');
	is($plan->{'params'}->{'band'} // '', '4000', '4khz is the 4000 band');
	command('boost 4khz by 2');

	$plan = help::music_intent_plan('bypass effect 2');
	is($plan->{'do'} // '', 'effect', 'bypass effect 2 plans effect');
	is($plan->{'params'}->{'mode'} // '', 'bypass', 'in bypass mode');
	is($plan->{'params'}->{'index'} // '', '2', 'for effect 2');
	is($plan->{'params'}->{'bypass'} // '', '1', 'bypassed');
	command('bypass effect 2');
	$plan = help::music_intent_plan('bypass 1');
	is($plan->{'params'}->{'index'} // '', '1', 'bypass 1 is effect 1');
	command('bypass 1');
	$plan = help::music_intent_plan('un-bypass effect 2');
	is($plan->{'params'}->{'bypass'} // '', '0', 'un-bypass is 0');
	command('un-bypass effect 2');
	$plan = help::music_intent_plan('remove effect 1');
	is($plan->{'params'}->{'mode'} // '', 'remove', 'remove effect 1 is a remove');
	command('remove effect 1');
	$plan = help::music_intent_plan('add reverb effect');
	is($plan->{'params'}->{'mode'} // '', 'add', 'add reverb effect is an add');
	is($plan->{'params'}->{'name'} // '', 'reverb', 'for reverb');
	command('add reverb effect');
	$plan = help::music_intent_plan('add a chorus effect');
	is($plan->{'params'}->{'name'} // '', 'chorus', 'add a chorus effect names chorus');
	command('add a chorus effect');
	$plan = help::music_intent_plan('set effect 1 mix to 40');
	is($plan->{'params'}->{'mode'} // '', 'set', 'set effect 1 mix is a set');
	is($plan->{'params'}->{'control'} // '', 'mix', 'control mix');
	is($plan->{'params'}->{'value'} // '', '40', 'to 40');
	command('set effect 1 mix to 40');

	$plan = help::music_intent_plan('seek to 50 percent');
	is($plan->{'do'} // '', 'transport', 'seek to 50 percent plans transport');
	is($plan->{'params'}->{'action'} // '', 'seek_percent', 'a percent seek');
	is($plan->{'params'}->{'percent'} // '', '50', 'to 50');
	command('seek to 50 percent');
	$plan = help::music_intent_plan('jump to 25%');
	is($plan->{'params'}->{'percent'} // '', '25', 'jump to 25%');
	command('jump to 25%');
	$plan = help::music_intent_plan('go to 75 percent');
	is($plan->{'params'}->{'percent'} // '', '75', 'go to 75 percent');
	command('go to 75 percent');

	$plan = help::music_intent_plan('play the testingsong');
	ok(!$plan, 'a named-track play declines (play_music owns it)');
	command('decline play the named track');
	$plan = help::music_intent_plan('turn the volume up');
	ok(!$plan, 'a volume command declines (the sound app owns it)');
	command('decline turn the volume up');
}

is(scalar(@reads) + scalar(@commands), 200, 'two hundred music statements in all');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'music_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds music_query');
like($tool->{'desc'} // '', qr/what comes next/, 'its words name the queue');
ok($tool && ($tool->{'args'} // {})->{'setting'}, 'it takes a setting');
my ($fallback) = grep { ($_->{'name'} // '') eq 'music_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('music_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/music_query'}, 'action_37737', 'the music route names its action');
ok(defined &main::Manager::action_37737, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/music_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'music_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/music_query => \{ path => '\/manager\/help\/music_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?music_query/s, 'programs treat it as a read, no confirmation');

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
my $c = $controller->('/manager/help/music_query');
$c->req->url->query({ mode => 'now_playing', timestamp => $now });
&main::Manager::action_37737($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/Alpha Song/, 'with the playing track');

$c = $controller->('/manager/help/music_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37737($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

# The Guide's read-back prefers what is actually on screen over the saved
# intent, so a failed fullscreen leave cannot read as windowed.
{
	my $live = 0;
	local *subs::cache_get = sub {
		my ($params) = @_;
		if (($params->{'context'} // '') eq 'player') {
			return { state => 1, file => $files[0], title => 'Alpha Song',
				type => 'audio', currentTime => 0, duration => 100,
				muted => 0, fullscreen => 1 - $live, fullscreen_live => $live };
		}
		return {};
	};
	my $st = subs::guide_music_answer({ mode => 'setting', setting => 'fullscreen' });
	like($st->{'speech'} // '', qr/not full screen/,
		 'the player cache fullscreen reflects the live state over the saved intent');
	$live = 1;
	$st = subs::guide_music_answer({ mode => 'setting', setting => 'fullscreen' });
	like($st->{'speech'} // '', qr/The picture is full screen\./,
		 'and a still-live fullscreen is reported even when the intent says windowed');
}

done_testing();
