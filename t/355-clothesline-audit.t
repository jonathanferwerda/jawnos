# tests-for: scripts/clothesline_audit.pl
# covers:    the read-only clothesline audit - one block per learned day, the
#            rest that opened it, the profile summary and the night window on
#            the house clock, the --json form, and the promise that a run
#            writes nothing to the database.
#
# The audit is driven as a process against a throwaway store (JAWNOS_STORE_DIR)
# holding three dense, minute-level days and an empty websockets table. The days
# are UTC and the seeded clock_timezone is UTC, so the house clock in the report
# is the fixture's own clock whatever the box is set to.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use JSON::PP ();
use Digest::SHA qw(sha256_hex);

eval { require Mojo::SQLite; 1 } or plan skip_all => 'Mojo::SQLite is not installed';
eval { require Time::Local; 1 } or plan skip_all => 'Time::Local is not installed';
require IPC::Open3;
require Symbol;
require Time::Local;

my $root = File::Spec->rel2abs("$FindBin::Bin/..");
my $script = "$root/scripts/clothesline_audit.pl";
plan skip_all => "no audit script at $script" unless -f $script;

# --- a throwaway store --------------------------------------------------------

my $dir = tempdir('clothesline-audit-XXXXXX', TMPDIR => 1, CLEANUP => 1);
make_path("$dir/database", "$dir/run", "$dir/.president");

open(my $cfg, '>', "$dir/config.json") or die "config: $!";
print $cfg JSON::PP->new->canonical->encode({
	device => 'computer', language => 'en', environment => 'test',
	logfile => "$dir/manager.log", port => '3000', working_port => '3001', ws_port => '3001',
});
close $cfg;

my $db_file = "$dir/database/jawnos.db";
my $sql = Mojo::SQLite->new("sqlite:$db_file");
my $dbh = $sql->db;
$dbh->query(q{create table appointments (app varchar(500), timestamp varchar(25), stop_timestamp varchar(25), type varchar(500), source varchar(100), source_uuid varchar(255), subtype varchar(255), uuid varchar(255) unique, model varchar(255), options longtext)});
# The audit's place history reads the GPS track before it falls back to the
# appointments themselves; a fixture without this table made the audit exit 2
# before it could print a day.
$dbh->query(q{create table continent (latitude varchar(25), longitude varchar(25), timestamp varchar(25), server_time varchar(500), uuid varchar(255) unique)});
$dbh->query(q{create table settings (setting varchar(50), value varchar(50), timestamp varchar(25), id integer primary key autoincrement, app varchar(50), server_time varchar(500), device varchar(255))});
$dbh->query(q{create table websockets (timestamp varchar(255), server_time varchar(255), connected varchar(25), type varchar(25), browser_tab_id varchar(255), user_agent text, remote_address varchar(255))});
$dbh->query(q{insert into settings (setting, value, app, device) values (?, ?, ?, ?)}, 'clock_timezone', 'UTC', 'misc', 'computer');

# Three dense days: a step every two minutes from 08:00 to 22:00 with a
# sixty-minute lunch, covering all five parts of the day, and the night is a real rest.
my @apps = qw(wake_up coffee water vape dump facebook breakfast water coffee vape make_up_bed);
my @now = gmtime(time());
my $today0 = Time::Local::timegm(0, 0, 0, $now[3], $now[4], $now[5]);
my $inserted = 0;
for my $off (3, 2, 1) {
	my $base = $today0 - ($off * 86400);
	my $k = 0;
	for (my $minute = 8 * 60; $minute <= 22 * 60; $minute += 2) {
		next if $minute >= 13 * 60 && $minute < 14 * 60;   # the lunch pause
		my $ms = ($base + $minute * 60) * 1000;
		$dbh->query(q{insert into appointments (app, timestamp, stop_timestamp, type, source, source_uuid) values (?, ?, ?, ?, ?, ?)},
			$apps[$k++ % scalar @apps], $ms, '', 'stop', 'press', '');
		$inserted++;
	}
}
cmp_ok($inserted, '>', 100, 'the fixture seeded a dense window');
# Two pill opens: one in the head, taken as a press a minute later; one in the
# tail, not taken. The audit pairs each with the first press of the same app
# inside ten minutes.
$dbh->query(q{create table clothesline_opens (uuid varchar(255) unique, app varchar(500), timestamp varchar(25), rank varchar(25), wave varchar(25), in_head varchar(25), browser_tab_id varchar(255), device_id varchar(255), hostname varchar(500), server_time varchar(255), ost varchar(25), warranty varchar(25))});
my $open_ms = ($today0 - 86400 + 8 * 3600) * 1000 - 60000;
$dbh->query(q{insert into clothesline_opens (uuid, app, timestamp, rank, wave, in_head) values (?,?,?,?,?,?)},
	'open-head', 'wake_up', $open_ms, 1, 0, 1);
$dbh->query(q{insert into clothesline_opens (uuid, app, timestamp, rank, wave, in_head) values (?,?,?,?,?,?)},
	'open-tail', 'dinner', $open_ms, '', 1, 0);
# The head the rail actually hung: two pills in the routine under way, both
# taken soon after. The audit's HANGS section measures the exposure the opens
# table cannot see.
$dbh->query(q{create table clothesline_hangs (uuid varchar(255) unique, timestamp varchar(25), day_start varchar(25), profile varchar(25), pause varchar(25), current_wave varchar(25), wave_count varchar(25), source varchar(25), head text, hash varchar(100), browser_tab_id varchar(255), device_id varchar(255), hostname varchar(500), server_time varchar(255), ost varchar(25), warranty varchar(25))});
my $hang_head = JSON::PP::encode_json([ { app => 'wake_up', wave => 0, rank => 1 }, { app => 'coffee', wave => 0, rank => 2 } ]);
$dbh->query(q{insert into clothesline_hangs (uuid, timestamp, current_wave, wave_count, source, head, hash) values (?,?,?,?,?,?,?)},
	'hang-head', $open_ms, 0, 1, 'learned', $hang_head, 'hash-head');
# A head from earlier the same morning, shown but never pressed: the audit
# names the apps that account for a position's missed showings.
my $miss_head = JSON::PP::encode_json([ { app => 'water', wave => 0, rank => 1 }, { app => 'dinner', wave => 0, rank => 2 } ]);
my $miss_ms = $open_ms - (3 * 3600 * 1000);
$dbh->query(q{insert into clothesline_hangs (uuid, timestamp, current_wave, wave_count, source, head, hash) values (?,?,?,?,?,?,?)},
	'hang-miss', $miss_ms, 0, 1, 'learned', $miss_head, 'hash-miss');
# Leave a clean WAL database: the app's connection only re-issues WAL when the
# file is not already in it, so this keeps the run a pure read.
$dbh->query('PRAGMA journal_mode=WAL');
$dbh->query('PRAGMA wal_checkpoint(TRUNCATE)');
$dbh->disconnect;
undef $sql;

ok(-s $db_file > 5000, 'the fixture database is large enough not to be bootstrapped');

sub db_hash {
	open(my $fh, '<', $db_file) or die "read $db_file: $!";
	binmode $fh;
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return sha256_hex($bytes);
}
my $before = db_hash();

# --- run the script -----------------------------------------------------------

sub run_script {
	my (@args) = @_;
	my ($out, $err) = ('', '');
	my $err_fh = Symbol::gensym();
	my $pid;
	{
		local %ENV = (%ENV,
			JAWNOS_STORE_DIR => $dir,
			JAWNOS_RUN_DIR => "$dir/run",
			HOME => $dir,
			TZ => 'UTC',
		);
		delete $ENV{'JAWNOS_DIR'};
		$pid = IPC::Open3::open3(my $in, my $out_fh, $err_fh, $^X, $script, @args);
		close $in;
		local $/;
		$out = <$out_fh>;
		$err = <$err_fh>;
		close $out_fh;
		close $err_fh;
	}
	waitpid($pid, 0);
	my $rc = $? >> 8;
	$out = '' unless defined $out;
	$err = '' unless defined $err;
	return ($rc, $out, $err);
}

my ($rc, $out, $err) = run_script('--days', 4);
is($rc, 0, 'the audit exits 0') or diag("stderr: $err");
like($out, qr/^== DAYS$/m, 'it prints the day section');
like($out, qr/^== PROFILES$/m, 'and the profile section');
like($out, qr/done - nothing written\./, 'and says it wrote nothing');

my @date_lines = grep { /^\d{4}-\d{2}-\d{2} \w{3}  / } split /\n/, $out;
is(scalar @date_lines, 3, 'one block per seeded day');
my @wave_lines = grep { /waves 5, gap 10m/ } split /\n/, $out;
is(scalar @wave_lines, 3, 'each day carries its five routines and their gap');

like($out, qr/opened by rest 22:00->08:00 \(10h 00m, mid 03:00, profile 0\)/,
	'the rest that opened a day is printed with its profile');
like($out, qr/^\s+profile 0 \*\s+2 rest\(s\)\s+22:00->08:00\s+opener wake_up/m,
	'the learned profile is summarised and marked selected');
like($out, qr/^night window 22:00->08:00 over 2 rest\(s\)/m,
	'and the learned night window is printed');
like($out, qr/^\s+head now: /m, 'the newest day carries the rail head');
like($out, qr/liveness: none \(no retained sockets\)/, 'empty sockets are reported as no liveness');
like($out, qr/^== SELF-TEST$/m, 'it prints the self-test section');
like($out, qr/target 90%/, 'with the 90% target');
like($out, qr/^== OPENS$/m, 'it prints the opens section');
like($out, qr/2 open\(s\), 1 became a press within 10 min \(50%\)/, 'the shown-to-taken rate is printed');
like($out, qr/rank1\s+1 open\(s\)\s+100% taken/, 'a rank-1 open that was taken');
like($out, qr/tail\s+1 open\(s\)\s+0% taken/, 'a tail open that was not');
like($out, qr/^== HANGS$/m, 'it prints the hangs section');
like($out, qr/2 head\(s\) hung, 4 pill\(s\) shown/, 'the hung heads and their pills are counted');
like($out, qr/head pills pressed within 10 min: 50% \(2\/4\)/, 'two of the four head pills were taken');
like($out, qr/position 1: 2 shown, 1 pressed \(50%\)/, 'each position is reported as shown and pressed');
like($out, qr/missed: water 0\/1/, 'and the app behind the missed showing is named');
like($out, qr/position 2: 2 shown, 1 pressed \(50%\)/, 'and the next position too');
like($out, qr/missed: dinner 0\/1/, 'with its own missed app');
like($out, qr/first pill was the next press: 50% \(1\/2\)/, 'and the first pill led to the next press');

is(db_hash(), $before, 'the text run leaves the database byte-for-byte unchanged');

($rc, $out, $err) = run_script('--days', 4, '--hangs');
is($rc, 0, 'the hangs run exits 0') or diag("stderr: $err");
like($out, qr/^== HEAD HISTORY \(newest first\)$/m, 'the head history section is printed');
like($out, qr/learned\s+wave 0\s+wake_up -> coffee/, 'with the hung head in its own order');
is(db_hash(), $before, 'the hangs run writes nothing either');

# The lead column arrived after the table did. An older table still reports its
# opens (no by-lead cut); once the column is there the audit cuts the takes by
# how far ahead of the head's first pill the clicked one sat.
my $later_sql = Mojo::SQLite->new("sqlite:$db_file");
my $later = $later_sql->db;
$later->query('alter table clothesline_opens add column lead varchar(25)');
$later->query(q{update clothesline_opens set lead = ? where uuid = ?}, '0', 'open-head');
$later->query(q{update clothesline_opens set lead = ? where uuid = ?}, '', 'open-tail');
$later->query('PRAGMA journal_mode=WAL');
$later->query('PRAGMA wal_checkpoint(TRUNCATE)');
$later->disconnect;
undef $later_sql;
$before = db_hash();

($rc, $out, $err) = run_script('--days', 4, '--replay', '--replay-step', 40);
is($rc, 0, 'the replay run exits 0') or diag("stderr: $err");
like($out, qr/^== REPLAY$/m, 'the replay section is printed');
like($out, qr/lead 0\s+1 open\(s\)\s+100% taken/, 'a pill in the routine under way is taken');
like($out, qr/lead unknown\s+1 open\(s\)\s+0% taken/, 'a tail pill has no lead and is not taken');
like($out, qr/next step: top-1 /, 'the replay reports the next-step hit rate');
is(db_hash(), $before, 'the replay run writes nothing either');

# --- --json is the same data, and still writes nothing ------------------------

($rc, $out, $err) = run_script('--days', 4, '--json', '--replay', '--replay-step', 40, '--hangs');
is($rc, 0, '--json exits 0') or diag("stderr: $err");
my $j = eval { JSON::PP::decode_json($out) };
ok(ref $j eq 'HASH', '--json emits a structure') or diag("stdout: $out");
is(scalar @{ $j->{'days'} || [] }, 3, 'with one day entry per seeded day');
is($j->{'zone'}, 'UTC', 'read on the house clock');
is($j->{'liveness'}{'used'}, 0, 'and records that liveness did not reach the segments');
is($j->{'night_window'}{'start_hour'}, 22, 'the night window start is in the structure');
is($j->{'night_window'}{'stop_hour'}, 8, 'and its stop');
is($j->{'days'}[1]{'state'}, 'closed', 'the middle day closed at its night');
is($j->{'days'}[2]{'state'}, 'resting', 'the newest day is resting at its night');
ok($j->{'days'}[2]{'rest'}, 'the newest day names the rest that opened it');
ok($j->{'days'}[2]{'head'}, 'and only the newest day carries a head');
is($j->{'self_test'}{'target'}, 90, 'the self-test target is in the structure');
is($j->{'self_test'}{'verdict'}, 'too_little', 'and its too-little verdict');
is($j->{'opens'}{'known'}, 1, 'the opens table is known');
is($j->{'opens'}{'total'}, 2, 'both opens are in the structure');
is($j->{'opens'}{'taken'}, 1, 'one became a press');
is($j->{'hangs'}{'known'}, 1, 'the hangs table is known');
is($j->{'hangs'}{'total'}, 2, 'the hung heads are in the structure');
is($j->{'hangs'}{'pill_taken'}, 2, 'and both of its pills were taken');
ok(scalar(grep { $_->{'rank'} == 1 && $_->{'shown'} == 2 && $_->{'taken'} == 1 } @{ $j->{'hangs'}{'positions'} || [] }),
	'the shown-and-pressed positions are in the structure');
ok(scalar(grep { $_->{'app'} eq 'water' && $_->{'shown'} == 1 && $_->{'taken'} == 0 } @{ $j->{'hangs'}{'positions'}[0]{'apps'} || [] }),
	'the app behind the missed showings is in the structure');
ok(scalar(grep { $_->{'app'} eq 'dinner' && $_->{'shown'} == 1 && $_->{'taken'} == 0 } @{ $j->{'hangs'}{'positions'}[1]{'apps'} || [] }),
	'at each position');
ok(ref $j->{'hangs'}{'history'} eq 'ARRAY' && @{ $j->{'hangs'}{'history'} }, 'the head history is in the structure');
is_deeply($j->{'hangs'}{'history'}[0]{'apps'}, ['wake_up', 'coffee'], 'with the head order');
my @by_lead = @{ $j->{'opens'}{'by_lead'} || [] };
ok((grep { $_->{'key'} eq '0' && $_->{'n'} == 1 } @by_lead), 'the by-lead cut is in the structure');
ok($j->{'replay'} && $j->{'replay'}{'samples'} > 0, 'and the replay summary is too');
is(db_hash(), $before, 'the --json run writes nothing either');

done_testing();
