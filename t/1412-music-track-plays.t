# tests-for: perl/Music/08_music_routes.pl templates/apps/music/track_description.html.ep
# covers: a track's details panel shows how often it was played, counted from
#         the source='music' appointments by digest, media key, path or title.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $routes = read_file("$root/perl/Music/08_music_routes.pl");
my $tpl = read_file("$root/templates/apps/music/track_description.html.ep");

like($routes, qr/sub music_play_stats\(\$f\)/, 'the play stats have their own sub');
like($routes, qr/where source = \? and \('/, 'it counts only the house\'s media plays');
like($routes, qr/select timestamp, stop_timestamp, stop_seen, type, data from appointments/,
	'each play row is read, so its watched time can be summed');
like($routes, qr/my \$end = \$closed \? \$stop : \$now;/,
	'a row still playing is read to this moment');
like($routes, qr/if \(!\$closed && \$length_ms > 0 && \$span > \$length_ms\) \{ \$span = \$length_ms; \}/,
	'and bounded by the track\'s own length');
like($routes, qr/\$span -= \$pause if \$pause > 0;/,
	'the pause a merged stop/start left is not watched time');
like($routes, qr/my \$need_s = \$length_s > 0 \? \(0\.10 \* \$length_s > 10 \? 10 : 0\.10 \* \$length_s\) : 0;/,
	'the play floor is ten seconds or ten percent, whichever is lower');
like($routes, qr/if \(\$need_s > 0 && \$watched_s < \$need_s\) \{ next; \}/,
	'a row under the watched floor does not count as a play');
like($routes, qr/if \(!\$closed && !\(\$dat->\{'played'\} && \$dat->\{'played'\} == 1\) && \$need_s > 0\) \{ next; \}/,
	'an open row the player never flagged played has not counted yet');
like($routes, qr/\$stats->\{'plays'\}\+\+;/, 'the row counts as a play');
like($routes, qr/\$stats->\{'played_ms'\} \+= \$span if \$span > 0;/,
	'and its watched span is added up');
like($routes, qr/my \$digest = \(\$filename && -e \$filename\) \? \(eval \{ &subs::music_media_digest\(\$filename\) \} \|\| ''\) : '';/,
	'the digest is computed only for a file this machine holds');
like($routes, qr/push \@match, 'data like \?'; push \@args, '%"digest":"' \. \$digest \. '"%';/,
	'a filed play is found by its digest, which follows a moved file');
like($routes, qr/push \@match, 'data like \?'; push \@args, '%"media_key":"' \. \$key \. '"%';/,
	'a play with no digest is found by its media key');
like($routes, qr/push \@match, 'file = \?'; push \@args, \$filename;/,
	'and by the path it was played at');
like($routes, qr/push \@match, 'app = \?'; push \@args, \$app;/,
	'or by the title the row was filed under');

my ($name) = $routes =~ /(sub music_appointment_name\(\$f\) \{.*?\n\})/s;
ok($name, 'the appointment name builder is present');
like($name, qr/my \$drop_album = \(\$song =~ \/\^S\\d\{1,3\}\[EXM\]\\d\{1,3\}\$\/i\)/,
	'it drops the album for an episode code, as the writer does');
like($name, qr/next if scalar \@kept && lc\(\$part\) eq lc\(\$kept\[-1\]\);/,
	'and drops a part that repeats the one before it');
like($name, qr/return &subs::unformat_name\(join\(' - ', \@kept\)\);/,
	'under the same name the appointment is stored as');

like($routes, qr/play_stats => &music_play_stats\(\$f\),/,
	'the details route passes the stats to the panel');
like($tpl, qr/<%= &subs::ui\('Plays'\) %>/, 'the panel labels it Plays');
like($tpl, qr/data-reading="music\.track\.<%= \$f->\{'file_uuid'\} %>\.plays"><%= \$play_stats->\{'plays'\} %>/,
	'and shows the count for this track');
like($tpl, qr/&middot; <%= &subs::duration_sayer\(\$play_stats->\{'played_ms'\} \/ 1000\) %>/,
	'followed by the total time played');

done_testing();
