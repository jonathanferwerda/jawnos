# tests-for: public/js/music.js
# covers:    The music player cache names the file the element is actually
#            playing, and the restore resolves the saved key before the saved
#            file. The cache used to write tree.songs[0] - the first row of the
#            current list - and a search re-renders that list under a track that
#            keeps playing, so the first row became a stranger while the element
#            still held the old file. The next open then restored that stranger
#            at the old track's position (3:12 of a song nobody chose). A cache
#            already written that way still names the right track in `key`, so
#            the restore now looks that up first and plays the row it finds.
#            The cache also keeps the app's own gain in `app_volume`: `volume` is
#            the displayed level, which is the system level while the bar is
#            wired, and restoring that as the app gain attenuated the player
#            twice (silent at a low system level).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json);

my $music = read_file("$FindBin::Bin/../public/js/music.js");

# --- the cache saver names the playing file --------------------------------
my ($saver) = $music =~ /(function playerCacheSaver\(type, force\)\s*\{.*?\n\})/s;
ok(defined $saver, 'playerCacheSaver is found');
like($saver // '', qr/\bfile: playerCacheFile\(\)/,
	'the saved file comes from the element, not the first row of the list');
unlike($saver // '', qr/tree\.songs\[0\]/,
	'the saver no longer reads tree.songs[0] at all');

# --- an unlocked window never writes the cache ------------------------------
# A window holding a media grant is never restored, so anything it wrote could
# only be replayed into a window that may no longer list those tracks. The
# helper and both guards keep the content shell and the player cache clean.
like($music, qr/function musicUnlocked\(\) \{ return !!\(musicPick\('#music'\)\.attr\('unlock'\)\); \}/,
	'the unlocked test reads the window media grant');
my ($content_cache) = $music =~ /(function musicContentCache\(html\)\s*\{.*?\n\})/s;
ok(defined $content_cache, 'musicContentCache is found');
like($content_cache // '', qr/^\s*if \(musicUnlocked\(\)\) \{ return; \}/m,
	'a content-shell save is skipped while the window holds a grant');
like($saver // '', qr/if \(musicUnlocked\(\)\) \{/,
	'the player cache saver refuses to write while unlocked');
like($saver // '', qr/if \(!force && typeof musicWindowIsActive == 'function' && !musicWindowIsActive\(musicWindowCurrent\)\) \{ return; \}/,
	'a forced save writes the shared player cache even when another Music window is in front');
my $unlock_guard = index($saver // '', 'if (musicUnlocked())');
my $cache_set    = index($saver // '', 'cacheSet(');
ok($unlock_guard >= 0 && $cache_set >= 0 && $unlock_guard < $cache_set,
	'and the guard runs before any cacheSet');

# --- the restore resolves the saved KEY first -------------------------------
# A cache written before the saver read the element can name a stranger in
# `file` while `key` still names the track the person was on, so the restore
# resolves the key and plays the entry it finds. The queue is the manifest now,
# so the entry need not have a mounted row: a track beyond the first window
# restores just the same.
my ($restore) = $music =~ /(if \(method != 'files'\) \{.*?\n\t\t\})/s;
ok(defined $restore, 'the restore block is found');
my ($restore_entry) = $music =~ /(function musicRestoreEntry\(pd\)\s*\{.*?\n\})/s;
ok(defined $restore_entry, 'the restore-row helper is found');
like($restore // '', qr/musicRestoreEntry\(pd\)/,
	'the restore asks the helper for the row that was playing');
like($restore_entry // '', qr/pd\.key \? musicEntryByKey\(pd\.key\) : null;/,
	'the saved key is resolved through the queue manifest');
like($restore_entry // '', qr/if \(!saved && pd\.file\) \{ saved = musicEntryByFile\(pd\.file\); \}/,
	'and the saved file is only the fallback');
like($restore // '', qr/var saved_file = saved_entry \? \(saved_entry\.file \|\| ''\) : \(pd\.file \|\| ''\);/,
	'the file played is the resolved entry\'s own');
like($restore // '', qr/mediaMaker\(\{ file: saved_file,/,
	'and that is what mediaMaker is handed');
unlike($restore // '', qr/mediaMaker\(\{ file: pd\.file,/,
	'the possibly-stale cache file is never played directly');

# --- the traversal mediaMaker sets is the one the saver reads --------------
like($music, qr{var url = '/play\?track=' \+ uri_track;},
	'the player URL carries the track as /play?track=');
like($music, qr/tree\.sound\.src = url/,
	'and that URL is what the element is given');

# --- the player cache waits for the restore -------------------------------
# The saved track is restored asynchronously in musicInit. A save that beats
# it - the once-a-second tick, pagehide, a window close - reads tree.songs[0]
# at 0:00 through playerCacheFile, and that is what the next open restores.
# The gate holds every save until musicInit has finished, with a watchdog so a
# thrown init cannot block persistence forever.
like($music, qr/var music_player_loading = false;/,
	'the load gate is declared and starts closed');
like($music, qr/music_player_loading_timer = setTimeout\(function \(\) \{/,
	'a watchdog timer is armed with the gate');

my $init_at    = index($music, 'async function musicInit(method) {');
my $tree_maker = $init_at >= 0 ? index($music, 'treeMaker();', $init_at) : -1;
my $gate_on    = $init_at >= 0 ? index($music, 'music_player_loading = true;', $init_at) : -1;
ok($init_at >= 0 && $gate_on > $init_at && $tree_maker > $init_at && $gate_on < $tree_maker,
	'the gate is raised at the very top of musicInit, before it builds the tree');

my $ready_true = $init_at >= 0 ? index($music, 'music_transport_window_ready = true;', $init_at) : -1;
my $gate_off   = $ready_true >= 0 ? index($music, 'music_player_loading = false;', $ready_true) : -1;
ok($ready_true > $init_at && $gate_off > $ready_true,
	'the gate is opened at the end of musicInit, after the window is ready');

my $saver_at   = index($music, 'function playerCacheSaver(type, force) {');
my $gate_guard = $saver_at >= 0 ? index($music, 'if (music_player_loading) { return; }', $saver_at) : -1;
my $timestamp  = $saver_at >= 0 ? index($music, 'var timestamp = Date.now();', $saver_at) : -1;
my $cache_set_at = $saver_at >= 0 ? index($music, 'cacheSet(', $saver_at) : -1;
my $ws_send    = $saver_at >= 0 ? index($music, "ws['music'].send(", $saver_at) : -1;
my $last_cache = $saver_at >= 0 ? index($music, 'tree.lastCache', $saver_at) : -1;
ok($gate_guard > $saver_at,
	'playerCacheSaver returns through the gate while the player is loading');
ok($timestamp > $gate_guard,
	'and that check runs before the saver computes anything');
ok($cache_set_at > $gate_guard && $ws_send > $gate_guard && $last_cache > $gate_guard,
	'so no cacheSet, websocket send or lastCache update can run while loading');

# --- the helper itself, run in node ----------------------------------------
my ($from_src) = $music =~ /(function playerCacheTrackFromSrc\(src\)\s*\{.*?\n\})/s;
my ($cache_file) = $music =~ /(function playerCacheFile\(\)\s*\{.*?\n\})/s;
ok(defined $from_src && defined $cache_file, 'both helpers are found');

my $node = `command -v node 2>/dev/null`;
chomp $node;
SKIP: {
	skip 'node is not installed', 4 unless length $node;
	skip 'the helpers were not found', 4 unless defined $from_src && defined $cache_file;

	my $call = sub {
		my ($src, $first) = @_;
		my $code = 'var tree = { sound: { src: ' . encode_json($src)
			. ' }, songs: [{ file: ' . encode_json($first) . ' }] };' . "\n"
			. $from_src . "\n" . $cache_file . "\n"
			. 'console.log(playerCacheFile());' . "\n";
		my $dir = tempdir(CLEANUP => 1);
		my $tmp = "$dir/player-cache-track.js";
		open(my $fh, '>', $tmp) or die "$tmp: $!";
		print {$fh} $code;
		close $fh;
		my $out = `$node "$tmp" 2>&1`;
		chomp $out;
		return $out;
	};

	is($call->('/play?track=My%20Song.mp3&remote_uuid=abc', 'first.mp3'), 'My Song.mp3',
		'the playing element decides the file, even when the list starts elsewhere');
	is($call->('/play?track=Song.mp3', 'first.mp3'), 'Song.mp3',
		'a plain track name comes back whole');
	is($call->('', 'first.mp3'), 'first.mp3',
		'an element with no src falls back to the song it was handed');
	is($call->('/play?track=bad%ZZ.mp3', 'first.mp3'), 'bad%ZZ.mp3',
		'a malformed escape is kept raw rather than throwing');
}

# --- the app's own gain is the cache's app_volume ---------------------------
# `volume` is the displayed level: while the bar is wired to the system mixer
# it is the system level. Saving that as the app's gain made a mixer toggle
# attenuate the app twice, which is silence at a low system level.
like($music, qr/app_volume: master_volume/,
	'the player cache carries the app\'s own gain');
like($music, qr/typeof pd\.app_volume === 'number' && pd\.app_volume >= 0\.05/,
	'the restore reads app_volume, not the displayed system level');
like($music, qr/master_volume = \(typeof pd\.app_volume === 'number' && pd\.app_volume >= 0\.05\) \? pd\.app_volume : 1;/,
	'an older cache is treated as unity once rather than as a leaked system level');

done_testing();
