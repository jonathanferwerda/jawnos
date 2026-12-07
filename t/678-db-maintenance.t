# tests-for: scripts/db_maintenance.pl scripts/settings_prune.pl scripts/notifications_retention.pl scripts/systemd/jawnos-db-maintenance.service scripts/systemd/jawnos-db-maintenance.timer scripts/systemd/README.md
# covers:    the stopped-tree maintenance pass - the control-socket gate (and
#           that --force cannot bypass it), the dry run, the DBI VACUUM (never
#           the sqlite3 CLI), the settings/notification effects, and idempotence

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use DBI;
use File::Temp qw(tempdir);
use JSON::PP ();
use Test::More;

my $root = "$FindBin::Bin/..";
chdir $root or die "chdir $root: $!";
require "$root/scripts/db_maintenance.pl";

my $DAY_MS = 86_400_000;

sub epoch_ms { return int(time() * 1000) }

sub connect_db {
	my ($db) = @_;
	return DBI->connect("dbi:SQLite:dbname=$db", '', '', {
		RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_busy_timeout => 30000,
	});
}

sub file_size {
	my @st = stat($_[0]);
	return $st[7] || 0;
}

sub slurp {
	my ($path) = @_;
	open(my $fh, '<', $path) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text // '';
}

sub count_rows {
	my ($db, $table, $where) = @_;
	my $dbh = connect_db($db);
	my $sql = "select count(*) from $table" . (defined $where ? " where $where" : '');
	my $n = $dbh->selectrow_array($sql);
	$dbh->disconnect;
	return $n + 0;
}

sub backups {
	my ($dir) = @_;
	return grep { -f $_ } glob("$dir/*.retention-*.db");
}

# Settings: a payload key, an orphan, a cards draw carrying a stream, and an
# ordinary setting. Notifications: one blank timestamp (the retention target),
# one old row and one recent row (both kept by --blank). The FTS5 table mirrors
# the house database, which is why the CLI without FTS5 is the wrong VACUUM.
sub fixture {
	my $dir = tempdir(CLEANUP => 1);
	my $db = "$dir/fixture.db";
	my $dbh = connect_db($db);
	$dbh->do(q{
		CREATE TABLE settings (
			setting TEXT, value TEXT, timestamp TEXT,
			id INTEGER PRIMARY KEY AUTOINCREMENT, app TEXT, server_time TEXT,
			device TEXT, browser_tab_id TEXT, uuid TEXT, ost TEXT, subsetting TEXT
		)
	});
	$dbh->do(q{
		CREATE TABLE notifications (
			timestamp VARCHAR(255), message VARCHAR(500), title VARCHAR(255),
			tag VARCHAR(500), key VARCHAR(500), id INT, image VARCHAR(500),
			uuid VARCHAR(255) unique, server_time VARCHAR(50), ost VARCHAR(25),
			role VARCHAR(100), app VARCHAR(255)
		)
	});
	$dbh->do('CREATE VIRTUAL TABLE notes USING fts5(body)');
	$dbh->do("INSERT INTO notes (body) VALUES ('hello world')");

	my $draws = JSON::PP::encode_json([
		{ cards => [ 'the moon', 'the sun' ], title => 'a reading', timestamp => 1, stream => ('x' x 5000) },
	]);
	my $ins = $dbh->prepare('insert into settings (app, setting, value, device, server_time) values (?,?,?,?,?)');
	$ins->execute('cards', 'spread', $draws, 'all', 1);
	$ins->execute('x' x 5000, 'probe', 'on', 'all', 2);
	$ins->execute('__orphan_abc_2', 'note', 'gone', 'all', 3);
	$ins->execute('me', 'my_name', 'Dan', 'all', 4);

	my $now = epoch_ms();
	my $ni = $dbh->prepare(
		'insert into notifications (timestamp,message,title,tag,key,id,image,uuid,server_time,ost,role,app)'
		. ' values (?,?,?,?,?,?,?,?,?,?,?,?)'
	);
	$ni->execute('', 'blank', 'title', '', '', 0, '', 'u-blank', $now, '', '0', 'test');
	$ni->execute(($now - 60 * $DAY_MS) . '', 'old', 'title', '', '', 0, '', 'u-old', $now, '', '0', 'test');
	$ni->execute($now . '', 'recent', 'title', '', '', 0, '', 'u-recent', $now, '', '0', 'test');
	$dbh->disconnect;
	return ($dir, $db);
}

# Run the in-process main() with stdout captured.
sub run_main {
	my @args = @_;
	my $buf = '';
	local *STDOUT;
	open STDOUT, '>', \$buf or die "capture: $!";
	my $rc = main(@args);
	close STDOUT;
	return ($rc, $buf);
}

# --- a live tree is a successful skip, even with --force ----------------------
{
	my ($dir, $db) = fixture();
	my $home = tempdir(CLEANUP => 1);
	mkdir "$home/.president" or die "mkdir: $!";
	open(my $c, '>', "$home/.president/control") or die "control: $!";
	print $c "x";
	close $c;
	local $ENV{'HOME'} = $home;

	my $before_size = file_size($db);
	my ($rc, $out) = run_main('--db', $db, '--apply');
	is($rc, 0, 'a live tree is a successful skip');
	like($out, qr/skipped: tree running/, 'and says it skipped');
	is(count_rows($db, 'settings'), 4, 'settings are untouched while the tree runs');
	is(count_rows($db, 'notifications'), 3, 'notifications are untouched');
	is(file_size($db), $before_size, 'the file did not change');
	is(scalar backups($dir), 0, 'no retention backup was written');

	($rc, $out) = run_main('--db', $db, '--apply', '--force');
	is($rc, 0, '--force still exits 0');
	like($out, qr/skipped: tree running/, '--force cannot bypass the live check');
	is(count_rows($db, 'settings'), 4, 'and --force wrote nothing');
	is(scalar backups($dir), 0, 'and took no backup');
}

# --- the dry run reports the plan and writes nothing -------------------------
{
	my ($dir, $db) = fixture();
	my $home = tempdir(CLEANUP => 1);
	local $ENV{'HOME'} = $home;

	my $before_size = file_size($db);
	my ($rc, $out) = run_main('--db', $db, '--dry-run');
	is($rc, 0, 'a dry run exits 0');
	like($out, qr/\(dry run\)/, 'and names itself a dry run');
	like($out, qr/vacuum:\s+dry-run/, 'without vacuuming');
	is(count_rows($db, 'settings'), 4, 'the settings rows are untouched');
	is(count_rows($db, 'notifications'), 3, 'the notification rows are untouched');
	is(file_size($db), $before_size, 'the file is untouched');
	is(scalar backups($dir), 0, 'and no backup is taken');
	like($out, qr/settings_prune:/, 'it reports the settings plan');
	like($out, qr/notifications_retention:/, 'and the notification plan');
}

# --- apply prunes, retains and VACUUMs on DBI, then is idempotent ------------
{
	my ($dir, $db) = fixture();
	my $home = tempdir(CLEANUP => 1);
	local $ENV{'HOME'} = $home;

	# A sqlite3 that always fails proves the VACUUM did not go through it. The
	# system CLI is the wrong tool here: it may lack FTS5 and cannot open the DB.
	my $bin = tempdir(CLEANUP => 1);
	open(my $stub, '>', "$bin/sqlite3") or die "stub: $!";
	print $stub "#!/bin/sh\nexit 1\n";
	close $stub;
	chmod 0755, "$bin/sqlite3";
	local $ENV{'PATH'} = "$bin:$ENV{'PATH'}";

	my $before_size = file_size($db);
	my ($rc, $out) = run_main('--db', $db, '--apply');
	is($rc, 0, 'apply exits 0') or diag($out);
	like($out, qr/vacuum:\s+done/, 'the VACUUM ran on DBI, not the failing sqlite3 CLI');

	is(count_rows($db, 'settings', 'length(app) > 100'), 0, 'the payload key is gone');
	is(count_rows($db, 'settings', "app like '__orphan%'"), 0, 'the orphan row is gone');
	is(count_rows($db, 'settings', "app = 'me' and setting = 'my_name'"), 1,
		'an ordinary setting survives');

	my $dbh = connect_db($db);
	my $cards = $dbh->selectrow_hashref("select value from settings where app = 'cards'");
	my $list = JSON::PP::decode_json($cards->{'value'});
	is_deeply($list->[0]->{'cards'}, [ 'the moon', 'the sun' ], 'the card draw survives');
	ok(!exists $list->[0]->{'stream'}, 'the image stream is stripped');
	is($dbh->selectrow_array("select count(*) from notes where notes match 'hello'") + 0, 1,
		'an FTS5 table still reads after the vacuum');
	$dbh->disconnect;

	is(count_rows($db, 'notifications'), 2, 'the blank notification is gone');
	is(count_rows($db, 'notifications', 'cast(timestamp as integer) > 0'), 2,
		'the timestamped notifications are kept');
	is(scalar backups($dir), 1, 'the retention delete took one verified backup');
	ok(file_size($db) <= $before_size, 'the vacuum did not grow the file');

	my $after_first = file_size($db);
	my ($rc2, $out2) = run_main('--db', $db, '--apply');
	is($rc2, 0, 'a second apply exits 0') or diag($out2);
	like($out2, qr/vacuum:\s+skipped-nothing-to-reclaim/, 'and skips a VACUUM with nothing to reclaim');
	is(count_rows($db, 'settings'), 2, 'the settings row count holds');
	is(count_rows($db, 'notifications'), 2, 'the notification row count holds');
	is(file_size($db), $after_first, 'the file is unchanged');
	is(scalar backups($dir), 1, 'no second backup is taken');
}

# --- the timer is the schedule and names the script --------------------------
{
	my $service = "$root/scripts/systemd/jawnos-db-maintenance.service";
	my $timer = "$root/scripts/systemd/jawnos-db-maintenance.timer";
	my $readme = "$root/scripts/systemd/README.md";

	ok(-f $service, 'the service unit exists');
	ok(-f $timer, 'the timer unit exists');

	my $svc = slurp($service);
	like($svc, qr{scripts/db_maintenance\.pl}, 'the service runs db_maintenance.pl');
	like($svc, qr/--apply/, 'in its apply form');
	like($svc, qr/^Type=oneshot/m, 'as a oneshot');

	my $tmr = slurp($timer);
	like($tmr, qr/^OnCalendar=\*-\*-\* 04:00:00$/m, 'the timer fires daily at 04:00');
	like($tmr, qr/^Persistent=true$/m, 'and catches a missed run after a boot');
	like($tmr, qr/^Unit=jawnos-db-maintenance\.service$/m, 'firing the service');

	ok(-f $readme, 'the install note exists');
	like(slurp($readme), qr/jawnos-db-maintenance\.timer/, 'and names the timer to enable');
}

done_testing();
