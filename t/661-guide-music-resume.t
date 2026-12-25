# tests-for: public/js/manager/help/01_music_speech.js public/js/manager/help.js public/js/music.js perl/help.pl
# covers:    A bare "play music" (or something/anything/more) while the Music
#            window already holds a track is a resume, not a library search for
#            the word. helpPlayMusic reads the player's own transport state,
#            resumes the loaded track through the app's transport, polls the
#            state for proof, and asks what to play when nothing is loaded. A
#            named query still searches /manager/help/music. The help.js wrapper
#            forwards the truthful result and records a verified resume on the
#            turn. Static only: no browser.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root  = repo_root();
my $music = read_file("$root/public/js/manager/help/01_music_speech.js");
my $help  = read_file("$root/public/js/manager/help.js");
my $player = read_file("$root/public/js/music.js");
my $intent = read_file("$root/perl/help.pl");

# ---------------------------------------------------------- the generic guard
like( $music, qr/\^\(\?:the music/, 'the generic guard is anchored at the start' );
like( $music,
	qr{the music\|some music\|a thing\|music\|something\|anything\|stuff\|it\|that\|this\|more\)\$/i},
	'the generic list covers every bare play word, anchored and case-insensitive' );
like( $music, qr/if \(generic\.test\(q\)\) \{ helpMusicResume\(q, cb\); return; \}/,
	'a generic query takes the resume path and returns before the search' );

# ------------------------------------------------------- read then resume it
like( $music, qr{\$\.get\('/manager/music/transport_state'},
	'the resume path reads the player state' );
like( $music, qr!\$\.post\('/manager/music/transport', \{ action: 'play' \}!,
	'the resume POSTs play to the app transport, not a library search' );
like( $music, qr/verified: true/, 'a proven resume is marked verified' );
like( $music, qr/\+\+tries >= 6/, 'the state is polled at most six times' );
like( $music, qr/setTimeout\(poll, 250\)/, 'each poll waits 250 ms' );

# --------------------------------------------------------------- the answers
like( $music, qr/'Already playing ' \+ label/,
	'a track already playing is named, not searched again' );
like( $music, qr/'Resumed ' \+ \(s2\.title \|\| s2\.file \|\| label\)/,
	'a resumed track is named from the read-back state' );
like( $music, qr/Nothing is loaded to resume\. What should I play\?/,
	'an empty player asks what to play instead of searching' );
like( $music, qr/I asked the player to play, but it stayed paused\. Try again\./,
	'a resume that never proves playing is reported honestly' );
like( $music, qr/I could not read the player\. Try again, or open Music and check it\./, 'a failed state read is reported honestly' );
like( $music, qr/I could not resume the music\. Try again, or open Music and check it\./, 'a failed transport POST is reported honestly' );

# ------------------------------------------------- the local transport accepts it
# "Play music" is a transport `play`; "resume music" is a transport `resume`.
# The server planner emits both, and musicTransportRun handles both, but the
# local entry point's whitelist once omitted `resume` and returned before the
# player ever saw it. The chapter steps had the same gap. Pin the list to the
# actions the handler actually implements.
like( $intent, qr/\(\?:resume\|unpause\)/, 'the server planner parses a resume' );
like( $intent, qr/chapter_next/, 'the server planner names a chapter step' );
like( $player, qr/pause\|resume\|toggle/,
	'the player transport whitelist includes resume' );
like( $player, qr/chapter_next\|chapter_prev/,
	'the player transport whitelist includes the chapter steps' );
like( $player, qr/action == 'resume'/, 'the player transport has a resume branch' );
like( $player, qr/action == 'chapter_next' \|\| action == 'chapter_prev'/,
	'the player transport has the chapter branches' );

# ------------------------------------------------- named searches are intact
like( $music,
	qr!\$\.get\('/manager/help/music', \{ q: q, shuffle: shuffle \? 1 : 0, add: add \? 1 : 0 \}!,
	'a named query still searches the music library' );
like( $music, qr/'Playing ' \+ r\.title \+ '\.'/, 'a named match still answers with the title' );

# ------------------------------------------------- the help.js wrapper
like( $help, qr/function \(obs, friendly, result\)[\s\S]*?cb\(obs, friendly, result \|\| \{ ok: !!friendly \}\);/,
	'the play_music wrapper forwards a third result when one is supplied' );
like( $help,
	qr/result\.verified && turn\) \{ helpTurnOutcome\(turn, \{ ok: 1, outcome: 'verified' \}\);/,
	'a verified resume is recorded as a turn success' );

done_testing();
