# tests-for: public/js/music.js perl/help/topics_apps.pl
# covers:    A Skip Intro pill that stays through the whole intro and appears
#            when the person seeks into it, the engine clock's seek refresh, and
#            a season status re-read that pulls a stale queue entry after an
#            external seed.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $js = read_file("$root/public/js/music.js");

like($js, qr/now >= intro\.start - 3 && now < intro\.end\)/,
	'the pill stays through the end of the intro');
unlike($js, qr/now >= intro\.start - 3 && now < intro\.end - 3\)/,
	'the old three-second tail is gone from the prompt window');
like($js, qr/function musicIntroBindClock\(\)/, 'the engine clock has a seek binder');
like($js, qr/seeked\.jawnos_intro/, 'a seek refreshes the window');
like($js, qr/Date\.now\(\) - checked\) < 30000/,
	'the season status is re-read after half a minute');
like($js, qr/var musicIntroRefetched = \{\}/, 'a stale entry is pulled once');
like($js, qr/if \(learned && !musicIntroFor\(entry\) && !musicIntroRefetched\[key\]\)/,
	'a learned season with no window pulls the entry');
like($js, qr/musicTrackEnrich\(key, function \(\) \{ musicRepaintCurrent\(\); \}, true\)/,
	'the pull is a forced details read');
like($js, qr/\$\(document\)\.on\('click', '\.media_tools_toggle'/,
	'opening More tools re-reads the season');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/stays until the intro ends/,
	'the help says the pill stays to the end');
like($help, qr/whenever you seek into the introduction/,
	'and that a seek into it shows the pill');

done_testing();
