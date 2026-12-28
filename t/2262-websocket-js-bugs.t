# tests-for: public/js/manager/websocket.js public/js/manager/websocket/ public/js/manager/websocket/01_message_handler.js public/js/manager/websocket/02_heartbeat_and_reload.js
# covers:    the websocket script keeps its uuid ring, neighbour beat and stop timers sound.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root    = repo_root();
my $ws      = read_file("$root/public/js/manager/websocket.js");
my $handler = read_file("$root/public/js/manager/websocket/01_message_handler.js");
my $beat    = read_file("$root/public/js/manager/websocket/02_heartbeat_and_reload.js");
my $watch   = read_file("$root/public/js/manager/websocket/03_watchdog.js");

# --- the uuid dedup ring never swallows the type dispatch -------------------
like($handler, qr/var seenWs = \$\.grep\(seenWsMessages, function\(t\) \{ return t\.uuid == data\.uuid && t\.key == seen_key; \}\);/,
	'the seen-message check reads the ring entry, not its index');
like($handler, qr/var seen_key = \(data\['type'\] \|\| ''\) \+ '\|' \+ data\.uuid \+ '\|' \+ raw;/,
	'the dedup key includes the type and raw frame, so a stale update is not dropped');
like($handler, qr/seenWsMessages\.push\(\{ uuid: data\.uuid, key: seen_key \}\);/,
	'a new uuid is remembered in the ring');
unlike($handler, qr/seenWsMessages\.shift\(/,
	'shift no longer drops the oldest ring entry without adding the new one');
like($handler, qr/if \(seenWsMessages\.length > 10\) \{\s*seenWsMessages\.splice\(0, seenWsMessages\.length - 10\);\s*\}\s*\}\s*if \(data\['type'\] == 'voice'\)/s,
	'the uuid cap closes before the type dispatch chain (it was nested under else-if)');
like($handler, qr/if \(data\.uuid && data\['type'\] != 'connect' && data\['type'\] != 'stayingAlive'\)/,
	'the connection-level replies keep their repeated connection uuid out of the dedup ring');

# --- the neighbour beat -----------------------------------------------------
like($beat, qr/neighbours\.append\('mail'\);/, 'the mail neighbour uses the neighbour container');
unlike($beat, qr/neihbbours/, 'the misspelled container name is gone');
like($beat, qr/n\.browser_tab_id \+ '"\]'\)\.remove\(\)/, 'the neighbour selector is well formed');
unlike($beat, qr/n\.browser_tab_id \+ '"'\)\.remove\(\)/, 'the old malformed selector is gone');
like($beat, qr/var windows = n\.windows \? \(JSON\.parse\(n\.windows\) \|\| \{\}\) : \{\};/,
	'a neighbour without windows does not throw');
like($beat, qr/var jd = n\.jp_data \? \(JSON\.parse\(n\.jp_data\) \|\| \{\}\) : \{\};/,
	'a neighbour without jp_data does not throw');
like($beat, qr/var md = n\.music_data \? \(JSON\.parse\(n\.music_data\) \|\| \{\}\) : \{\};/,
	'a neighbour without music_data does not throw');
like($beat, qr/data\.neighbours = \(data\.neighbours \|\| \[\]\)\.sort/,
	'a beat without neighbours does not throw');
like($beat, qr/clearInterval\(heartbeat\[i\]\);\s*delete heartbeat\[i\];/,
	'a full stop clears each app heartbeat by its own key');

# --- the tab id expression --------------------------------------------------
like($ws, qr/var browser_tab_id = sessionStorage\.getItem\('browser_tab_id'\) \|\| bti \|\| '';/,
	'the tab id prefers the session value and falls back to bti');

# --- all four parts parse ---------------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 1 unless $node && -x $node;
	my @files = map { "$root/$_" } qw(
		public/js/manager/websocket.js
		public/js/manager/websocket/01_message_handler.js
		public/js/manager/websocket/02_heartbeat_and_reload.js
		public/js/manager/websocket/03_watchdog.js
	);
	my $failed = 0;
	foreach my $file (@files) {
		my $out = `$node --check "$file" 2>&1`;
		if ($? != 0) { $failed++; diag("$file: $out"); }
	}
	is($failed, 0, 'every websocket script parses');
}

done_testing();
