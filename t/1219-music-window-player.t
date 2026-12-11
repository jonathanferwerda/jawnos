# tests-for: public/js/music.js
# covers:    One player per Music window. Each `.wind[app=music]` gets its own
#            player slot holding its queue, media element and decoded clocks;
#            `musicWindowBind` swaps the working names to that slot, every media
#            and timer callback rebinds its window, lookups are scoped with
#            `musicPick`, and closing one window stops only that player. The one
#            remote/LiveKit session, the MSE engine and the server caches stay
#            on the front window.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $js = read_file("$FindBin::Bin/../public/js/music.js");

# --- the slot and its swap --------------------------------------------------
like($js, qr/function musicWindowNewPlayer\(\)/, 'a later window can build its own player');
like($js, qr/function musicWindowLegacyPlayer\(\)/, 'the first window adopts the live singletons');
like($js, qr/function musicWindowCapturePlayer\(p\)/, 'the working state is captured into a slot');
like($js, qr/function musicWindowApplyPlayer\(p\)/, 'and applied back to the working names');
like($js, qr/function musicWindowBind\(id\)/, 'one bind entry point');

my ($new_player) = $js =~ /(function musicWindowNewPlayer\(\)\s*\{.*?\n\})/s;
ok(defined $new_player, 'musicWindowNewPlayer is readable');
like($new_player // '', qr/tree: \{ files: null, songs: \[\], past_songs: \[\], all_songs: \[\], songs_by_key: \{\}, signature: '', manifest_entries: null, manifest: false, seek: 0, song_id: 0, current_track: '', sound: null, lastCache: 0 \}/,
	'a new slot starts with its own empty tree and element');

my ($bind) = $js =~ /(function musicWindowBind\(id\)\s*\{.*?\n\})/s;
ok(defined $bind, 'musicWindowBind is readable');
like($bind // '', qr/musicWindowCapturePlayer\(musicWindows\[prev\]\.player\)/,
	'it captures the window it is leaving');
like($bind // '', qr/slot\.player = musicWindowNewPlayer\(\)/,
	'a later window gets fresh clocks and a fresh tree, never the first window\'s');
like($bind // '', qr/musicWindowApplyPlayer\(slot\.player\)/,
	'and the working names point at that slot');
like($bind // '', qr/musicWindowMarkBound\(id\)/, 'the render is marked as initialised');

# --- resolution uses the element, not a stale mark -------------------------
like($js, qr/function musicWindowIsFresh\(id\)/, 'a window is fresh when its #music node is not the bound one');
my ($resolve) = $js =~ /(function musicWindowResolve\(el\)\s*\{.*?\n\})/s;
ok(defined $resolve, 'musicWindowResolve is readable');
like($resolve // '', qr/musicWindowIsFresh\(id\)/,
	'a re-render is found by node identity, so a cached mark cannot hide it');

# --- a window's own element and scoped lookups ------------------------------
like($js, qr/function musicPick\(selector\)/, 'every inner lookup has a window scoper');
like($js, qr/function musicMediaEl\(\)/, 'and the media element is resolved from the window');
my ($media) = $js =~ /(function musicMediaEl\(\)\s*\{.*?\n\})/s;
ok(defined $media, 'musicMediaEl is readable');
like($media // '', qr/\$w\.find\('\[id="music_theatre"\]'\)/, 'the element comes from this window\'s theatre');
like($media // '', qr/el\.className = 'media_out music_window_media'/, 'a window without one gets its own element');

my ($maker) = $js =~ /(function mediaMaker\(data\)\s*\{.*?\n\})/s;
ok(defined $maker, 'mediaMaker is readable');
like($maker // '', qr/var win_id = musicWindowCurrent;/, 'a load remembers the window it belongs to');
like($maker // '', qr/var in_window = function \(fn\) \{/, 'and wraps its handlers in a rebind');
like($maker // '', qr/tree\.sound = \(typeof musicMediaEl == 'function' \? musicMediaEl\(\)/,
	'it plays this window\'s element, not the first #video');
like($maker // '', qr/tree\.sound\.onended = in_window\(function\(\) \{/,
	'the end handler runs in its own window');
like($maker // '', qr/interval = setInterval\(in_window\(function\(\)\{/,
	'and so does the display interval');

my ($graph) = $js =~ /(function musicAudioGraph\(\)\s*\{.*?\n\})/s;
ok(defined $graph, 'musicAudioGraph is readable');
like($graph // '', qr/var el = \(typeof musicMediaEl == 'function' \? musicMediaEl\(\)/,
	'the shared graph captures this window\'s source');
like($graph // '', qr/if \(musicWindowIsActive\(musicWindowCurrent\)\) \{ musicAheadRetarget\(\); \}/,
	'the shared remote read-ahead follows the front window only');

# --- the clocks and timers belong to the slot ------------------------------
like($js, qr/zero: clone\(d\.zero\), ahead: clone\(d\.ahead\), gapless: clone\(d\.gapless\), bufferCross: clone\(d\.bufferCross\)/,
	'the decoded clocks, read-ahead and splice are cloned per window');
like($js, qr/var ahead_tick_win = musicWindowCurrent;/, 'the ahead poll rebinds its window');
like($js, qr/var gapless_win = musicWindowCurrent;/, 'the gapless poll rebinds its window');
like($js, qr/var zero_win = musicWindowCurrent;/, 'the zero splice timer rebinds its window');
like($js, qr/var subtitle_win = musicWindowCurrent;/, 'the subtitle overlay rebinds its window');

# --- one window closes, not the page ---------------------------------------
like($js, qr/function musicWindowStopPlayer\(id\)/, 'one player can be stopped on its own');
my ($stop) = $js =~ /(function musicWindowStopPlayer\(id\)\s*\{.*?\n\})/s;
ok(defined $stop, 'musicWindowStopPlayer is readable');
like($stop // '', qr/delete musicWindows\[id\];/, 'it removes only that slot');
like($stop // '', qr/cap\.sourceGain\.disconnect\(\)/, 'and its own graph source');
like($js, qr/var close_id = \$win\.length \? String\(\$win\.attr\('id'\) \|\| ''\) : String\(musicWindowCurrent \|\| ''\);/, 'the close button names its own window');
like($js, qr/musicWindowStopPlayer\(close_id\);/, 'and stops only that player');
like($js, qr/if \(!musicWindowAnyPlaying\(\) && !\$\('\.wind\[app="music"\]'\)\.not\(\$win\)\.length\)/,
	'the shared AudioContext closes only when the last Music window leaves');
like($js, qr/function musicWindowTeardown\(\)/, 'other close paths have a teardown');
like($js, qr/jawnosAppTeardown\['music'\] = musicWindowTeardown/, 'registered with the shell');

# --- the front window keeps the shared session -----------------------------
like($js, qr/if \(musicWindowIsActive\(win_id\)\) \{[\s\S]*?musicVideoStart\(\);/,
	'the engine-primary picture starts only in the front window');
like($js, qr/if \(method != 'restore' && musicWindowIsActive\(win_id\)\) \{[\s\S]*?remoteTrackToggle/,
	'and the one remote stream follows it too');

done_testing();
