# tests-for: scripts/jawnql_query.pl desktop/jawnos_desktop/jawnql_client.py desktop/jawnos_desktop/core.py desktop/jawnos_desktop/qt_shell.py desktop/jawnos_desktop/widget.py scripts/alibaba_credits.py scripts/gallery/run.sh scripts/gallery/seed/demo_seed.py scripts/gallery/seed/demo_extra_seed.py scripts/gallery/seed/gallery_seed.py scripts/gallery/seed/phone_seed.py scripts/tools/db-state.sh scripts/tools/heat-watch.sh scripts/tools/sync-watch.sh
# covers:    the read-only jawnql query CLI and Python client (jawnql first via
#            JAWNQL_QUERY_CMD over the one-JSON-line row-export wire, SQLite
#            read-only fallback), write refusal, and the call-site wiring in
#            the shell tools, desktop readers, cookie reader and seed scripts.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Temp ();
use File::Slurp qw(read_file write_file);
use JSON::PP qw(decode_json);

my $root = "$FindBin::Bin/..";
my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $db = "$tmp/people.db";

require DBI;
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	$dbh->do('create table people (id integer, name text)');
	$dbh->do("insert into people values (1, 'Ada'), (2, NULL)");
	$dbh->disconnect;
}

sub run3 {
	my (@cmd) = @_;
	require IPC::Open3;
	require Symbol;
	require IO::Select;
	my $err = Symbol::gensym();
	my ($in, $out);
	my $pid = IPC::Open3::open3($in, $out, $err, @cmd);
	close $in;
	my $sel = IO::Select->new($out, $err);
	my ($stdout, $stderr) = ('', '');
	while (my @ready = $sel->can_read) {
		for my $fh (@ready) {
			my $buf;
			my $n = sysread($fh, $buf, 65536);
			if (!$n) { $sel->remove($fh); next }
			if ($fh == $out) { $stdout .= $buf } else { $stderr .= $buf }
		}
	}
	waitpid($pid, 0);
	my $rc = $? >> 8;
	close $out;
	close $err;
	return ($stdout, $stderr, $rc);
}

# A fake jawnql query command speaking the one-JSON-line row-export wire.
my $fake = "$tmp/fake-jawnql.pl";
write_file($fake, <<'PL');
#!/usr/bin/perl
use strict;
use warnings;
use JSON::PP;
local $/;
my $raw = <STDIN> // '';
my $doc = eval { JSON::PP->new->decode($raw) } || {};
my $mode = $ENV{'FAKE_MODE'} // 'rows';
if ($mode eq 'pending') {
	print '{"pending":1,"code":"ROW_EXPORT_PENDING","blocker":"engine query path pending"}', "\n";
	exit 0;
}
if ($mode eq 'error') {
	print '{"error":"boom"}', "\n";
	exit 0;
}
print JSON::PP->new->canonical->encode({
	columns => ['id', 'name'],
	rows => [ [ ['integer', 7], ['text', 'from-jawnql'] ] ],
	echo => ($doc->{'sql'} // ''),
}), "\n";
PL

my $wrapper = "$root/scripts/jawnql_query.pl";
ok(-f $wrapper, 'scripts/jawnql_query.pl exists');

# ---- Perl wrapper: SQLite read-only fallback --------------------------------
{
	my ($out, $err, $rc) = run3($^X, $wrapper, '--db', $db, 'select id, name from people order by id');
	is($rc, 0, 'wrapper query exits 0');
	is($out, "1|Ada\n2|\n", 'pipe-separated rows, NULL as empty');
	($out, $err, $rc) = run3($^X, $wrapper, '--db', $db, '--header', '--separator', ',',
		'select id, name from people order by id');
	is($out, "id,name\n1,Ada\n2,\n", '--header and --separator format like sqlite3');
	($out, $err, $rc) = run3($^X, $wrapper, '--db', $db, '--json', 'select count(*) as n from people');
	is($rc, 0, '--json exits 0');
	my $doc = eval { decode_json($out) } || {};
	is($doc->{'backend'}, 'sqlite', 'auto with no JAWNQL_QUERY_CMD uses the SQLite fallback');
	is_deeply($doc->{'columns'}, ['n'], 'json carries columns');
	is_deeply($doc->{'rows'}, [[2]], 'json carries rows');

	# Read-only guard: writes, writing pragmas and multi-statements are refused
	# and the data stays intact.
	for my $bad ('delete from people', 'pragma journal_mode=wal', 'select 1; delete from people') {
		my ($o, $e, $c) = run3($^X, $wrapper, '--db', $db, $bad);
		isnt($c, 0, "wrapper refuses: $bad");
		like($e, qr/refused/, "refusal names the reason: $bad");
	}
	my ($n) = run3($^X, $wrapper, '--db', $db, 'select count(*) from people');
	is($n, "2\n", 'refused statements changed nothing');

	# A semicolon inside a string literal is not a statement separator.
	my ($out_s, $err_s, $rc_s) = run3($^X, $wrapper, '--db', $db, "select 'a;b'");
	is($rc_s, 0, 'string literal with a semicolon is allowed');
	is($out_s, "a;b\n", 'and returns the literal');

	# SQL from stdin.
	require IPC::Open3;
	require Symbol;
	my $errh = Symbol::gensym();
	my ($in, $outf);
	my $pid = IPC::Open3::open3($in, $outf, $errh, $^X, $wrapper, '--db', $db);
	print {$in} "select id from people order by id\n";
	close $in;
	local $/;
	my $from_stdin = <$outf> // '';
	waitpid($pid, 0);
	is($from_stdin, "1\n2\n", 'SQL may arrive on stdin');
}

# ---- Perl wrapper: jawnql-first via JAWNQL_QUERY_CMD -------------------------
{
	local $ENV{'JAWNQL_QUERY_CMD'} = "$^X $fake";
	my ($out, $err, $rc) = run3($^X, $wrapper, '--db', $db, 'select id, name from people');
	is($rc, 0, 'wrapper jawnql leg exits 0');
	is($out, "7|from-jawnql\n", 'jawnql command rows win over SQLite');
	($out, $err, $rc) = run3($^X, $wrapper, '--db', $db, '--json', 'select id, name from people');
	my $doc = eval { decode_json($out) } || {};
	is($doc->{'backend'}, 'jawnql', 'json reports the jawnql backend');

	# pending / error answers fall back to SQLite in auto mode.
	for my $mode ('pending', 'error') {
		local $ENV{'FAKE_MODE'} = $mode;
		my ($o, $e, $c) = run3($^X, $wrapper, '--db', $db, '--json', 'select count(*) as n from people');
		my $d = eval { decode_json($o) } || {};
		is($c, 0, "wrapper falls back on $mode");
		is($d->{'backend'}, 'sqlite', "fallback used SQLite on $mode");
		is_deeply($d->{'rows'}, [[2]], "fallback rows match on $mode");
		my ($o2, $e2, $c2) = run3($^X, $wrapper, '--db', $db, '--backend', 'jawnql', 'select count(*) from people');
		isnt($c2, 0, "--backend jawnql refuses a $mode answer");
	}
}

# ---- Python client -----------------------------------------------------------
my $python = `command -v python3 2>/dev/null`;
chomp $python;
SKIP: {
	skip 'python3 not installed', 14 unless length $python && -x $python;
	my $py = "$tmp/pyclient_test.py";
	write_file($py, <<'PY');
import json
import sys
sys.path.insert(0, sys.argv[1])
import jawnql_client
db = sys.argv[2]
mode = sys.argv[3]
con = jawnql_client.readonly_connect(db)
cur = con.execute("select id, name from people order by id")
rows = cur.fetchall()
out = {"rows": rows, "backend": con.last_backend}
try:
    con.execute("delete from people")
    out["refused"] = False
except jawnql_client.ReadError:
    out["refused"] = True
try:
    con.execute("pragma journal_mode=wal")
    out["pragma_refused"] = False
except jawnql_client.ReadError:
    out["pragma_refused"] = True
con.close()
if mode == "strict":
    strict = jawnql_client.readonly_connect(db, backend="jawnql")
    try:
        strict.execute("select count(*) from people")
        out["strict_failed"] = False
    except jawnql_client.ReadError:
        out["strict_failed"] = True
    strict.close()
print(json.dumps(out))
PY
	my $pkg = "$root/desktop/jawnos_desktop";
	my ($out, $err, $rc) = run3($python, $py, $pkg, $db, 'plain');
	my $res = eval { decode_json($out) } || {};
	is($rc, 0, 'python client runs');
	is_deeply($res->{'rows'}, [[1, 'Ada'], [2, undef]], 'python client reads rows via SQLite fallback');
	is($res->{'backend'}, 'sqlite', 'python fallback backend named');
	ok($res->{'refused'}, 'python client refuses a write');
	ok($res->{'pragma_refused'}, 'python client refuses a writing pragma');

	local $ENV{'JAWNQL_QUERY_CMD'} = "$^X $fake";
	($out, $err, $rc) = run3($python, $py, $pkg, $db, 'strict');
	$res = eval { decode_json($out) } || {};
	is($rc, 0, 'python client jawnql leg runs');
	is_deeply($res->{'rows'}, [[7, 'from-jawnql']], 'python client prefers the jawnql query command');
	is($res->{'backend'}, 'jawnql', 'python jawnql backend named');

	local $ENV{'FAKE_MODE'} = 'pending';
	($out, $err, $rc) = run3($python, $py, $pkg, $db, 'plain');
	$res = eval { decode_json($out) } || {};
	is($res->{'backend'}, 'sqlite', 'python client falls back on a pending answer');
	is_deeply($res->{'rows'}, [[1, 'Ada'], [2, undef]], 'python fallback rows on pending');
	($out, $err, $rc) = run3($python, $py, $pkg, $db, 'strict');
	$res = eval { decode_json($out) } || {};
	ok($res->{'strict_failed'}, 'python backend=jawnql refuses a pending answer');

	# CLI form prints pipe-separated rows and JSON with the backend.
	delete local $ENV{'FAKE_MODE'};
	local $ENV{'JAWNQL_QUERY_CMD'} = '';
	my $cli = "$root/desktop/jawnos_desktop/jawnql_client.py";
	($out, $err, $rc) = run3($python, $cli, '--db', $db, 'select id, name from people order by id');
	is($out, "1|Ada\n2|\n", 'python CLI prints sqlite3-style rows');
	($out, $err, $rc) = run3($python, $cli, '--db', $db, '--json', 'select count(*) as n from people');
	my $cli_doc = eval { decode_json($out) } || {};
	is($cli_doc->{'backend'}, 'sqlite', 'python CLI --json names the backend');
	is_deeply($cli_doc->{'rows'}, [[2]], 'python CLI --json carries rows');
}

# ---- call-site wiring --------------------------------------------------------
{
	my $core = read_file("$root/desktop/jawnos_desktop/core.py");
	my $qt = read_file("$root/desktop/jawnos_desktop/qt_shell.py");
	my $widget = read_file("$root/desktop/jawnos_desktop/widget.py");
	unlike($core, qr/^\s*import sqlite3\b/m, 'core.py does not import sqlite3');
	unlike($core, qr/sqlite3\.connect/, 'core.py does not open SQLite directly');
	like($core, qr/jawnql_client\.readonly_connect/, 'core.py reads through the jawnql client');
	unlike($qt, qr/^\s*import sqlite3\b/m, 'qt_shell.py does not import sqlite3');
	unlike($qt, qr/sqlite3\.connect/, 'qt_shell.py does not open SQLite directly');
	like($qt, qr/jawnql_client\.readonly_connect/, 'qt_shell.py reads through the jawnql client');
	unlike($widget, qr/^\s*import sqlite3\b/m, 'widget.py carries no sqlite3 import');
	for my $rel (qw(
		scripts/alibaba_credits.py
		scripts/gallery/seed/demo_seed.py
		scripts/gallery/seed/demo_extra_seed.py
		scripts/gallery/seed/gallery_seed.py
		scripts/gallery/seed/phone_seed.py
	)) {
		my $src = read_file("$root/$rel");
		unlike($src, qr/^\s*import sqlite3\b/m, "$rel does not import sqlite3 directly");
		like($src, qr/jawnql_client/, "$rel goes through jawnql_client");
	}
	my $alibaba = read_file("$root/scripts/alibaba_credits.py");
	like($alibaba, qr/jawnql_client\.readonly_connect/, 'alibaba_credits.py reads cookies read-only through the client');

	for my $rel (qw(
		scripts/tools/db-state.sh
		scripts/tools/heat-watch.sh
		scripts/tools/sync-watch.sh
		scripts/gallery/run.sh
	)) {
		my $src = read_file("$root/$rel");
		ok(index($src, 'sqlite3') < 0, "$rel no longer mentions the sqlite3 binary");
		like($src, qr/jawnql_query\.pl/, "$rel calls scripts/jawnql_query.pl");
	}

	# The six lib sites no longer shell out to the sqlite3 binary. Doctor keeps
	# doctor_sqlite_tool on purpose for the cross-version integrity comparison.
	my $name = read_file("$root/lib/JawnOS/Domain/Name.pm");
	ok(index($name, "sqlite3 '") < 0, 'Name.pm .tables no longer uses the sqlite3 CLI');
	my $part17 = read_file("$root/lib/JawnOS/Manager/Part17.pm");
	unlike($part17, qr/`sqlite3\b/, 'Part17.pm .tables no longer uses the sqlite3 CLI');
	my $records = read_file("$root/lib/JawnOS/Domain/Records.pm");
	ok(index($records, ".backup '") < 0, 'Records.pm backup no longer shells out');
	like($records, qr/sqlite_backup_to_file/, 'Records.pm calls sqlite_backup_to_file');
	my $backup = read_file("$root/lib/JawnOS/Domain/Backup.pm");
	ok(index($backup, "sqlite3 '") < 0, 'Backup.pm no longer invokes the sqlite3 CLI');
	like($backup, qr/sqlite_allow_multiple_statements/, 'Backup.pm replays schema via DBI');
	like($backup, qr/sqlite_backup_to_file/, 'Backup.pm copies via the SQLite backup API');
	my $doctor = read_file("$root/lib/JawnOS/Domain/Doctor.pm");
	ok(index($doctor, ".backup '") < 0, 'Doctor.pm no longer shells out for its snapshot/replace');
	like($doctor, qr/sqlite_backup_to_file/, 'Doctor.pm uses the SQLite backup API');
	like($doctor, qr/sub doctor_sqlite_tool/, 'Doctor.pm keeps the intentional sqlite3 comparison tool');
	my $configure5 = read_file("$root/lib/JawnOS/Controller/manager_configure5.pm");
	ok(index($configure5, ".backup '") < 0, 'manager_configure5.pm no longer shells out for its backup');
	like($configure5, qr/selectrow_array/, 'manager_configure5.pm checks integrity through DBI');
}

done_testing();
