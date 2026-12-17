# tests-for: lib/JawnOS/Domain/Silence.pm database/schema.sql lib/JawnOS/Domain/Migrations.pm
# covers:    The alarm's five-second silence reconciliation looks for closed sessions
#            whose stop is at or after the oldest open start. stop_timestamp is text,
#            so the query casts it; without an expression index SQLite walks every
#            stop row (114k on the house box) and sorts, and the alarm worker sat at
#            ~2% CPU for an idle house. A fresh database carries the partial index,
#            an existing one gains it from the migration list, and Silence.pm pins the
#            query to it so stale planner statistics cannot undo the seek.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use RepoSource;

my $root = repo_root();

my $schema = read_file("$root/database/schema.sql");
like($schema,
	qr/create index if not exists idx16_appts on appointments \(cast\(stop_timestamp as integer\)\)\s+where stop_seen is not null and stop_timestamp is not null/i,
	'a fresh database indexes the closed-session cast');

my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like($migrations,
	qr/create index if not exists idx16_appts on appointments \(cast\(stop_timestamp as integer\)\) where stop_seen is not null and stop_timestamp is not null/i,
	'an existing database gains the same index');

my $silence = read_file("$root/lib/JawnOS/Domain/Silence.pm");
like($silence,
	qr/select app, type, timestamp, stop_timestamp from appointments\b.*?cast\(stop_timestamp as integer\) >= \?.*?order by cast\(stop_timestamp as integer\) desc/s,
	'the alarm ranges the closed-session lookup on the indexed expression');
like($silence,
	qr/my \$closed_type = .*?next unless \$closed_type eq 'stop' \|\| \$closed_type eq 'cancel'/s,
	'and filters the closed type after the range, so the planner keeps the index');

# The query shape the alarm runs, against the index the schema builds. The filler
# stops are older than the oldest open start, so a range seek reaches only the
# recent closed sessions; a type index would walk all of them and sort.
my $now = 1_797_547_000_000;
my ($fh, $dbfile) = tempfile('jawnos-silence-closed-index-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
$db->query('create table appointments (
	uuid text unique, app text, type text, timestamp text,
	stop_seen text, stop_timestamp text, server_time text)');
$db->query('create index idx16_appts on appointments (cast(stop_timestamp as integer))
	where stop_seen is not null and stop_timestamp is not null');

$db->query('insert into appointments (uuid, app, type, timestamp, stop_seen, stop_timestamp, server_time)
	values (?,?,?,?,?,?,?)', 'old-' . $_, 'filler', 'stop',
	'' . ($now - 86_400_000 - $_), 'yes', '' . ($now - 86_400_000 - $_), '' . $now)
	for 1 .. 500;
# A twin closed stop and a cancel inside the window, a measure that carries stop
# fields but is not a stop, and a stop whose stop_timestamp is absent.
$db->query('insert into appointments (uuid, app, type, timestamp, stop_seen, stop_timestamp, server_time)
	values (?,?,?,?,?,?,?)', 'twin-stop', 'email_test', 'stop',
	'' . ($now - 600_000), 'yes', '' . ($now - 1_000), '' . $now);
$db->query('insert into appointments (uuid, app, type, timestamp, stop_seen, stop_timestamp, server_time)
	values (?,?,?,?,?,?,?)', 'recent-cancel', 'email_test', 'cancel',
	'' . ($now - 500_000), 'yes', '' . ($now - 2_000), '' . $now);
$db->query('insert into appointments (uuid, app, type, timestamp, stop_seen, stop_timestamp, server_time)
	values (?,?,?,?,?,?,?)', 'recent-measure', 'moon', 'measure',
	'' . ($now - 400_000), 'yes', '' . ($now - 3_000), '' . $now);
$db->query('insert into appointments (uuid, app, type, timestamp, stop_seen, stop_timestamp, server_time)
	values (?,?,?,?,?,?,?)', 'unstopped', 'email_test', 'stop',
	'' . ($now - 300_000), 'yes', undef, '' . $now);

my $closed_sql = "select app, type, timestamp, stop_timestamp from appointments "
	. "where stop_seen is not null and stop_timestamp is not null "
	. "and cast(stop_timestamp as integer) >= ? "
	. "order by cast(stop_timestamp as integer) desc";
my $closed = $db->query($closed_sql, $now - 600_000)->hashes;
is(scalar @{$closed}, 3, 'the range brings back the recent closed rows, including the measure');
my @sessions = grep { ($_->{'type'} // '') eq 'stop' || ($_->{'type'} // '') eq 'cancel' } @{$closed};
is_deeply([ sort map { $_->{'app'} } @sessions ], [ 'email_test', 'email_test' ],
	'only the closed sessions inside the window survive the type filter');
is_deeply([ sort map { $_->{'timestamp'} } @sessions ],
	[ '' . ($now - 600_000), '' . ($now - 500_000) ],
	'and they are the twin stop and the cancel, not the measure or range outsiders');

my $plan = join ' ', map { $_->{'detail'} // '' } @{
	$db->query("explain query plan $closed_sql", $now - 600_000)->hashes
};
like($plan, qr/idx16_appts/, 'the range seek reads the partial expression index');
unlike($plan, qr/TEMP B-TREE/i, 'and the index order means no temp b-tree sort');

done_testing();
