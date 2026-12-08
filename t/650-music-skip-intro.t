# tests-for: lib/JawnOS/Domain/Intro.pm perl/Music/07_song_maker.pl perl/Music/08_music_routes.pl public/css/universal.css public/js/music.js templates/apps/video/markup.html.ep templates/apps/video/script.html.ep templates/apps/video/style.html.ep perl/help/topics_apps.pl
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
like($js, qr/now >= intro\.start - 3 && now < intro\.end/,
	'it shows three seconds before the start and stays until the end');
like($js, qr/function musicIntroSeek\(\)/, 'the button has a seek');
like($js, qr/musicTransportLocal\('seek_(?:percent|time)'/,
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
like($markup, qr/id="<%= \$miss %>_skip_credits" class="music_skip_credits/, 'the markup carries the credits button');
like($markup, qr/id="<%= \$miss %>_use_credits"[^>]*class="music_intro_teach music_use_credits/, 'and its teach control');
like($markup, qr/id="<%= \$miss %>_forget_credits"[^>]*class="music_intro_teach music_forget_credits/, 'and its forget control');

my $style = read_file("$root/templates/apps/video/style.html.ep");
like($style, qr/\.music_skip_intro,\s*\.music_skip_credits \{[^}]*position:\s*absolute;[^}]*padding:\s*12px 22px;[^}]*font-size:\s*16px;[^}]*line-height:\s*1\.2;[^}]*white-space:\s*nowrap;/,
	'the pills float above the bar and fit their text');
like($style, qr/\.music_skip_intro \{\s*bottom:\s*128px;\s*\}/, 'the intro pill sits above the bar');
like($style, qr/\.music_skip_credits \{\s*bottom:\s*196px;\s*\}/, 'the credits pill sits above the intro pill');
like($style, qr/\.music_skip_intro\.shown,\s*\.music_skip_credits\.shown \{ display: inline-flex; align-items: center; justify-content: center; \}/,
	'a class shows either pill and centres its label');
like($style, qr/\.music_chapters\.intro_shown \{[^}]*max-width:\s*calc\(100% - 210px\);/, 'the chapter strip leaves the pill its corner');
like($style, qr/\.music_intro_teach\.music_forget_credits \{ display: none; \}/, 'the credits forget control starts hidden');
like($style, qr/\.music_intro_teach\.music_forget_credits\.shown \{ display: inline-flex; align-items: center; justify-content: center; \}/, 'and appears when a window exists');

my $universal = read_file("$root/public/css/universal.css");
like($universal, qr/button \{[^}]*height: auto;[^}]*min-height: 30px;[^}]*box-sizing: border-box;[^}]*line-height: 1\.2;/,
	'a button grows to its text instead of a fixed height');

my $script = read_file("$root/templates/apps/video/script.html.ep");
like($script, qr/musicIntroRefresh\(bar_clock\.currentTime\)/, 'the one-second bar clock refreshes the window');
like($script, qr/vidOn\('click','#<%= \$miss %>_add',[\s\S]*?if \(\$source eq 'music'\)[\s\S]*?musicMarkToggle\(v\.currentTime\)/,
	'Drop a mark writes a persistent mark for a music video');

# --- credits, marks and absolute seeks --------------------------------------
like($js, qr/function musicWindowFor\(entry, kind\)/, 'one reader serves both windows');
like($js, qr/function musicIntroFor\(entry\) \{ return musicWindowFor\(entry, 'intro'\); \}/,
	'the intro wrapper is the intro kind');
like($js, qr/function musicCreditsFor\(entry\) \{ return musicWindowFor\(entry, 'credits'\); \}/,
	'the credits wrapper is the credits kind');
like($js, qr/function musicCreditsButton\(\)/, 'the credits button has a reader');
like($js, qr/function musicCreditsSeek\(\)/, 'and a seek');
like($js, qr/function musicCreditsAutoSkip/, 'AutoSkip skips the credits too');
like($js, qr/now >= credits\.start - 3 && now < credits\.end/,
	'it shows three seconds before the credits');
like($js, qr/\.music_use_credits/, 'the loop points can teach the credits');
like($js, qr/\.music_forget_credits/, 'and the credits can be forgotten');
like($js, qr/kind: 'credits'/, 'the credits set and clear name their kind');
like($js, qr/seek_time/, 'the transport takes an absolute time');
like($js, qr/musicTransportLocal\('seek_time', \{ time: end/, 'the intro and credits seek by time');
like($js, qr/musicVideoMseSeek\(end\)/,
	'the engine-primary clock also gets the intended second, not a clamped read-back');
like($js, qr/var engine = \(typeof musicVideoPrimary == 'function' && musicVideoPrimary\(\)/,
	'and the engine seek is only asked of the primary engine stream');
like($js, qr/function musicChapterList\(entry\)/, 'marks join the chapter list');
like($js, qr/function musicMarkToggle\(seconds\)/, 'a mark can be toggled');
like($js, qr/mark_action: found \? 'remove' : 'add'/, 'a nearby mark is removed');
like($js, qr/&position=/, 'a mark thumbnail asks by position');
like($js, qr/'\|' \+ chapters\.length \+ '\|' \+ marks\.length/, 'a new mark changes the strip signature');
like($js, qr/entry\.marks = r\.marks \|\| \[\]/, 'the answer replaces the mark list');

# --- the server -------------------------------------------------------------
my $song_maker = read_file("$root/perl/Music/07_song_maker.pl");
like($song_maker, qr/music_intro_lookup\(\$f, \$f->\{'info'\}\)/,
	'the probe looks the window up');
like($song_maker, qr/\$entry->\{'intro'\} = \$f->\{'intro'\}/,
	'the manifest entry carries it');

my $routes = read_file("$root/perl/Music/08_music_routes.pl");
like($routes, qr!post\('/music/intro'!, 'the intro route exists');
like($routes, qr/music_intro_detect_status\(\$folder, \$file, \$force, \$credits_only, \$chapters\)/,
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
