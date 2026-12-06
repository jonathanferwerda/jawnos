# tests-for: lib/JawnOS/Domain/Intro.pm perl/Music/07_song_maker.pl perl/Music/08_music_routes.pl public/js/music.js templates/apps/video/markup.html.ep templates/apps/video/script.html.ep templates/apps/video/style.html.ep perl/help/topics_apps.pl
# covers:    A show's introduction window: a titled chapter, the person's taught
#            loop points, or the season's learned audio. The player shows a
#            Skip Intro button from three seconds before the window to three
#            seconds before its end, and the button seeks to the end. The
#            server route stores a taught window per file and queues the
#            season's audio detector.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Intro.pm";

# --- chapter-driven window ---------------------------------------------------
my $chapters = {
	chapters => [
		{ start_time => '0.000000', end_time => '42.500000', tags => { title => 'Cold Open' } },
		{ start_time => '42.500000', end_time => '82.250000', tags => { title => 'Opening Credits' } },
		{ start_time => '82.250000', end_time => '500.000000', tags => { title => 'The Doctor' } },
	],
};
my $intro = subs::music_intro_from_chapters($chapters);
ok($intro, 'a chapter named Opening Credits is the intro');
is($intro->{'start'}, 42.5, 'and its start is the chapter start');
is($intro->{'end'}, 82.25, 'and its end is the chapter end');
is($intro->{'source'}, 'chapter', 'the source says chapter');

my $tagged = subs::music_intro_from_chapters({ chapters => [
	{ start_time => 10, end_time => 50, tags => { title => 'Something', intro => '1' } },
]});
is($tagged->{'start'}, 10, 'an intro tag needs no title');
is($tagged->{'end'}, 50, 'and carries the chapter end');

is(subs::music_intro_from_chapters({ chapters => [
	{ start_time => 0, end_time => 60, tags => { title => 'Chapter 01' } },
]}), undef, 'a generic chapter is not an introduction');

# --- the two accepted shapes -------------------------------------------------
my $normal = subs::music_intro_normalise({ start_time => 12, end_time => 48 }, 'audio');
is($normal->{'start'}, 12, 'start_time is accepted');
is($normal->{'end'}, 48, 'end_time is accepted');
is($normal->{'source'}, 'audio', 'the source is carried');
is(subs::music_intro_normalise({ start => 40, end => 42 }, 'manual'), undef,
	'a two-second window is refused');

# --- stable folder/file keys -------------------------------------------------
my $a = subs::music_intro_key('/home/jawn/Videos/Doctor Who/Season 4');
my $b = subs::music_intro_key('/home/jawn/Videos/Doctor Who/Season 4');
my $c = subs::music_intro_key('/home/jawn/Videos/Doctor Who/Season 5');
like($a, qr/^[0-9a-f]{25}$/, 'a path has a 25-character key');
is($a, $b, 'the same path gives the same key');
isnt($a, $c, 'another season gives another key');

# --- the button, its window, and its seek ------------------------------------
my $js = read_file("$root/public/js/music.js");
like($js, qr/function musicIntroFor\(entry\)/, 'music.js reads the window from the queue entry');
like($js, qr/now >= intro\.start - 3 && now < intro\.end - 3/,
	'it shows three seconds before the start and hides three before the end');
like($js, qr/function musicIntroSeek\(\)/, 'the button has a seek');
like($js, qr/musicTransportLocal\('seek_percent'/,
	'a local seek uses the player transport');
like($js, qr/musicRemoteSend\('seek_percent'/,
	'a remote seek goes to the controlled machine');
like($js, qr/action: 'detect'/, 'the client asks for the season detector');
like($js, qr/function musicIntroPoll/, 'and polls the entry until the window arrives');
like($js, qr/timeupdate\.jawnos_intro seeked\.jawnos_intro/,
	'the window follows the element clock');
like($js, qr/\.music_use_intro/, 'the loop points can teach this file');
like($js, qr/\.music_forget_intro/, 'and the window can be forgotten');

my $markup = read_file("$root/templates/apps/video/markup.html.ep");
like($markup, qr/id="<%= \$miss %>_skip_intro"/, 'the music markup carries the button');
like($markup, qr/music_use_intro/, 'and the teach control');
like($markup, qr/music_forget_intro/, 'and the forget control');

my $style = read_file("$root/templates/apps/video/style.html.ep");
like($style, qr/\.music_skip_intro \{[^}]*position:\s*absolute;[^}]*bottom:\s*128px;/,
	'the pill floats above the bar');
like($style, qr/\.music_skip_intro\.shown \{ display: inline-block; \}/,
	'a class shows it');
like($style, qr/\.music_chapters\.intro_shown \{[^}]*max-width:\s*calc\(100% - 210px\);/,
	'the chapter strip leaves the pill its corner');

my $script = read_file("$root/templates/apps/video/script.html.ep");
like($script, qr/musicIntroRefresh\(bar_clock\.currentTime\)/,
	'the one-second bar clock refreshes the window');

# --- the server -------------------------------------------------------------
my $song_maker = read_file("$root/perl/Music/07_song_maker.pl");
like($song_maker, qr/music_intro_lookup\(\$f, \$f->\{'info'\}\)/,
	'the probe looks the window up');
like($song_maker, qr/\$entry->\{'intro'\} = \$f->\{'intro'\}/,
	'the manifest entry carries it');

my $routes = read_file("$root/perl/Music/08_music_routes.pl");
like($routes, qr!post\('/music/intro'!, 'the intro route exists');
like($routes, qr/music_intro_detect_status\(\$folder, \$file, \$force\)/,
	'detect reads the richer season-scan status');
like($routes, qr/music_intro_forget\(\$folder, \$file\)/,
	'clear forgets the file');
like($routes, qr/my \$folder = dirname\(\$file\);/,
	'the file, not the client, names the folder');
unlike($routes, qr/\$c->param\('folder'\)/, 'no client folder is trusted');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/'Skip Intro'/, 'the help names the button');
like($help, qr/'Use loop as intro'/, 'and the way to teach it');
like($help, qr/three seconds before the introduction starts/,
	'and explains the window');

done_testing();
