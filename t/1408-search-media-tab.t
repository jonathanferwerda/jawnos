# tests-for: perl/language/ templates/apps/search.html.ep public/js/manager/search.js perl/help/topics_features.pl
# covers:    the Search window's Media tab: what you have watched and played,
#            its plays / watched / last / usual month and time, and playing a
#            result in Music rather than opening it as an app.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $tpl  = read_file("$root/templates/apps/search.html.ep");
my $js   = read_file("$root/public/js/manager/search.js");
my $help = read_file("$root/perl/help/topics_features.pl");

# --- the tab is there, between Apps and Web, always ------------------------
like($tpl, qr/data-tab="apps"[\s\S]*?data-tab="media"[\s\S]*?data-tab="web"/,
	'the Media tab sits between Apps and Web');
like($tpl, qr/data-tab="media"[\s\S]{0,80}?&subs::lang\('search\.media'\)/,
	'and is labelled from the search.media key');

# --- the core label exists in every shipped language ------------------------
for my $f (sort glob("$root/perl/language/*.pl")) {
	my $lang = read_file($f);
	like($lang, qr/'search\.media'\s*=>/, "$f carries search.media");
}

# --- the tab is remembered and painted like the others ----------------------
like($js, qr/tab === 'media'/, 'storedTab accepts media');
like($js, qr/toggleClass\('media_mode', state\.tab === 'media'\)/,
	'markTabs paints the media_mode class');
like($js, qr/tab !== 'all' && tab !== 'apps' && tab !== 'media' && tab !== 'web'/,
	'recentSave keeps a media search');

# --- the Media branch asks the media endpoint, only on that tab -------------
like($js, qr/if \(tab === 'media'\) \{[\s\S]*?\/manager\/search\/media[\s\S]*?if \(tab === 'all'\)/,
	'the media branch fetches /manager/search/media before the All branch');
like($js, qr/\/manager\/search\/media', \{ search: q, device_uuid: deviceUuid\(\) \}/,
	'with the words and the screen named, like the Apps branch');
my ($media_block) = $js =~ /(if \(tab === 'all'\) \{.*?)(?=\n\t\tif \(tab === 'web'\))/s;
ok(defined $media_block && $media_block !~ m{/manager/search/media},
	'the All tab does not call the media endpoint');

# --- a row names the file and what the house learned about it ---------------
like($js, qr/function mediaRow\(entry\)/, 'media results have their own row builder');
like($js, qr/search_app_media/, 'drawn as .search_app_media rows');
like($js, qr/search_app_icon/, 'with the shared row icon');
like($js, qr/function mediaSnippet\(entry\)/, 'and a snippet built from the stats');
for my $word (qw(plays watched last mostly)) {
	like($js, qr/T\('\Q$word\E'\)/, "the snippet says $word through jawnosT");
}
for my $phrase ('at night', 'in the morning', 'in the afternoon', 'in the evening') {
	like($js, qr/T\('\Q$phrase\E'\)/, "the time of day can be $phrase");
}
like($js, qr/entry\.tod_min/, 'the time of day reads tod_min');
like($js, qr/entry\.month/, 'the usual month reads month');
like($js, qr/entry\.frac/, 'how much was watched reads frac');
like($js, qr/entry\.last/, 'when it was last played reads last');
like($js, qr/entry\.plays/, 'how often reads plays');

# --- a video's picture is its thumb, as Gallery draws it --------------------
like($js, qr/mp4|mkv|webm|mov/, 'a video file is recognised by extension');
like($js, qr{/file_open\?file=' \+ encodeURIComponent\(file\) \+ '&app=music&thumb=ya&timestamp='},
	'a video row asks /file_open for its thumb');
like($js, qr/entry\.icon/, 'a non-video row keeps the icon the server sent');

# --- empty states in the house's own words -----------------------------------
like($js, qr/Type to search what you have watched and played/,
	'an empty Media tab hints what it searches');
like($js, qr/Nothing watched or played matches/,
	'an empty result says so');

# --- pressing a row plays it in Music, never as a pseudo-app ----------------
like($js, qr/on\('click', '\.search_app_media'/, 'a media row has its own click');
like($js, qr/musicPlayFiles\(\[file\]\)/, 'and plays the file through Music');
like($js, qr/jawnosSearchOpen\('music'\)/, 'falling back to opening Music');
my ($click) = $js =~ /(\$\(document\)\.on\('click', '\.search_app_media'.*?\n\t\}\);)/s;
ok(defined $click && $click !~ /jawnosSearchOpen\(app\)/,
	'the media click never opens the row as an app');

# --- the guide says it --------------------------------------------------------
my ($topic) = $help =~ /(\$topic\{'search'\} = \{.*?\n\t\};)/s;
ok(defined $topic, 'the search help topic is readable');
like($topic, qr/'Media'/, 'the topic lists the Media control');
like($topic, qr/The Media tab searches what you have watched and played/,
	'and names what the tab searches');
like($topic, qr/how many times you played it/, 'and the plays it shows');
like($topic, qr/percentage watched/, 'and how much was watched');
like($topic, qr/month you mostly play it in/, 'and the usual month');
like($topic, qr/time of day you usually play it/, 'and the usual time of day');
like($topic, qr/Press a result to play it/, 'and that pressing plays it');
like($topic, qr/verified => '2026-12-13'/, 'vetted against this tab');

done_testing();
