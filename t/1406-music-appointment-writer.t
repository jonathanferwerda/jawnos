# tests-for: public/js/music.js lib/JawnOS/Manager/Part14.pm
# covers:    a music play is one durable appointment per track - the title is
#            the cleaned artist/album/song join (empty and repeated parts and
#            an episode-code song's album dropped, the file's basename as the
#            last fallback), the start carries the file's media_key and the
#            server adds its content digest, and the stop names the session
#            it opened and merges how far the play got (pos_s/dur_s) into the
#            row's data, so plays can be counted by file across moves

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $music  = read_file("$FindBin::Bin/../public/js/music.js");
my $part14 = read_file("$FindBin::Bin/../lib/JawnOS/Manager/Part14.pm");

sub js_function {
	my ($name) = @_;
	my ($body) = $music =~ /(function \Q$name\E\([^\n]*\n.*?\n\})/s;
	return $body // '';
}

# ------------------------------------------------------------ the title
my $title = js_function('musicTitleMaker');
ok($title, 'musicTitleMaker is found');
like($title, qr/var parts = \[artist, album, song\]/,
	'the string form joins artist, album and song in that order');
like($title, qr/if \(part == undefined \|\| part == ''\) \{ continue; \}/,
	'an empty or undefined part is omitted from the join');
ok(index($title, q{/^S\d{1,3}[EXM]\d{1,3}$/i.test(song || '')}) >= 0,
	'an episode-code song is recognised and matched against the song');
like($title, qr/if \(pi == 1 && dropAlbum\) \{ continue; \}/,
	'the album is dropped when the song is an episode code');
like($title, qr/String\(part\)\.toLowerCase\(\) === String\(kept\[kept\.length - 1\]\)\.toLowerCase\(\)/,
	'a part equal (case-insensitively) to the previous kept part is dropped');
like($title, qr/kept\.join\(' - '\)/,
	'the kept parts are joined with " - "');
like($title, qr/String\(entry\.file \|\| ''\)\.split/,
	'an empty result falls back to the entry file');
ok(index($title, q{base.replace(/\.[^.]*$/, '')}) >= 0,
	'the fallback basename loses its extension');
unlike($title, qr/return \(artist \|\| ''\) \+ ' - ' \+ \(album \|\| ''\) \+ ' - ' \+ \(song \|\| ''\);/,
	'the string form no longer always writes all three parts, empties included');
like($title, qr/if \(object == 'object'\)/,
	'the object form is unchanged');

# ------------------------------------------------- the appointment writer
my $writer = js_function('musicAppointmentWriter');
ok($writer, 'musicAppointmentWriter is found');
like($writer, qr/var words = musicTitleMaker\(\);/,
	'the appointment words are the same cleaned name as the title');
unlike($writer, qr/words\.push\(album\)/,
	'the diverging album-artist-track builder is gone');
like($writer, qr/media_key: entry\.file_uuid \|\| ''/,
	'the start sends media_key from the entry file_uuid');
like($writer, qr/tree\._play_session = \{/,
	'a start stores the play session provisionally, before the reply');
like($writer, qr/tree\._play_session\.uuid = response\.uuid/,
	'the start reply fills in the session uuid (pos already gathered is kept)');
like($writer, qr/file: filename/,
	'the session carries the played file');
like($writer, qr/name: musicData\.app/,
	'the session carries the appointment name the start wrote');
like($writer, qr/dur: duration/,
	'the session carries the duration');
like($writer, qr/pos: carried\.pos \|\| 0,/,
	'a re-posted session keeps the position the tick already raised, and starts at zero otherwise');

# ------------------------------------------------------- stopping a play
my $stop = js_function('musicPlaySessionStop');
ok($stop, 'musicPlaySessionStop is defined');
like($stop, qr/if \(!tree \|\| !tree\._play_session\) \{ return; \}/,
	'stopping with no session is a no-op');
like($stop, qr/function musicPlaySessionStop\(keep_file, keep_key\)/,
	'stopping can name the file that is still playing, by path or media key');
like($stop, qr/if \(keep_file && session\.file && session\.file == keep_file\) \{ return; \}/,
	'a replay of the same file does not end the session');
like($writer, qr/var same_open = type == 'start' && tree\._play_session[\s\S]*?tree\._play_session\.file == filename;/,
	'a start for the file already open is recognised');
like($writer, qr/if \(!same_open && song != undefined && type != 'data_entry'\) \{/,
	'and posts no second start for it');
my $clear_at = index($stop, 'tree._play_session = null');
my $post_at  = index($stop, '$.ajax');
ok($clear_at >= 0 && $post_at > $clear_at,
	'the session is cleared before the stop posts, so a second caller cannot stop it twice');
like($stop, qr/app: session\.name,\s*\n\s*type: 'stop',\s*\n\s*account: 'gallery',\s*\n\s*source: 'music',/,
	'the stop posts to the gallery music appointment');
like($stop, qr/file: session\.file/,
	'the stop names the session file, not the queue track it has become');
like($stop, qr/uuid: session\.uuid \|\| ''/,
	'the stop names the session uuid');
like($stop, qr/pos_s: session\.pos/,
	'the stop sends the high-water position');
like($stop, qr/dur_s: session\.dur/,
	'the stop sends the duration');
like($stop, qr/media_key: session\.media_key \|\| ''/,
	'the stop re-sends the media_key');

# every hand-over stops the outgoing session before the queue moves
my $next = js_function('nextTrack');
like($next, qr/function nextTrack\(\) \{\s*\n\s*musicPlaySessionStop\(\);/,
	'nextTrack stops the session first');
my $prev = js_function('prevTrack');
like($prev, qr/function prevTrack\(\) \{\s*\n\s*musicPlaySessionStop\(\);/,
	'prevTrack stops the session first');
my $this = js_function('thisTrack');
like($this, qr/if \(key != tree\.current_track\) \{ musicPlaySessionStop\(\); \}/,
	'thisTrack stops the session only when the chosen key is not the current track');
like($this, qr/musicPlaySessionStop\(\);[\s\S]*?\btreeMaker\(\);/,
	'thisTrack stops before treeMaker rewrites the queue');
my $playing = js_function('playing_now');
like($playing, qr/if \(movement != 'update'\) \{\s*\n\s*var playing_entry = musicCurrentEntry\(\) \|\| \{\};\s*\n\s*musicPlaySessionStop\(playing_entry\.file \|\| playing_entry\.filename \|\| '', playing_entry\.file_uuid \|\| ''\);\s*\n\s*\}/,
	'playing_now stops through the session only when the file has changed, by path or media key');
my ($onended) = $music =~ /(tree\.sound\.onended.*?)(?=\n\t\t\}\n\t\})/s;
ok($onended, 'the onended handler is found');
like($onended // '', qr/musicPlaySessionStop\(\);/,
	'onended stops the finished session');
unlike($music, qr/musicAppointmentWriter\('stop'/,
	'no writer stop remains to name the new track after the queue moved');

# ------------------------------------------------------------ the tick
my ($tick) = $music =~ /(var file_cursor = cursor - .*?)(?=var now_ms)/s;
ok($tick, 'the file_cursor tick is found');
like($tick, qr/tree\._play_session\.pos = Math\.max\(tree\._play_session\.pos \|\| 0, file_cursor\)/,
	'the tick raises the session high-water position to file_cursor');
like($tick, qr/tree\._play_session\.file == session_file/,
	'the tick only advances the session for the file it opened');

# ------------------------------------------------------------ the server
like($part14, qr/my \$account = \$c->param\('account'\);/,
	'the reset reads the account parameter like source');
like($part14, qr/\(\$source \/\/ ''\) eq 'music' && !defined \$jdata/,
	'a music start is digested only when no record jdata was built');
like($part14, qr/\$digest = \(\$file && -e \$file\) \? eval \{ &subs::music_media_digest\(\$file\) \} : undef;/,
	'a music start digests the file only when it exists locally');
like($part14, qr/\$music_data\{'digest'\} = \$digest if defined \$digest && length \$digest;/,
	'the digest is stored only when the digest came back');
like($part14, qr/\$music_data\{'media_key'\} = \$media_key if defined \$media_key && length \$media_key;/,
	'the sent media_key is stored alongside the digest');
like($part14, qr/\$jdata = encode_json\(\\\%music_data\) if keys \%music_data;/,
	'the music data is encoded only when a key has a value');
my ($start_insert) = $part14 =~ /(db_insert\('appointments', \{\s*\n\s*app => \$app,\s*\n\s*timestamp => \$timestamp,\s*\n\s*unit => \$unit,.*?\\n\t\t\t\}\) caught|db_insert\('appointments', \{\s*\n\s*app => \$app,\s*\n\s*timestamp => \$timestamp,\s*\n\s*unit => \$unit,.*?\}\))/s;
ok($start_insert, 'the start insert is found');
like($start_insert // '', qr/account => \$account,/, 'the start insert persists account');

my ($stop_branch) = $part14 =~ /(elsif \(\$type eq 'stop'\) \{.*?)(?=\n\telsif \(\$type eq 'cancel'\))/s;
ok($stop_branch, 'the stop branch is found');
is(scalar(() = ($stop_branch // '') =~ /account => \$account_write,/g), 2,
	'both stop updates persist account');
like($stop_branch, qr/\$account_write = \(defined \$account && length \$account\) \? \$account : \$o->\{'account'\};/,
	'a stop naming no account keeps the row\'s own');
is(scalar(() = ($stop_branch // '') =~ /data => \$stop_data,/g), 2,
	'both stop updates write the merged data');
like($stop_branch, qr/decode_json\(\$o->\{'data'\}\)/,
	'the stop merges into the named row\'s existing data');
like($stop_branch, qr/\$existing_data->\{'pos_s'\} = \$pos_s \+ 0 if defined \$pos_s && \$pos_s =~ /,
	'a numeric pos_s is merged into the data as a number');
like($stop_branch, qr/\$existing_data->\{'dur_s'\} = \$dur_s \+ 0 if defined \$dur_s && \$dur_s =~ /,
	'a numeric dur_s is merged into the data as a number');
like($stop_branch, qr/\$existing_data->\{'media_key'\} = \$stop_media_key if defined \$stop_media_key && length \$stop_media_key;/,
	'a sent media_key is merged into the data');
like($stop_branch, qr/my \$stop_data = \$o->\{'data'\};/,
	'a data text that does not decode is kept as it was');

# ------------------------------------------------------- the play floor
# A play counts toward the Media statistics once ten seconds have actually
# been watched, or ten percent of the file, whichever is lower. Watched time
# is accumulated from forward cursor movement the wall clock accounts for -
# a resume or seek near the end earns nothing - and a pause stops the
# appointment while the next play starts it again. The client announces the
# crossing while the play is still running; the server recomputes it and
# writes played, so the appointment counts from that moment instead of
# waiting for a stop a quick skip never sends.
my $need_fn = js_function('musicPlayNeedSeconds');
ok($need_fn, 'musicPlayNeedSeconds is found');
like($need_fn, qr/dur \* 0\.10/, 'the floor is ten percent of the file');
like($need_fn, qr/if \(need > 10\) \{ need = 10; \}/, 'and ten seconds at most, whichever is lower');
like($tick, qr/tree\._play_session\.watched = \(tree\._play_session\.watched \|\| 0\) \+ advanced;/,
	'the tick accumulates watched time, not position');
like($tick, qr/advanced > 0 && advanced <= elapsed_s \+ 2/,
	'only a forward move the wall clock accounts for earns watched time, so a seek earns nothing');
like($music, qr/tree\.sound\.onpause = in_window\(function\(\) \{[\s\S]*?if \(active\) \{ musicPlaySessionStop\(\); \}/,
	'a pause stops the appointment');
my $flag = js_function('musicPlaySessionFlagged');
ok($flag, 'musicPlaySessionFlagged is found');
like($flag, qr/if \(session\.played\) \{ return; \}/, 'it announces a play once per session');
like($flag, qr/type: 'played'/, 'and posts the played mark while the play is still running');
like($flag, qr/session\.watched < musicPlayNeedSeconds\(session\.dur\)/,
	'and judges the crossing on watched time, never the file position');
like($flag, qr/watched_s: isFinite\(session\.watched\)/,
	'and sends the watched reading with the mark');
like($tick, qr/musicPlaySessionFlagged\(\);/, 'the tick calls it as watched time rises');
like($part14, qr/\(\$type \/\/ ''\) eq 'played'/, 'the server reads the played mark');
like($part14, qr/my \$need = 0\.10 \* \$play_dur;/, 'the server recomputes the floor from the readings');
like($part14, qr/\$need = 10 if \$need > 10;/, 'ten seconds at most, whichever is lower');
like($part14, qr/if \(\$play_watched >= \$need\)/, 'and only clears it on watched time');
like($part14, qr/\$play_data->\{'played'\} = 1;/, 'and writes played only when they clear it');

# ------------------------------------------------- the play that never was
# The appointment is written at the press as usual. On the stop, a play that
# never reached the floor is deleted and tombstoned, so a quick skip leaves no
# appointment behind; one that cleared it is marked played on the row.
like($part14, qr/&subs::records_tombstone\(\$app, \$o->\{'uuid'\}\);/,
	'a play under the floor is deleted and tombstoned, not left in the history');
like($part14, qr/if \(\$length_s > 0 && \(!\$play_flagged \|\| \$has_watched\)\)/,
	'a flagged play stands unless this stop carries a watched reading under the floor');
like($stop_branch, qr/\$existing_data->\{'watched_s'\} = \$watched_s \+ 0 if defined \$watched_s/,
	'a sent watched reading is merged into the data as a number');
like($part14, qr/\$play_data->\{'played'\} = 1;\s*\n\s*\$stop_data = eval \{ encode_json\(\$play_data\) \}/,
	'a play that cleared the floor is marked played on the row');
like($part14, qr/my \$need_s = 0\.10 \* \$length_s;/,
	'the stop judges the floor from the readings it carries');
like($part14, qr/my \$heard_s = \$has_watched \? \(\$play_data->\{'watched_s'\} \+ 0\)/,
	'and judges on watched time when the row carries one, never position alone');
like($stop, qr/watched_s: isFinite\(session\.watched\)/,
	'the client stop sends watched time with the position');

done_testing();
