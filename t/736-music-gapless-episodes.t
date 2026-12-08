# tests-for: public/js/music.js templates/apps/music/audio.html.ep perl/help/topics_apps.pl perl/Music/04_music_websockets.pl lib/JawnOS/Video/Engine.pm
# covers:    The opt-in Gapless episodes setting beside Crossfade. The Audio
#            drawer carries the control, the player cache remembers it, a push
#            applies it, and the help names it. The episode handoff itself is
#            built on the engine's queued `switch when:"end"` and the audio
#            engine's placed clips; this test pins the setting that arms it.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $js   = read_file("$root/public/js/music.js");
my $tpl  = read_file("$root/templates/apps/music/audio.html.ep");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $route = read_file("$root/perl/Music/04_music_websockets.pl");
my $engine = read_file("$root/lib/JawnOS/Video/Engine.pm");

like($tpl, qr/id="music_gapless_episodes"/, 'the Audio drawer has the control');
like($tpl, qr/for="music_gapless_episodes"/, 'with a label bound to it');
like($js, qr/var music_gapless_episodes = 0;/, 'the player keeps the setting');
like($js, qr/setting == 'gapless_episodes'/, 'a pushed setting applies');
like($js, qr/music_gapless_episodes = pd\.gapless_episodes \? 1 : 0;/,
	'the player cache restores it');
like($js, qr/gapless_episodes: music_gapless_episodes,/, 'and saves it');
like($js, qr/musicGaplessEpisodesSave\(\);/, 'a change is written to the machine');
like($js, qr/setting: 'gapless_episodes'/, 'through the settings writer');
like($help, qr/'Gapless episodes'/, 'the help lists the control');
like($help, qr/Gapless episodes, beside Crossfade/, 'and explains the handoff');

# --- the handoff behind the control -----------------------------------------
like($route, qr/sub music_video_audio_episode_clips/, 'the route places the next episode audio');
like($route, qr/music_video_audio_master_cached\(\$st->\{'next'\}\{'path'\}\)/, 'both episodes must be extracted and cached');
like($route, qr/video_engine_switch/, 'the route queues the video cut');
like($route, qr/when   => 'end'/, 'at the current episode end');
like($route, qr/type     => 'program'/, 'and tells the player when the cut lands');
like($route, qr/program_generation/, 'by watching the engine program generation');
like($engine, qr/sub video_engine_switch/, 'the engine client offers the switch');
like($js, qr/next: musicVideoGaplessNext\(\)/, 'the hello carries the next episode');
like($js, qr/d\.type == 'program'/, 'the player handles the program frame');
like($js, qr/m\.program_start = start > 0/, 'and keeps the episode offset');
like($js, qr/musicVideoProgramStart\(\)/, 'which every seek adds back');

done_testing();
