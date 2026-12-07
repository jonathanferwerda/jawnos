# tests-for: scripts/ledger_retention.pl
# covers:    the retention CLI - a dry run deletes nothing, an explicit apply ages
#           out only the selected table's old rows, a no-selector apply is
#           refused, and sync_seen/cache are never touched

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use DBI;
use JSON::PP ();
use POSIX qw(strftime);
use File::Temp qw(tempdir);
use Test::More;

# The script is a maintenance tool with no live-app dependency: main() takes a
# database path, opens it with DBI, and reports a plan. The test builds the two
# fixture tables (plus the tables the script must never touch) and drives main()
# in-process, so a delete never touches the house database.

my $root = "$FindBin::Bin/..";
require "$root/scripts/ledger_retention.pl";

my $DAY_MS = 86_400_000;

sub epoch_ms { return int(time() * 1000) }
sub epoch_s  { return int(time()) }

sub connect_db {
	my ($db) = @_;
	return DBI->connect("dbi:SQLite:dbname=$db", '', '', {
		RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_busy_timeout => 30000,
	});
}

sub count_rows {
	my ($db, $table) = @_;
	my $dbh = connect_db($db);
	my $n = $dbh->selectrow_array("select count(*) from $table");
	$dbh->disconnect;
	return $n + 0;
}

sub minute_key {
	my ($days_ago) = @_;
	return strftime('%Y-%m-%d %H:%M', localtime(epoch_s() - $days_ago * 86_400));
}

# where_calls: one old row, one blank-minute row and one recent row. Only the old
# row is past the 90-day default.
#
# window_events: an old timestamp, a recent timestamp with a live warranty, a
# recent timestamp with an expired warranty, a blank timestamp with an expired
# warranty, a blank timestamp with a blank warranty, and a recent row with none.
# The first, third and fourth go (age, expiry, expiry); the last three stay.
sub fixture {
	my $dir = tempdir(CLEANUP => 1);
	my $db = "$dir/fixture.db";
	my $dbh = connect_db($db);
	$dbh->do(q{
		CREATE TABLE where_calls (
			uuid VARCHAR(255), machine VARCHAR(255), minute VARCHAR(25),
			name VARCHAR(200), hit INT, hits INT, context VARCHAR(2000),
			ost VARCHAR(255), server_time VARCHAR(255)
		)
	});
	$dbh->do(q{
		CREATE TABLE window_events (
			uuid VARCHAR(255) unique, window_id VARCHAR(255), browser_tab_id VARCHAR(255),
			device_id VARCHAR(255), app VARCHAR(500), event VARCHAR(25),
			timestamp VARCHAR(25), server_time VARCHAR(255), hostname VARCHAR(500),
			user_agent LONGTEXT, room VARCHAR(255), warranty VARCHAR(25), ost VARCHAR(25)
		)
	});
	# Two tables the script must leave alone: peer sync state and the cache.
	$dbh->do('CREATE TABLE sync_seen (subcontext VARCHAR(255), machine VARCHAR(255), data LONGTEXT)');
	$dbh->do('CREATE TABLE cache (id VARCHAR(255), data LONGTEXT)');

	my $now = epoch_ms();
	my @where_rows = (
		{ uuid => 'where-old',    minute => minute_key(200) },
		{ uuid => 'where-blank',  minute => '' },
		{ uuid => 'where-recent', minute => minute_key(1) },
	);
	my $wins = $dbh->prepare(
		'insert into where_calls (uuid,machine,minute,name,hit,hits,context,ost,server_time)'
		. ' values (?,?,?,?,?,?,?,?,?)'
	);
	foreach my $r (@where_rows) {
		$wins->execute($r->{'uuid'}, 'test', $r->{'minute'}, 'probe', 1, 1, '{}', '', $now);
	}

	my @window_rows = (
		{ uuid => 'win-old',          timestamp => ($now - 200 * $DAY_MS), warranty => '' },
		{ uuid => 'win-recent',       timestamp => ($now - 1 * $DAY_MS),   warranty => ($now + 30 * $DAY_MS) },
		{ uuid => 'win-expired',      timestamp => ($now - 1 * $DAY_MS),   warranty => ($now - 5 * $DAY_MS) },
		{ uuid => 'win-blank-expire', timestamp => '',                     warranty => ($now - 5 * $DAY_MS) },
		{ uuid => 'win-blank-blank',  timestamp => '',                     warranty => '' },
		{ uuid => 'win-now',          timestamp => $now,                   warranty => '' },
	);
	my $wev = $dbh->prepare(
		'insert into window_events (uuid,window_id,browser_tab_id,device_id,app,event,'
		. 'timestamp,server_time,hostname,user_agent,room,warranty,ost)'
		. ' values (?,?,?,?,?,?,?,?,?,?,?,?,?)'
	);
	foreach my $r (@window_rows) {
		$wev->execute($r->{'uuid'}, 'w', 'tab', 'dev', 'app', 'open',
			$r->{'timestamp'}, $now, 'host', '', 'room', $r->{'warranty'}, '');
	}

	my $sync = $dbh->prepare('insert into sync_seen (subcontext,machine,data) values (?,?,?)');
	$sync->execute($_, 'test', 'state') foreach qw/one two three four/;
	my $cache = $dbh->prepare('insert into cache (id,data) values (?,?)');
	$cache->execute($_, 'blob') foreach qw/a b c/;

	$dbh->disconnect;
	return ($dir, $db);
}

sub run_cli {
	my @args = @_;
	my $buf = '';
	open my $fh, '>', \$buf or die "capture: $!";
	my $rc;
	{
		local *STDOUT = $fh;
		$rc = main(@args);
	}
	close $fh;
	return ($rc, $buf);
}

# --- the dry run is the default and deletes nothing --------------------------
{
	my ($dir, $db) = fixture();
	my ($rc, $out) = run_cli('--db', $db, '--json');
	is($rc, 0, 'dry run exits 0');
	my $data = eval { JSON::PP::decode_json($out) };
	is(ref $data, 'HASH', 'dry run prints one JSON object');
	is($data->{'apply'}, 0, 'and says it did not apply');
	is($data->{'where_calls'}{'rows_before'}, 3, 'three where_calls rows before');
	is($data->{'where_calls'}{'delete_rows'}, 1, 'one where_calls row is past the 90-day default');
	is($data->{'where_calls'}{'deleted'}, 0, 'the where_calls dry run deletes nothing');
	is($data->{'window_events'}{'rows_before'}, 6, 'six window_events rows before');
	is($data->{'window_events'}{'old_rows'}, 1, 'one is past the 60-day window');
	is($data->{'window_events'}{'expired_warranty_rows'}, 2, 'two carry an expired warranty');
	is($data->{'window_events'}{'delete_rows'}, 3, 'the window selection is age plus expiry');
	is($data->{'delete_rows'}, 4, 'the preview names four rows in total');
	is(count_rows($db, 'where_calls'), 3, 'no where_calls row was deleted');
	is(count_rows($db, 'window_events'), 6, 'no window_events row was deleted');
	is(count_rows($db, 'sync_seen'), 4, 'sync_seen is untouched');
	is(count_rows($db, 'cache'), 3, 'cache is untouched');
}

# --- an explicit apply deletes only the old rows -----------------------------
{
	my ($dir, $db) = fixture();
	my ($rc, $out) = run_cli('--db', $db, '--apply', '--where-days', '90', '--window-days', '60', '--json');
	is($rc, 0, '--apply with both selectors exits 0');
	my $data = eval { JSON::PP::decode_json($out) };
	is($data->{'where_calls'}{'deleted'}, 1, 'one where_calls row deleted');
	is($data->{'where_calls'}{'rows_after'}, 2, 'two where_calls rows remain');
	is($data->{'window_events'}{'deleted'}, 3, 'three window_events rows deleted');
	is($data->{'window_events'}{'rows_after'}, 3, 'three window_events rows remain');
	is($data->{'deleted'}, 4, 'four rows deleted in total');
	is(count_rows($db, 'where_calls'), 2, 'the old where_calls row is gone');
	is(count_rows($db, 'window_events'), 3, 'the old and expired window rows are gone');
	is(count_rows($db, 'sync_seen'), 4, 'sync_seen is still untouched');
	is(count_rows($db, 'cache'), 3, 'cache is still untouched');

	my $dbh = connect_db($db);
	is($dbh->selectrow_array("select count(*) from where_calls where uuid = 'where-old'") + 0,
		0, 'the 200-day where_calls row was deleted');
	is($dbh->selectrow_array("select count(*) from where_calls where uuid = 'where-recent'") + 0,
		1, 'the recent where_calls row was kept');
	is($dbh->selectrow_array("select count(*) from where_calls where uuid = 'where-blank'") + 0,
		1, 'the blank-minute where_calls row was kept');
	is($dbh->selectrow_array("select count(*) from window_events where uuid = 'win-old'") + 0,
		0, 'the old window row was deleted');
	is($dbh->selectrow_array("select count(*) from window_events where uuid = 'win-expired'") + 0,
		0, 'the expired-warranty window row was deleted');
	is($dbh->selectrow_array("select count(*) from window_events where uuid = 'win-blank-expire'") + 0,
		0, 'the blank-timestamp expired-warranty row was deleted');
	is($dbh->selectrow_array("select count(*) from window_events where uuid = 'win-blank-blank'") + 0,
		1, 'a blank timestamp and blank warranty are left alone');
	is($dbh->selectrow_array("select count(*) from window_events where uuid = 'win-recent'") + 0,
		1, 'a recent row with a live warranty is kept');
	$dbh->disconnect;
}

# --- an apply with no explicit selector is refused ---------------------------
{
	my ($dir, $db) = fixture();
	my ($rc, $out) = run_cli('--db', $db, '--apply', '--json');
	is($rc, 1, '--apply with no selector exits 1');
	like($out, qr/refusing to apply: no explicit selector/, 'and says why');
	is(count_rows($db, 'where_calls'), 3, 'no where_calls row was deleted');
	is(count_rows($db, 'window_events'), 6, 'no window_events row was deleted');
	is(count_rows($db, 'sync_seen'), 4, 'sync_seen is untouched');
}

# --- one selector touches only its own table ---------------------------------
{
	my ($dir, $db) = fixture();
	my ($rc, $out) = run_cli('--db', $db, '--apply', '--where-days', '90', '--json');
	is($rc, 0, '--apply --where-days alone exits 0');
	my $data = eval { JSON::PP::decode_json($out) };
	is($data->{'where_calls'}{'deleted'}, 1, 'the where_calls old row is deleted');
	is(count_rows($db, 'where_calls'), 2, 'the old where_calls row is gone');
	is(count_rows($db, 'window_events'), 6, 'window_events was not selected and is untouched');
	is(count_rows($db, 'sync_seen'), 4, 'sync_seen is untouched');
	is(count_rows($db, 'cache'), 3, 'cache is untouched');
}

done_testing();
