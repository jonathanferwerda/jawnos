# tests-for: public/js/music.js
# covers: closing the last Music window, or unloading the page, ends the open
#         play with a beacon, so the appointment does not stay in start mode.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $music = read_file("$root/public/js/music.js");

my ($beacon) = $music =~ /(function musicPlaySessionBeacon\(\) \{.*?\n\})/s;
ok($beacon, 'the close beacon is defined');
like($beacon, qr/if \(!tree \|\| !tree\._play_session\) \{ return; \}/,
	'with no open session it does nothing');
like($beacon, qr/var session = tree\._play_session;\s*\n\s*tree\._play_session = null;/,
	'the session is taken before it is sent');
like($beacon, qr/navigator\.sendBeacon\('\/manager\/reset', body\)/,
	'the stop travels by beacon, which survives an unload');
like($beacon, qr/type: 'stop',\s*\n\s*account: 'gallery',\s*\n\s*source: 'music',/,
	'it closes the gallery media appointment');
like($beacon, qr/pos_s: isFinite\(session\.pos\) \? session\.pos : 0,/,
	'it carries the high-water position');
like($beacon, qr/\$\.post\('\/manager\/reset', fields\)/,
	'and falls back to an ordinary post when there is no beacon');

like($music, qr/musicAudioClose\(\);\s*\n\s*musicPlaySessionBeacon\(\);/,
	'closing the last Music window ends the play');
like($music, qr/if \(!e\.originalEvent \|\| !e\.originalEvent\.persisted\) \{ musicPlaySessionBeacon\(\); \}/,
	'a real page unload ends it, while a bfcache park leaves it open');

my ($writer) = $music =~ /(function musicAppointmentWriter\(type,mute\) \{.*?\n\tvar same_open =)/s;
ok($writer, 'the appointment writer is defined');
like($writer, qr/if \(!filename\) \{ return musicData; \}/,
	'a start with no current entry posts nothing, instead of filing an empty-app row over the open session');

done_testing();
