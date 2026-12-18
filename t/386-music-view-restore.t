# tests-for: public/js/music.js templates/apps/music/files.html.ep
# covers:    The music list view (mounted offset and top row) is saved with the
#            player cache and restored on the next open, tied to the queue token
#            so a view of another library is never applied. The pure window
#            arithmetic clamps and snaps the saved slice.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json decode_json);

my $music = read_file("$FindBin::Bin/../public/js/music.js");

# --- the helpers exist ------------------------------------------------------
my ($view_of)      = $music =~ /(function musicViewOf\(\)\s*\{.*?\n\})/s;
my ($view_window)  = $music =~ /(function musicViewWindow\(saved, total, limit, columns\)\s*\{.*?\n\})/s;
my ($view_pending) = $music =~ /(function musicViewPending\(saved\)\s*\{.*?\n\})/s;
my ($view_align)   = $music =~ /(function musicViewAlign\(view\)\s*\{.*?\n\})/s;
ok(defined $view_of,      'musicViewOf is found');
ok(defined $view_window,  'musicViewWindow is found');
ok(defined $view_pending, 'musicViewPending is found');
ok(defined $view_align,   'musicViewAlign is found');

# --- the saver writes the view ---------------------------------------------
my ($saver) = $music =~ /(function playerCacheSaver\(type, force\)\s*\{.*?\n\})/s;
ok(defined $saver, 'playerCacheSaver is found');
like($saver // '', qr/\bview: \(musicViewOf\(\) \|\| musicViewLast\)/,
	'the player cache carries the list view beside the resizes');
like($saver // '', qr/if \(musicUnlocked\(\)\) \{/,
	'and the unlocked window still refuses the write');
like($saver // '', qr/var clock_el = \(typeof musicVideoClockEl == 'function'\)/,
	'the cache reads the clock that owns the picture');
like($saver // '', qr/var primary = !!\(clock_el && clock_el !== tree\.sound/,
	'so an engine-primary reload saves the overlay position');
like($saver // '', qr/else if \(!\(at > 0\)\) \{/,
	'a reset overlay falls back without writing the unstarted zero');
like($saver // '', qr/music_video_mse\.playhead/,
	'to the last second the picture presented');
like($saver // '', qr/else if \(tree\.sound\.start_at != null\) \{ at = tree\.sound\.start_at; \}/,
	'and only then the requested start');
like($saver // '', qr/state: state,/, 'the play intent follows the overlay in primary');
# A restored window that never ran its init has no track: the list's first row is
# not a player state, and saving it poisoned the cache after a version-bump
# reload that landed while the manager was restarting.
like($saver // '', qr/if \(!tree\.current_track && !\(tree\.sound && tree\.sound\.src\)/,
	'an uninitialised window writes no player cache');
like($saver // '', qr/music_video_mse\.active\)\) \{ return; \}/,
	'nor does an engine run that never anchored');

# The view is tied to the queue it was taken from, not just its offset.
like($view_of // '', qr/getElementById\('music_queue_data'\)/,
	'musicViewOf reads the queue element');
like($view_of // '', qr/getAttribute\('token'\)/,
	'and names the view by the queue token');
like($view_pending // '', qr/saved_token != current_token/,
	'a saved view from a different queue token is dropped');

# --- musicInit carries the saved view into the window ----------------------
my ($init) = $music =~ /(async function musicInit\(method\)\s*\{.*?\n\})/s;
ok(defined $init, 'musicInit is found');
like($init // '', qr/var saved_view = null;/,
	'musicInit starts with no saved view');
like($init // '',
	qr/saved_view = \(pd\.view && typeof pd\.view == 'object'\) \? pd\.view : null;/,
	'the player cache view is taken only when it is an object');
like($init // '', qr/musicWindowInit\(saved_view\);/,
	'and handed to the window init');

# --- the window init applies the view before the empty-slice fallback ------
my ($winit) = $music =~ /(function musicWindowInit\(restore\)\s*\{.*?\n\})/s;
ok(defined $winit, 'musicWindowInit takes an optional restore');
like($winit // '', qr/musicViewPending\(restore\)/,
	'the saved view is validated against this list');
like($winit // '', qr/musicViewWindow/,
	'and is clamped through the pure window arithmetic');
my $restore_at = index($winit // '', 'if (restore)');
my $empty_at   = index($winit // '', 'musicWindowFetch(0,');
ok($restore_at >= 0 && $empty_at >= 0 && $restore_at < $empty_at,
	'the restore branch runs before the unconditional top-of-list fetch');
like($winit // '', qr/if \(!restored && s\.total > 0/,
	'the empty-slice fetch is skipped once a view is restored');
like($winit // '', qr/playerCacheSaver\(undefined, true\)/,
	'the restored slice is saved again so the view is not lost');

# --- the fetch lets a caller wait for the mount ----------------------------
my ($fetch) = $music =~ /(function musicWindowFetch\(start, end, force, done\)\s*\{.*?\n\})/s;
ok(defined $fetch, 'musicWindowFetch takes a fourth parameter');
like($fetch // '', qr/typeof done == 'function'/,
	'and runs the callback only when it is one');
my ($succ, $err) = split(/error:\s*function\s*\(\)\s*\{/, $fetch // '', 2);
like($succ // '', qr/\bfinish\(\)/,
	'the waiter is settled after the mounted slice is measured and applied');
like($err // '', qr/\bfinish\(\)/,
	'and also when the request fails, so it cannot hang');

# --- the pure helper, run in node ------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node;
my @args = (
	[ { offset => 9999 }, 100, 60, 1 ],  # clamp to the last row
	[ { offset => -5 },   100, 60, 1 ],  # clamp below zero
	[ { offset => 7 },    100, 60, 3 ],  # snap down to a grid row
	[ { offset => 0 },    100, 61, 3 ],  # round the end up to a grid row
	[ { offset => 95 },   100, 60, 1 ],  # clamp the end at the total
	[ { offset => 5 },    0,   60, 1 ],  # an empty queue yields an empty slice
);
my @want = (
	{ offset => 99, start => 99, end => 100 },
	{ offset => 0,  start => 0,  end => 60 },
	{ offset => 6,  start => 6,  end => 66 },
	{ offset => 0,  start => 0,  end => 63 },
	{ offset => 95, start => 95, end => 100 },
	{ offset => 0,  start => 0,  end => 0 },
);
SKIP: {
	skip 'node is not installed', scalar(@args) + 1 unless length $node;
	skip 'musicViewWindow was not found', scalar(@args) + 1 unless defined $view_window;

	my $code = $view_window . "\n"
		. 'var cases = ' . encode_json(\@args) . ";\n"
		. "for (var i = 0; i < cases.length; i++) {\n"
		. "  console.log(JSON.stringify(musicViewWindow.apply(null, cases[i])));\n"
		. "}\n"
		. "console.log(typeof document);\n";
	my $dir = tempdir(CLEANUP => 1);
	my $tmp = "$dir/music-view-window.js";
	open(my $fh, '>', $tmp) or die "$tmp: $!";
	print {$fh} $code;
	close $fh;
	my @out = split /\n/, `$node "$tmp" 2>&1`;
	chomp @out;
	is(scalar @out, scalar(@args) + 1, 'the helper ran for every case');
	my $doc_type = pop @out;
	for my $i (0 .. $#args) {
		my $got = eval { decode_json($out[$i]) };
		is_deeply($got, $want[$i], "case $i clamps and snaps as expected")
			or diag("raw output: $out[$i]");
	}
	is($doc_type, 'undefined',
		'musicViewWindow touches no DOM (no document exists under node)');
}

# --- the restore picks the saved row, not the list's first -------------------
# A version-bump reload can rebuild the list as the default one, without the
# episode that was playing. mediaMaker loads tree.songs[0], so the saved row is
# put at the head; the cache's own labels describe it. playerCacheFile saves the
# engine's file, not the first row of a list rebuilt under the player.
my ($restore_entry) = $music =~ /(function musicRestoreEntry\(pd\)\s*\{.*?\n\})/s;
my ($cache_file)    = $music =~ /(function playerCacheFile\(\)\s*\{.*?\n\})/s;
my ($track_src)     = $music =~ /(function playerCacheTrackFromSrc\(src\)\s*\{.*?\n\})/s;
my ($song_key)      = $music =~ /(function musicSongKey\(song\)\s*\{.*?\n\})/s;
my ($entry_key)     = $music =~ /(function musicEntryByKey\(key\)\s*\{.*?\n\})/s;
my ($entry_file)    = $music =~ /(function musicEntryByFile\(file\)\s*\{.*?\n\})/s;
my ($current_entry) = $music =~ /(function musicCurrentEntry\(\)\s*\{.*?\n\})/s;
my ($cache_choose)  = $music =~ /(function musicPlayerCacheChoose\(server, local\)\s*\{.*?\n\})/s;
ok(defined $restore_entry, 'musicRestoreEntry is found');
ok(defined $cache_file,    'playerCacheFile is found');
ok(defined $cache_choose,  'musicPlayerCacheChoose is found');
like($init // '', qr/musicPlayerCacheChoose\(pd, local_pd\)/,
	'musicInit takes the newer of the server cache and the local backup');
like($init // '', qr/var pd = \(method != 'search' && isJson\(jpd\)/,
	'the cache is parsed independently of the live read succeeding');
like($init // '', qr/pd = musicPlayerCacheChoose\(pd, local_pd\);\n\t\}\n\tif \(pd\) \{/,
	'and a browser backup is restored when the server has no copy');
like($saver // '', qr/saved_at: timestamp,/, 'a save is stamped');
like($saver // '', qr/localStorage\.setItem\('music_play_backup'/,
	'and the same save is kept in this browser');
like($init // '', qr/musicRestoreEntry\(pd\)/,
	'musicInit restores the saved row through the helper');
like($init // '', qr/var restored_state = \(pd\.state == null\) \? 0 :/,
	'a cache with no saved state restores paused');
like($init // '', qr/state: restored_state,/,
	'and hands that state to mediaMaker');
like($cache_file // '', qr/music_video_mse\.active && music_video_mse\.file/,
	'the cache file follows the engine run, not the first row');
like($music, qr/function playerCachePauseSave\(\)/, 'a pause can write the cache at once');
like($music, qr/if \(active\) \{ playerCachePauseSave\(\); \}/,
	'and the browser pause does');

SKIP: {
	skip 'node is not installed', 1 unless length $node;
	skip 'the restore helpers were not found', 1
		unless defined $restore_entry && defined $cache_file && defined $song_key
			&& defined $entry_key && defined $entry_file && defined $current_entry
			&& defined $track_src && defined $cache_choose;

	my $code = "var tree = {}, music_video_mse = null;\n"
		. join("\n", $track_src, $song_key, $entry_key, $entry_file, $current_entry, $restore_entry, $cache_file, $cache_choose)
		. <<'JS';
var e01 = { key: 'e01', file: '/films/e01.avi', type: 'video' };
tree = { songs: [e01], all_songs: [e01], songs_by_key: { e01: e01 }, current_track: '', sound: { src: '' } };
var stub = musicRestoreEntry({
	key: 'e19', file: '/films/e19.avi', title: '19 - Coming of Age',
	artist: 'Star Trek', album: 'Season 1', duration: 2609, type: 'video'
});
var out = {};
out.missing = {
	head: tree.songs[0].file, all: tree.all_songs[0].file,
	bykey: (tree.songs_by_key.e19 || {}).file,
	byfile: (tree.songs_by_key['/films/e19.avi'] || {}).file,
	title: stub.display_track, artist: stub.display_artist, album: stub.display_album,
	type: stub.type, len: tree.songs.length
};
var e19 = { key: 'e19', file: '/films/e19.avi', type: 'video' };
tree = { songs: [e19], all_songs: [e19], songs_by_key: { e19: e19 }, current_track: '', sound: { src: '' } };
var found = musicRestoreEntry({ key: 'e19', file: '/films/e19.avi' });
out.found = { same: found === e19 ? 1 : 0, len: tree.songs.length, head: tree.songs[0].file };
tree = { songs: [], all_songs: [], songs_by_key: {}, current_track: '', sound: { src: '' } };
var empty = musicRestoreEntry({ file: '/films/e19.avi', type: 'video' });
out.empty = { len: tree.songs.length, head: tree.songs[0].file, key: empty.key };
tree = { songs: [e01], all_songs: [e01], songs_by_key: { e01: e01 }, current_track: '', sound: { src: '' } };
music_video_mse = { active: true, file: '/films/e19.avi' };
out.cacheActive = playerCacheFile();
music_video_mse = { active: false, file: '' };
var e19b = { key: 'k19', file: '/films/e19.avi' };
tree.all_songs = [e01, e19b];
tree.songs_by_key = { e01: e01, k19: e19b };
tree.current_track = 'k19';
out.cacheEntry = playerCacheFile();
tree.current_track = '';
out.cacheFirst = playerCacheFile();
out.chooseServer = musicPlayerCacheChoose({ saved_at: 20, file: 'server' }, { saved_at: 10, file: 'local' }).file;
out.chooseLocal = musicPlayerCacheChoose({ saved_at: 10, file: 'server' }, { saved_at: 20, file: 'local' }).file;
out.chooseNoServer = musicPlayerCacheChoose(null, { saved_at: 20, file: 'local' }).file;
out.chooseNoLocal = musicPlayerCacheChoose({ saved_at: 20, file: 'server' }, null).file;
out.chooseEqual = musicPlayerCacheChoose({ saved_at: 20, file: 'server' }, { saved_at: 20, file: 'local' }).file;
console.log(JSON.stringify(out));
JS
	my $dir = tempdir(CLEANUP => 1);
	my $tmp = "$dir/music-restore-entry.js";
	open(my $fh, '>', $tmp) or die "$tmp: $!";
	print {$fh} $code;
	close $fh;
	my $raw = `$node "$tmp" 2>&1`;
	my $got = eval { decode_json($raw) };
	is_deeply($got, {
		missing => {
			head => '/films/e19.avi', all => '/films/e19.avi',
			bykey => '/films/e19.avi', byfile => '/films/e19.avi',
			title => '19 - Coming of Age', artist => 'Star Trek', album => 'Season 1',
			type => 'video', len => 2,
		},
		found => { same => 1, len => 1, head => '/films/e19.avi' },
		empty => { len => 1, head => '/films/e19.avi', key => '/films/e19.avi' },
		cacheActive => '/films/e19.avi',
		cacheEntry => '/films/e19.avi',
		cacheFirst => '/films/e01.avi',
		chooseServer => 'server',
		chooseLocal => 'local',
		chooseNoServer => 'local',
		chooseNoLocal => 'server',
		chooseEqual => 'server',
	}, 'the saved row, not the list head, is restored and cached')
		or diag("raw output: $raw");
}

done_testing();
