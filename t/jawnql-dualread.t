# tests-for: scripts/jawnql_dualread.pl scripts/jawnql_dualread_adapter.pl t/fixtures/jawnql-dualread-queries.sql lib/JawnOS/DB.pm
use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use IPC::Open2 qw(open2);
use JSON::PP ();
use DBI;
use FindBin;

my $script = "$FindBin::Bin/../scripts/jawnql_dualread.pl";
ok(-f $script, 'jawnql_dualread.pl exists');

my $c = system($^X, '-c', $script);
is($c >> 8, 0, 'perl -c jawnql_dualread.pl');

my $adapter = "$FindBin::Bin/../scripts/jawnql_dualread_adapter.pl";
ok(-f $adapter, 'jawnql_dualread_adapter.pl exists');
my $ac = system($^X, '-c', $adapter);
is($ac >> 8, 0, 'perl -c jawnql_dualread_adapter.pl');

my $fixture = "$FindBin::Bin/fixtures/jawnql-dualread-queries.sql";
ok(-f $fixture, 'house read workload fixture exists');
{
	open my $ffh, '<:encoding(UTF-8)', $fixture or die "fixture: $!";
	local $/;
	my $text = <$ffh>;
	close $ffh;
	like($text // '', qr/SELECT count\(\*\) FROM appointments/, 'fixture carries house read queries');
	unlike($text // '', qr/\?/, 'fixture queries carry no bind placeholders');
}

my $dir  = tempdir(CLEANUP => 1, TMPDIR => 1);
my $db   = "$dir/probe.db";
my $qf   = "$dir/q.sql";
my $stub = "$dir/stub.pl";

my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '',
	{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
$dbh->do("CREATE TABLE dualread_probe (id INTEGER PRIMARY KEY, name TEXT, note TEXT)");
$dbh->do("INSERT INTO dualread_probe (id,name,note) VALUES (1,'alpha','x'),(2,'beta',NULL)");
$dbh->disconnect;

open my $qfh, '>:encoding(UTF-8)', $qf or die "queries: $!";
print {$qfh} "SELECT id, name, note FROM dualread_probe ORDER BY id;\n";
close $qfh;

# Minimal jawnql engine adapter: reads one {sql} JSON line, emits a canned
# {columns,rows} or {error} response. Mode via DUALREAD_STUB_MODE (inherited).
my $stub_code = <<'STUB';
use strict;
use warnings;
use JSON::PP;
my $line = <STDIN>;
exit 0 unless defined $line;
my $mode = $ENV{DUALREAD_STUB_MODE} // 'match';
my $match = { columns => ['id','name','note'], rows => [
	[['integer',1],['text','alpha'],['text','x']],
	[['integer',2],['text','beta'],['null',undef]],
]};
my $mismatch = { columns => ['id','name','note'], rows => [
	[['integer',999],['text','WRONG'],['text','x']],
	[['integer',2],['text','beta'],['null',undef]],
]};
my $resp;
if ($mode eq 'error') { $resp = { error => 'stub adapter error' }; }
elsif ($mode eq 'mismatch') { $resp = $mismatch; }
else { $resp = $match; }
binmode STDOUT, ':encoding(UTF-8)';
print JSON::PP->new->encode($resp), "\n";
STUB
open my $sfh, '>:encoding(UTF-8)', $stub or die "stub: $!";
print {$sfh} $stub_code;
close $sfh;

# Stub jawnql engine CLI for the live adapter path (job 00000890): answers
# --version and bench --help, and a single-query bench run with a synthetic
# jawnql-bench/1 document. JAWNQL_STUB_BENCH_MODE=ok|pending|error and
# JAWNQL_STUB_NO_BENCH=1 select the shape.
my $jq_stub = "$dir/jawnql_stub.pl";
my $jq_stub_code = "#!$^X\n" . <<'JQSTUB';
use strict;
use warnings;
use JSON::PP;
my @a = @ARGV;
if (@a && $a[0] eq '--version') { print "jawnql 0.1.9999\n"; exit 0; }
if ($a[0] && $a[0] eq 'bench' && $a[1] && $a[1] eq '--help') {
	if ($ENV{JAWNQL_STUB_NO_BENCH}) { print STDERR "jawnql: unknown command 'bench'\n"; exit 2; }
	print "jawnql bench --db PATH --queries FILE --profile NAME [--repeat N] [--writes N] [--rows] [--json]\n";
	exit 0;
}
if ($a[0] && $a[0] eq 'bench') {
	my %f;
	for (my $i = 1; $i < @a; $i++) {
		$f{$a[$i]} = $a[$i + 1] if $a[$i] =~ /^--/ && defined $a[$i + 1] && $a[$i + 1] !~ /^--/;
	}
	my $qf = $f{'--queries'} or do { print STDERR "jawnql: bench needs --queries\n"; exit 2; };
	open my $fh, '<', $qf or do { print STDERR "cannot read $qf\n"; exit 2; };
	local $/;
	my $doc = JSON::PP->new->decode(<$fh>);
	close $fh;
	my $sql = $doc->{profiles}{single}{queries}[0]{sql} // '';
	my $mode = $ENV{JAWNQL_STUB_BENCH_MODE} // 'ok';
	my $entry;
	if ($mode eq 'pending') {
		$entry = { kind => 'query', status => 'pending', pending_code => 'UNSUPPORTED',
			pending_reason => "stub engine does not lower this shape: $sql" };
	} elsif ($mode eq 'error') {
		$entry = { kind => 'query', status => 'error', error_code => 'EXEC_FUNCTION', error => 'stub engine error' };
	} else {
		require DBI;
		require Digest::SHA;
		if ($mode eq 'digest_bad') {
			$entry = { kind => 'query', status => 'ok', rows => 2, result_sha256 => 'b' x 64 };
		} else {
			my $dbf = $f{'--db'};
			my ($n, $sha) = (2, 'a' x 64);
			my $exported;
			if (defined $dbf && -f $dbf) {
				my $d = DBI->connect("dbi:SQLite:dbname=$dbf", '', '', { RaiseError => 0, PrintError => 0 });
				my $rows = $d ? ($d->selectall_arrayref($sql) || []) : [];
				$d->disconnect if $d;
				my $text = JSON::PP->new->canonical->allow_nonref->ascii->encode($rows);
				$n = scalar @$rows;
				$sha = Digest::SHA::sha256_hex($text);
				$exported = $rows if $mode eq 'rows_ok';
			}
			$entry = { kind => 'query', status => 'ok', rows => $n, result_sha256 => $sha };
			$entry->{result_rows} = $exported if $exported;
		}
	}
	my $out = { schema => 'jawnql-bench/1', engine => 'jawnql', engine_version => '0.1.9999',
		engine_path => 'stub jawnql-sql-parser -> jawnql-planner -> jawnql-exec',
		queries => { q1 => $entry } };
	print JSON::PP->new->canonical->encode($out), "\n";
	exit 0;
}
print STDERR "jawnql stub: unsupported args\n";
exit 2;
JQSTUB
open my $jqfh, '>:encoding(UTF-8)', $jq_stub or die "jq stub: $!";
print {$jqfh} $jq_stub_code;
close $jqfh;
chmod 0755, $jq_stub or die "chmod $jq_stub: $!";

my $json = JSON::PP->new;

sub run_harness {
	my (%a) = @_;
	$ENV{DUALREAD_STUB_MODE} = $a{mode} // 'match';
	my @args = ($^X, $script,
		'--sqlite-db', $db, '--queries', $qf,
		'--report', $a{report}, '--json');
	if ($a{jawnql}) {
		push @args, '--engine', 'jawnql', '--jawnql-cmd', "$^X $stub";
	}
	push @args, '--require-jawnql' if $a{require};
	my $rc = system(@args);
	return $rc >> 8;
}

sub read_report {
	my ($f) = @_;
	return undef unless -f $f;
	local $/;
	open my $h, '<:encoding(UTF-8)', $f or return undef;
	my $t = <$h>;
	close $h;
	return eval { $json->decode($t) };
}

# 1. jawnql leg pending/skipped with no adapter: baseline green, exit 0.
my $r1 = "$dir/r1.json";
my $e1 = run_harness(report => $r1);
is($e1, 0, 'pending jawnql leg exits 0');
my $j1 = read_report($r1);
ok($j1, 'report 1 written');
is($j1->{jawnql_leg}, 'skipped', 'leg skipped');
is($j1->{summary}{sqlite_ok}, 1, 'one sqlite query ok');
is($j1->{summary}{jawnql_skipped}, 1, 'one pending query');
is($j1->{results}[0]{status}, 'jawnql_pending', 'result pending');
ok($j1->{results}[0]{sqlite_sha}, 'sqlite sha recorded');

# 2. adapter returns identical rows: match, exit 0.
my $r2 = "$dir/r2.json";
my $e2 = run_harness(report => $r2, jawnql => 1, mode => 'match');
is($e2, 0, 'match exits 0');
my $j2 = read_report($r2);
is($j2->{jawnql_leg}, 'ran', 'leg ran');
is($j2->{summary}{matched}, 1, 'one match');
is($j2->{summary}{mismatched}, 0, 'no mismatch');
is($j2->{summary}{jawnql_errors}, 0, 'no adapter errors');
is($j2->{results}[0]{status}, 'match', 'status match');

# 3. adapter returns different values: mismatch, exit 1, first_diff + shas.
my $r3 = "$dir/r3.json";
my $e3 = run_harness(report => $r3, jawnql => 1, mode => 'mismatch');
isnt($e3, 0, 'mismatch exits nonzero');
my $j3 = read_report($r3);
is($j3->{summary}{mismatched}, 1, 'one mismatch counted');
is($j3->{results}[0]{status}, 'mismatch', 'status mismatch');
ok($j3->{results}[0]{first_diff}, 'first_diff reported');
isnt($j3->{results}[0]{sqlite_sha}, $j3->{results}[0]{jawnql_sha}, 'hashes differ');

# 4. adapter error response: jawnql_error, exit 1.
my $r4 = "$dir/r4.json";
my $e4 = run_harness(report => $r4, jawnql => 1, mode => 'error');
isnt($e4, 0, 'adapter error exits nonzero');
my $j4 = read_report($r4);
is($j4->{summary}{jawnql_errors}, 1, 'one jawnql error');
is($j4->{results}[0]{status}, 'jawnql_error', 'status jawnql_error');

# 5. future cutover gate: --require-jawnql with no adapter is a hard failure.
my $r5 = "$dir/r5.json";
my $e5 = run_harness(report => $r5, require => 1);
isnt($e5, 0, 'require-jawnql while pending fails');

sub run_live {
	my (%a) = @_;
	local $ENV{JAWNQL_STUB_BENCH_MODE} = $a{mode} // 'ok';
	local $ENV{JAWNQL_STUB_NO_BENCH} = $a{no_bench} ? 1 : 0;
	my @args = ($^X, $script,
		'--sqlite-db', $db, '--queries', $qf,
		'--live', '--jawnql-bin', $a{bin} // $jq_stub,
		'--report', $a{report}, '--json');
	push @args, '--require-jawnql' if $a{require};
	push @args, '--jawnql-db', $a{db} if defined $a{db};
	my $rc = system(@args);
	return $rc >> 8;
}

# 6. live jawnql leg (job 00000890): the real adapter runs the engine bench
#    query path over the copy; an engine-ok query is reported pending
#    ROW_EXPORT_PENDING (row-returning read dispatch pending), never green.
my $r6 = "$dir/r6.json";
my $e6 = run_live(report => $r6, mode => 'ok');
is($e6, 0, 'live pending row-export leg exits 0');
my $j6 = read_report($r6);
is($j6->{jawnql_leg}, 'ran', 'live leg ran');
is($j6->{summary}{jawnql_pending}, 1, 'one live pending query');
is($j6->{summary}{matched}, 0, 'no false match from a pending engine result');
is($j6->{results}[0]{status}, 'jawnql_pending', 'live status jawnql_pending');
is($j6->{results}[0]{pending_code}, 'ROW_EXPORT_PENDING', 'pending code names the pending row export');
like($j6->{results}[0]{blocker} // '', qr/row-returning read dispatch is pending/, 'blocker names the pending read dispatch');
is($j6->{results}[0]{rows}, 2, 'engine bench row count recorded');
ok($j6->{results}[0]{result_sha256}, 'engine bench digest recorded');
is($j6->{results}[0]{digest_parity}, 'match', 'engine bench digest equals the SQLite bench-style digest');
is($j6->{summary}{digest_matched}, 1, 'digest parity counted separately from the pending typed-row status');
is($j6->{summary}{digest_mismatched}, 0, 'no digest mismatch');
is($j6->{summary}{matched}, 0, 'a digest match is still not a typed-row match');
ok($j6->{results}[0]{sqlite_bench_sha256}, 'SQLite bench-style digest recorded');

# 6b. an engine bench digest that differs from the SQLite digest is drift.
my $r6b = "$dir/r6b.json";
my $e6b = run_live(report => $r6b, mode => 'digest_bad');
isnt($e6b, 0, 'a digest mismatch exits nonzero');
my $j6b = read_report($r6b);
is($j6b->{summary}{digest_mismatched}, 1, 'digest mismatch counted');
is($j6b->{summary}{digest_matched}, 0, 'no digest match recorded');
is($j6b->{results}[0]{digest_parity}, 'mismatch', 'per-query digest parity says mismatch');
is($j6b->{results}[0]{status}, 'jawnql_pending', 'typed-row status stays pending on a digest mismatch');

# 6c. engine --rows: the adapter rebuilds the typed cell wire from the exported
#     rows and dualread reports a real typed row match.
my $r6c = "$dir/r6c.json";
my $e6c = run_live(report => $r6c, mode => 'rows_ok');
is($e6c, 0, 'engine --rows typed match exits 0');
my $j6c = read_report($r6c);
is($j6c->{summary}{matched}, 1, 'typed row match counted');
is($j6c->{summary}{mismatched}, 0, 'no mismatch for exported rows');
is($j6c->{summary}{jawnql_pending}, 0, 'no pending when the engine exports rows');
is($j6c->{results}[0]{status}, 'match', 'status match from exported rows');
is($j6c->{results}[0]{jawnql_sha}, $j6c->{results}[0]{sqlite_sha}, 'typed row hashes equal');
is($j6->{results}[0]{engine_version}, '0.1.9999', 'engine version recorded');
ok(ref $j6->{blockers} eq 'ARRAY' && @{ $j6->{blockers} } == 1, 'blockers array records the pending blocker');
is($j6->{blockers}[0]{code}, 'ROW_EXPORT_PENDING', 'blocker code recorded');

# 7. engine shape pending: the engine's UNSUPPORTED code and reason are recorded.
my $r7 = "$dir/r7.json";
my $e7 = run_live(report => $r7, mode => 'pending');
is($e7, 0, 'engine pending shape exits 0');
my $j7 = read_report($r7);
is($j7->{summary}{jawnql_pending}, 1, 'engine pending counted');
is($j7->{results}[0]{pending_code}, 'UNSUPPORTED', 'engine pending code recorded');
like($j7->{results}[0]{blocker} // '', qr/stub engine does not lower/, 'engine pending reason recorded');

# 8. engine error: a real engine query error is still drift.
my $r8 = "$dir/r8.json";
my $e8 = run_live(report => $r8, mode => 'error');
isnt($e8, 0, 'engine error exits nonzero');
my $j8 = read_report($r8);
is($j8->{summary}{jawnql_errors}, 1, 'engine error counted');
is($j8->{results}[0]{status}, 'jawnql_error', 'status jawnql_error');
like($j8->{results}[0]{jawnql_error} // '', qr/EXEC_FUNCTION/, 'engine error code recorded');

# 9. --require-jawnql turns a pending live leg into a hard failure.
my $r9 = "$dir/r9.json";
my $e9 = run_live(report => $r9, mode => 'ok', require => 1);
isnt($e9, 0, 'require-jawnql fails while the live leg is pending');

# 10. older engine binary without the bench query path: recorded blocker.
my $r10 = "$dir/r10.json";
my $e10 = run_live(report => $r10, mode => 'ok', no_bench => 1);
is($e10, 0, 'engine without a query path is a pending blocker, not drift');
my $j10 = read_report($r10);
is($j10->{results}[0]{pending_code}, 'ENGINE_QUERY_PATH_PENDING', 'missing bench subcommand names ENGINE_QUERY_PATH_PENDING');
like($j10->{results}[0]{blocker} // '', qr/no SQL query path/, 'older-engine blocker names the missing query path');

# 11. no engine binary: recorded blocker.
my $r11 = "$dir/r11.json";
my $e11 = run_live(report => $r11, mode => 'ok', bin => "$dir/no-such-jawnql");
is($e11, 0, 'missing engine binary is a pending blocker, not drift');
my $j11 = read_report($r11);
is($j11->{results}[0]{pending_code}, 'ENGINE_UNAVAILABLE', 'missing binary names ENGINE_UNAVAILABLE');

# 12. adapter protocol directly: one JSON line in, one JSON line out.
{
	local $ENV{JAWNQL_STUB_BENCH_MODE} = 'ok';
	my ($out, $in);
	my $pid = open2($out, $in, $^X, $adapter, '--jawnql-bin', $jq_stub, '--jawnql-db', $db);
	print {$in} JSON::PP->new->encode({ sql => 'SELECT id FROM dualread_probe' }), "\n";
	close $in;
	my $line = <$out>;
	close $out;
	waitpid $pid, 0;
	my $resp = $json->decode($line // '');
	ok($resp->{pending}, 'adapter answers pending for an engine-ok query');
	is($resp->{code}, 'ROW_EXPORT_PENDING', 'adapter pending code');
	is($resp->{engine}{version}, '0.1.9999', 'adapter reports the engine version');
}

# 12b. typed rows for SELECT * and WITH ... SELECT (job 00001333): the adapter
#      expands a * projection to the referenced table's columns (the SQLite
#      copy's PRAGMA table_info, a CTE's own list or a FROM subquery's select
#      list) and reads the outer SELECT after a WITH clause, so the --rows
#      export becomes the typed cell wire.
{
	my $adapter_ask = sub {
		my ($sql, $mode) = @_;
		local $ENV{JAWNQL_STUB_BENCH_MODE} = $mode // 'rows_ok';
		my ($out, $in);
		my $pid = open2($out, $in, $^X, $adapter, '--jawnql-bin', $jq_stub, '--jawnql-db', $db);
		print {$in} JSON::PP->new->encode({ sql => $sql }), "\n";
		close $in;
		my $line = <$out>;
		close $out;
		waitpid $pid, 0;
		return $json->decode($line // '');
	};
	my $star = $adapter_ask->('SELECT * FROM dualread_probe ORDER BY id');
	is_deeply($star->{columns}, ['id', 'name', 'note'], 'SELECT * expands to the table columns');
	is(scalar @{ $star->{rows} // [] }, 2, 'SELECT * returns both typed rows');
	is_deeply($star->{rows}[0], [['integer', 1], ['text', 'alpha'], ['text', 'x']], 'SELECT * typed cells match SQLite');
	is_deeply($star->{rows}[1][2], ['null', undef], 'SELECT * keeps a NULL cell');

	my $qual = $adapter_ask->('SELECT t.* FROM dualread_probe AS t ORDER BY t.id');
	is_deeply($qual->{columns}, ['id', 'name', 'note'], 'alias.* expands to the aliased table columns');
	my $qual2 = $adapter_ask->('SELECT dualread_probe.* FROM dualread_probe ORDER BY id');
	is_deeply($qual2->{columns}, ['id', 'name', 'note'], 'table.* expands to the table columns');

	my $cte = $adapter_ask->('WITH p AS (SELECT id, name FROM dualread_probe) SELECT id, name FROM p ORDER BY id');
	is_deeply($cte->{columns}, ['id', 'name'], 'WITH ... SELECT reads the outer select list');
	is(scalar @{ $cte->{rows} // [] }, 2, 'WITH ... SELECT returns both rows');
	my $cte_star = $adapter_ask->('WITH p AS (SELECT id, name FROM dualread_probe) SELECT * FROM p ORDER BY id');
	is_deeply($cte_star->{columns}, ['id', 'name'], 'SELECT * over a CTE uses the CTE columns');
	my $cte_cols = $adapter_ask->('WITH p(a, b) AS (SELECT id, name FROM dualread_probe) SELECT * FROM p ORDER BY a');
	is_deeply($cte_cols->{columns}, ['a', 'b'], 'a CTE column list names SELECT * columns');
	my $sub = $adapter_ask->('SELECT * FROM (SELECT id, name FROM dualread_probe) ORDER BY id');
	is_deeply($sub->{columns}, ['id', 'name'], 'SELECT * over a FROM subquery uses its select list');

	my $comment = $adapter_ask->("SELECT /* columns */ * FROM dualread_probe -- the whole copy\n ORDER BY id");
	is_deeply($comment->{columns}, ['id', 'name', 'note'], 'a SQL comment does not break the select list');

	my $distinct = $adapter_ask->('SELECT DISTINCT note FROM dualread_probe ORDER BY note');
	is_deeply($distinct->{columns}, ['note'], 'DISTINCT keeps the projected column name');

	# 12c. standalone VALUES (job 00001417): SQLite names the output columns
	#      column1..N, counting the terms in the first row.
	my $values = $adapter_ask->("VALUES (1, 'a'), (2, 'b')");
	ok(!$values->{pending}, 'a standalone VALUES is not ROW_EXPORT_PENDING');
	is_deeply($values->{columns}, [ 'column1', 'column2' ],
		'a standalone VALUES exports column1..N like SQLite');
	is_deeply($values->{rows},
		[ [ ['integer', 1], ['text', 'a'] ], [ ['integer', 2], ['text', 'b'] ] ],
		'a standalone VALUES returns both typed rows');
	my $wide = $adapter_ask->('VALUES (1, 2, 3)');
	is_deeply($wide->{columns}, [ 'column1', 'column2', 'column3' ],
		'a three-term VALUES row exports three column names');
	my $quoted = $adapter_ask->("VALUES ('a, b', 2)");
	is_deeply($quoted->{columns}, [ 'column1', 'column2' ],
		'a comma inside a VALUES string literal does not add a column');

	my $unknown = $adapter_ask->('SELECT * FROM no_such_table');
	ok($unknown->{pending}, 'an unresolvable * stays a pending blocker');
}

# 13. tested rollback drill (job 00000957): on a COPY, the marker written
#     through the default engine reads back with the jawnql opt-in requested
#     but the daemon unreachable (SQLite fallback) and with the opt-in off;
#     the source database is never written.
{
	my $drill_report = "$dir/drill.json";
	my $drc = system($^X, $script, '--sqlite-db', $db, '--rollback-drill',
		'--json', '--report', $drill_report);
	is($drc >> 8, 0, 'rollback drill exits 0');
	my $jd = read_report($drill_report);
	ok($jd, 'rollback drill report written');
	is($jd->{drill}, 'rollback', 'drill kind recorded');
	ok($jd->{data_intact}, 'drill data intact across opt-in on/off');
	is_deeply([ map { $_->{step} } @{ $jd->{steps} } ],
		['baseline_sqlite', 'optin_jawnql_daemon_unreachable_fallback', 'optin_off_sqlite_serves'],
		'drill steps recorded in order');
	is_deeply([ map { $_->{engine} } @{ $jd->{steps} } ], ['sqlite', 'sqlite', 'sqlite'],
		'every drill step served from SQLite');
	ok((grep { $_->{ok} } @{ $jd->{steps} }) == 3, 'every drill step ok');
	my $src = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 0, PrintError => 0 });
	my $n = eval { $src->selectrow_array('SELECT count(*) FROM dualread_drill') };
	ok(!defined $n || $n == 0, 'source database untouched by the drill');
	$src->disconnect;
	open my $dfh, '<', $script or die $!;
	local $/;
	my $drill_src = <$dfh>;
	unlike($drill_src, qr/Mojo::SQLite->new/, 'rollback drill does not construct a Mojo::SQLite handle itself');
	like($drill_src, qr/house_connection\(\s*dbfile => \$copy, engine => 'jawnql'/, 'rollback drill asks house_connection with dbfile alone');
}

# 13b. slice 10 default flip (job 00001105): with no explicit engine,
#      house_connection prefers jawnql when a run_ir backend connects and
#      falls back to SQLite when the configured jawnql socket is unreachable;
#      the explicit database_engine=sqlite opt-out wins over a configured backend.
{
	my $flip = "$dir/flip.pl";
	open my $flh, '>', $flip or die $!;
	print {$flh} <<'FLIP';
use strict;
use warnings;
use JawnOS::DB;
{
	package FlipBackend;
	sub new { bless {}, shift }
	sub run_ir { return { rows => [] } }
}
my $f = shift;
print 'default_backend=', JawnOS::DB->house_connection(dbfile => $f, backend => FlipBackend->new)->engine, "\n";
print 'default_unreachable=', JawnOS::DB->house_connection(dbfile => $f, jawnql_socket => '/nonexistent/jawnqld.sock')->engine, "\n";
print 'optout=', JawnOS::DB->house_connection(dbfile => $f, engine => 'sqlite', backend => FlipBackend->new)->engine, "\n";
FLIP
	close $flh;
	my $out = `$^X -I$FindBin::Bin/../lib $flip $db`;
	like($out, qr/^default_backend=jawnql$/m, 'default prefers jawnql when a run_ir backend connects');
	like($out, qr/^default_unreachable=sqlite$/m, 'default falls back to SQLite when the jawnql socket is unreachable');
	like($out, qr/^optout=sqlite$/m, 'database_engine=sqlite opt-out wins over a configured jawnql backend');
}

done_testing();
