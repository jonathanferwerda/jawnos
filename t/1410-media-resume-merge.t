# tests-for: lib/JawnOS/Manager/Part14.pm lib/JawnOS/Domain/Rollup.pm
# covers: a media play that resumes soon after a stop reopens the row it left
#         (a glitch, a reload on a version bump, or the same track picked
#         again), records the gap as a pause, and the rollup leaves that pause
#         out of how much was watched; a row left open by a reload is adopted.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $part14 = read_file("$root/lib/JawnOS/Manager/Part14.pm");
my $rollup = read_file("$root/lib/JawnOS/Domain/Rollup.pm");

# --- a quick stop/start of the same track continues the same row -----------
like($part14, qr/\$source \/\/ ''\) eq 'music'\)[\s\S]*?my \$window = 5 \* 60 \* 1000;/,
	'the continuation window is five minutes');
like($part14, qr/where app = \? and source = \? and type in \(\?, \?\) order by cast\(timestamp as integer\) DESC/,
	'the newest start/stop of this track is read');
like($part14, qr/if \(\$gap >= 0 && \$gap <= \$window\) \{[\s\S]*?\$type = 'resume';/,
	'a stop inside the window turns the press into a resume');
like($part14, qr/\$target_uuid = \$uuid = \$last->\{'uuid'\};/,
	'and names the row it left, so every machine reopens the same one');
like($part14, qr/\$music_open_twin = \$last;/,
	'a row left open by a reload is remembered as a twin');
like($part14, qr/\$twin = \$music_open_twin if !\$twin && \$music_open_twin;/,
	'and the next play adopts it instead of writing a second appointment');
like($part14, qr/if \(\(\$source \/\/ ''\) eq 'music'\) \{[\s\S]*?\$twin_update->\{'data'\} = \$jdata/,
	'the adopted row takes the new file, unit, account and identity data');

# --- the gap is a pause, and the row keeps its identity --------------------
like($part14, qr/session_pause_add\(\$uuid, \$app, \$music_resume_gap\)/,
	'the continuation gap is recorded as a pause on the session');
like($part14, qr/account => \(defined \$account && length \$account \? \$account : \$old->\[0\]->\{'account'\}\)/,
	'a resumed row keeps its account, or takes the one the press names');
like($part14, qr/\$merged->\{'digest'\} = \$resume_digest if length \$resume_digest;/,
	'a resumed row keeps or gains its content digest');
like($part14, qr/\$merged->\{'media_key'\} = \$resume_media_key/,
	'and its media key');
like($part14, qr/my \$paused_ms = 0;/,
	'the stop remembers how much of the session was a pause');
like($part14, qr/\$existing_data->\{'pause_ms'\} = \$paused_ms if \$music_row && \$paused_ms > 0;/,
	'and writes it beside the row so a reader can say how much was watched');

# --- the stop says how long was watched, not how long the row was open ------
like($part14, qr/if \(\(\(\$o->\{'source'\} \/\/ ''\) eq 'music' \|\| \(\$source \/\/ ''\) eq 'music'\) && \$paused > 0\) \{/,
	'a music stop with a paused gap is adjusted');
like($part14, qr/\$timestamp = \$timestamp - \$paused;[\s\S]*?\$duration = \$timestamp1 - \$timestamp;/,
	'the stop moves back by the gap, so stop - start is watched time');
like($rollup, qr/then max\(0, cast\(stop_timestamp as integer\) - cast\(timestamp as integer\)\)/,
	'and the rollup keeps summing stop - start unchanged');
unlike($rollup, qr/json_extract/, 'the rollup needs no JSON function for it');

# --- a new play replaces the old one, even across shows ----------------------
# The twin adoption above is keyed by app (the track's title), so starting a
# different show mints a new row and leaves the old show's row open unless the
# player's best-effort stop landed. The start itself closes every other open
# music row, so the first appointment cannot still read as playing.
like($part14, qr/where source = 'music' and type in \('start', 'record'\) and \(stop_seen is null or stop_seen = ''\) and uuid is not \?/,
	'a music start reads every other row still open as playing');
like($part14, qr/&subs::db_update\('appointments', \{ type => 'stop', duration => \$span, stop_seen => 'yes', stop_timestamp => \$timestamp/,
	'and closes each at this press, with the span it ran');

done_testing();
