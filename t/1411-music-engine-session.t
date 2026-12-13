# tests-for: public/js/music.js
# covers: the play appointment follows what is really playing - the browser
#         element, the engine overlay (video primary), or the audio stream -
#         so an engine-driven play opens a row and an engine end closes it,
#         while a pause leaves the row open.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $music = read_file("$root/public/js/music.js");

my ($alive) = $music =~ /(function musicPlaybackAlive\(\) \{.*?\n\})/s;
ok($alive, 'musicPlaybackAlive is defined');
like($alive, qr/music_video_mse\.active && music_video_mse\.overlay/,
	'the engine overlay is checked');
like($alive, qr/if \(music_video_mse\.primary\) \{\s*\n\s*return !!music_video_want_play && !music_video_mse\.overlay\.paused && !music_video_mse\.overlay\.ended;/,
	'a primary overlay counts as playing on its own play intent and clock');
like($alive, qr/var original = music_video_mse\.original;\s*\n\s*if \(original && !original\.paused && !original\.ended\) \{ return true; \}/,
	'the element behind a non-primary engine counts too');
like($alive, qr/musicStream\.active && !musicStream\.paused/,
	'the audio stream the engine drives counts as playing');
like($alive, qr/return !!\(tree && tree\.sound && !tree\.sound\.paused && !tree\.sound\.ended\);/,
	'and the plain browser element remains the fallback');

my ($reconcile) = $music =~ /(function musicSessionReconcile\(active\) \{.*?\n\})/s;
ok($reconcile, 'musicSessionReconcile is defined');
like($reconcile, qr/if \(ended && tree\._play_session\) \{ musicPlaySessionStop\(\); return; \}/,
	'an engine that reached its end closes the row');
like($reconcile, qr/if \(!file \|\| !musicPlaybackAlive\(\)\) \{ return; \}/,
	'a pause or a missing track leaves the row as it is');
like($reconcile, qr/if \(!tree\._play_session\) \{ musicAppointmentWriter\('start'\); return; \}/,
	'a play with no session opens one');
like($reconcile, qr/if \(tree\._play_session\.file && tree\._play_session\.file != file\) \{\s*\n\s*musicPlaySessionStop\(\);\s*\n\s*musicAppointmentWriter\('start'\);/,
	'a hand-over to another file closes the old row and opens the new one');
like($music, qr/if \(typeof musicSessionReconcile == 'function'\) \{ musicSessionReconcile\(active\); \}/,
	'the once-a-second tick reconciles the row with the player');

done_testing();
