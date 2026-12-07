# tests-for: scripts/notifications_retention.pl
# covers:    the retention CLI - the blank/old/recent split, the blank-only and
#           age-only selectors, the dry run, the verified backup, and the two
#           refusals that stand between an empty filter and the delete

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use DBI;
use JSON::PP ();
use File::Temp qw(tempdir);
use Test::More;

# The script is a maintenance tool with no live-app dependency: main() takes a
# database path, opens it with DBI, and reports a plan. The test builds the
# fixture table and drives main() in-process, so a delete never touches the
# house database and the refusals are pinned.

my $root = "$FindBin::Bin/..";
require "$root/scripts/notifications_retention.pl";

my $DAY = 86_400_000;

sub epoch_ms { return int(time() * 1000) }

sub connect_db {
	my ($db) = @_;
	return DBI->connect("dbi:SQLite:dbname=$db", '', '', {
		RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_busy_timeout => 30000,
	});
}

sub count_rows {
	my ($db) = @_;
	my $dbh = connect_db($db);
	my $n = $dbh->selectrow_array('select count(*) from notifications');
	$dbh->disconnect;
	return $n + 0;
}

# Eight rows: four with no usable timestamp (empty, whitespace, NULL and the
# legacy negative value the audit called blank), two older than the 30-day
# window, and two inside it.
sub fixture {
	my $dir = tempdir(CLEANUP => 1);
	my $db = "$dir/fixture.db";
	my $dbh = connect_db($db);
	$dbh->do(q{
		CREATE TABLE notifications (
			timestamp VARCHAR(255), message VARCHAR(500), title VARCHAR(255),
			tag VARCHAR(500), key VARCHAR(500), id INT, image VARCHAR(500),
			uuid VARCHAR(255) unique, server_time VARCHAR(50), ost VARCHAR(25),
			role VARCHAR(100), app VARCHAR(255)
		)
	});
	my $now = epoch_ms();
	my @rows = (
		{ timestamp => '',                    message => 'blank empty',   uuid => 'blank-empty' },
		{ timestamp => '   ',                 message => 'blank spaces',  uuid => 'blank-spaces' },
		{ timestamp => undef,                 message => 'blank null',    uuid => 'blank-null' },
		{ timestamp => '-107777198658667816', message => 'legacy value',  uuid => 'blank-legacy' },
		{ timestamp => ($now - 60 * $DAY) . '', message => 'old 60 days',  uuid => 'old-60' },
		{ timestamp => ($now - 45 * $DAY) . '', message => 'old 45 days',  uuid => 'old-45' },
		{ timestamp => ($now - 1 * $DAY) . '',  message => 'recent 1 day', uuid => 'recent-1' },
		{ timestamp => $now . '',               message => 'recent now',   uuid => 'recent-now' },
	);
	my $insert = $dbh->prepare(
		'insert into notifications (timestamp,message,title,tag,key,id,image,uuid,server_time,ost,role,app)'
		. ' values (?,?,?,?,?,?,?,?,?,?,?,?)'
	);
	foreach my $r (@rows) {
		$insert->execute($r->{'timestamp'}, $r->{'message'}, 'title', '', '', 0, '',
			$r->{'uuid'}, $now, '', '0', 'test');
	}
	$dbh->disconnect;
	return ($dir, $db);
}

sub backups_in {
	my ($dir) = @_;
	return grep { -f $_ } glob("$dir/*.retention-*.db");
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
	is($data->{'rows_before'}, 8, 'eight rows before');
	is($data->{'blank_rows'}, 4, 'four have no usable timestamp');
	is($data->{'old_rows'}, 2, 'two are older than 30 days');
	is($data->{'recent_rows'}, 2, 'two are inside the window');
	is($data->{'delete_rows'}, 6, 'the default selects the blank and the old rows');
	is($data->{'keep_rows'}, 2, 'and keeps the recent two');
	is($data->{'deleted'}, 0, 'nothing was deleted');
	is(count_rows($db), 8, 'the database still holds all eight rows');
	is(scalar(backups_in($dir)), 0, 'a dry run takes no backup and writes nothing');
}

# --- --blank narrows the run to the blank rows only --------------------------
{
	my ($dir, $db) = fixture();
	my ($rc, $out) = run_cli('--db', $db, '--apply', '--blank');
	is($rc, 0, '--apply --blank exits 0');
	like($out, qr/deleted 4 row\(s\)/, 'it names the four blank rows');
	is(count_rows($db), 4, 'the old and recent rows are kept');
	my @backups = backups_in($dir);
	is(scalar @backups, 1, 'one verified backup was written');
	my $backup = DBI->connect("dbi:SQLite:dbname=$backups[0]", '', '', { RaiseError => 1, PrintError => 0 });
	is($backup->selectrow_array('select count(*) from notifications') + 0, 8,
		'and it holds the pre-delete rows');
	$backup->disconnect;
}

# --- --keep-days 30 selects the old rows only --------------------------------
{
	my ($dir, $db) = fixture();
	my ($rc, $out) = run_cli('--db', $db, '--apply', '--keep-days', '30');
	is($rc, 0, '--apply --keep-days 30 exits 0');
	like($out, qr/deleted 2 row\(s\)/, 'it deletes the two old rows');
	is(count_rows($db), 6, 'the blank and recent rows are kept');
	my $dbh = connect_db($db);
	is($dbh->selectrow_array("select count(*) from notifications where timestamp is null or trim(timestamp) = '' or cast(timestamp as integer) <= 0") + 0,
		4, 'the four blank rows are untouched');
	is($dbh->selectrow_array('select count(*) from notifications where cast(timestamp as integer) > 0 and cast(timestamp as integer) >= ' . (epoch_ms() - 30 * $DAY)) + 0,
		2, 'the two recent rows are untouched');
	$dbh->disconnect;
}

# --- no filter is refused, and nothing is written ----------------------------
{
	my ($dir, $db) = fixture();
	my ($rc, $out) = run_cli('--db', $db, '--apply', '--no-blank', '--keep-days', '0');
	is($rc, 1, '--apply with no filter exits 1');
	like($out, qr/refusing to apply: no filter selected/, 'and says why');
	is(count_rows($db), 8, 'no row was deleted');
	is(scalar(backups_in($dir)), 0, 'and no backup was taken');
}

# --- a full clear needs the second confirmation ------------------------------
{
	my ($dir, $db) = fixture();
	my ($rc, $out) = run_cli('--db', $db, '--apply', '--all');
	is($rc, 1, '--apply --all without --yes exits 1');
	like($out, qr/refusing to apply --all without --yes/, 'and says why');
	is(count_rows($db), 8, 'no row was deleted');

	($rc, $out) = run_cli('--db', $db, '--apply', '--all', '--yes');
	is($rc, 0, '--apply --all --yes exits 0');
	like($out, qr/deleted 8 row\(s\)/, 'and clears the table');
	is(count_rows($db), 0, 'the table is empty');
}

# --- the backup refusal stops the delete -------------------------------------
{
	my ($dir, $db) = fixture();
	my $blocked = "$dir/not-a-file";
	mkdir $blocked or die "mkdir: $!";
	my ($rc, $out) = run_cli('--db', $db, '--apply', '--blank', '--backup', $blocked);
	is($rc, 1, 'an impossible backup path refuses the run');
	like($out, qr/refusing to apply: backup path already exists/, 'naming the backup');
	is(count_rows($db), 8, 'and no row was deleted');
}

# --- the vacuum is only ever explicitly asked for ----------------------------
{
	my ($dir, $db) = fixture();
	my ($rc, $out) = run_cli('--db', $db, '--vacuum');
	is($rc, 1, '--vacuum without --apply exits 1');
	like($out, qr/vacuum needs --apply/, 'and says it will not write');
	is(count_rows($db), 8, 'no row was deleted');
}

done_testing();
