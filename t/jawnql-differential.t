# tests-for: scripts/jawnql_differential.pl t/fixtures/jawnql-dialect.sql t/fixtures/jawnql-differential.json
# covers:    the SQLite differential oracle: the real schema loads and its
#            probes match the golden baseline, every dialect fixture case
#            yields its recorded result, corpus features are covered by fixture
#            tags, --check detects fixture/golden drift, --coverage catches an
#            uncovered corpus feature, and the jawnql adapter comparison
#            accepts a matching engine and refuses a mismatching one.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
my $script = "$root/scripts/jawnql_differential.pl";

sub slurp {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $data = <$fh>;
	close $fh;
	return defined $data ? $data : '';
}

sub write_text {
	my ($path, $text) = @_;
	open(my $fh, '>:raw', $path) or die "write $path: $!";
	print {$fh} $text;
	close $fh;
}

my $seq = 0;
sub run_differential {
	my (@args) = @_;
	$seq++;
	my $out = "$root/.jawnql-diff-out.$$.$seq";
	my $err = "$root/.jawnql-diff-err.$$.$seq";
	my $cmd = join(' ', map { my $a = $_; $a =~ s/'/'\\''/g; "'$a'" } ($^X, $script, @args));
	my $rc = system("$cmd > '$out' 2> '$err'") >> 8;
	my $stdout = slurp($out);
	my $stderr = slurp($err);
	unlink $out, $err;
	return ($rc, $stdout, $stderr);
}

# --- the committed baseline -------------------------------------------------
my ($rc, $out, $err) = run_differential('--check');
is($rc, 0, '--check passes against the committed golden') or diag("$out$err");
like($out, qr/ok - SQLite baseline matches t\/fixtures\/jawnql-differential\.json/, 'and reports the match');

($rc, $out, $err) = run_differential('--coverage');
is($rc, 0, '--coverage passes') or diag("$out$err");
like($out, qr/coverage ok/, 'reporting coverage ok');

($rc, $out, $err) = run_differential('--json');
is($rc, 0, '--json succeeds');
my $g = eval { JSON::PP->new->utf8->decode($out) };
is(ref $g, 'HASH', 'the computed golden is a JSON object') or diag("$@");

is($g->{'schema_statements_ok'}, 198, 'the real schema loads all 198 statements');
is(scalar(keys %{ $g->{'schema_probes'} }), 12, 'all 12 schema probes ran');
is(scalar(keys %{ $g->{'dialect'}{'cases'} }), 46, 'all 46 dialect cases ran');
is(scalar(keys %{ $g->{'dialect'}{'errors'} }), 2, 'both error-parity cases failed as expected');
like($g->{'sqlite_version'}, qr/^\d+\.\d+/, 'the SQLite version is recorded');

# schema probes cover the real schema shape
{
	my $objs = $g->{'schema_probes'}{'schema_objects'}{'rows'};
	my %counts = map { $_->[0][1] => $_->[1][1] } @$objs;
	ok(($counts{'table'} // 0) >= 90, 'the schema has the house tables (' . ($counts{'table'} // 0) . ')');
	ok(($counts{'index'} // 0) >= 180, 'and its indexes (' . ($counts{'index'} // 0) . ')');
	is($counts{'trigger'}, 6, 'and six triggers');
	is($counts{'view'}, 3, 'and three views');

	my $cols = $g->{'schema_probes'}{'schema_appointments_columns'};
	ok($cols->{'row_count'} >= 50, 'appointments has its columns (' . $cols->{'row_count'} . ')');
	my $idx = $g->{'schema_probes'}{'schema_appointments_indexes'};
	ok($idx->{'row_count'} >= 5, 'appointments has its indexes (' . $idx->{'row_count'} . ')');
	my $plan = $g->{'schema_probes'}{'schema_appointments_plan'};
	like($plan->{'rows'}[0][3][1], qr/appointments/, 'the expression-index probe returns a plan');

	my $partial = $g->{'schema_probes'}{'schema_partial_indexes'};
	ok($partial->{'row_count'} >= 1, 'partial indexes are found');
	my $expr = $g->{'schema_probes'}{'schema_expression_indexes'};
	ok($expr->{'row_count'} >= 5, 'expression indexes are found');
	my $fts = $g->{'schema_probes'}{'schema_fts_tables'};
	is($fts->{'row_count'}, 3, 'three FTS tables are found');
}

# dialect results: types are typeof-exact and values canonical
{
	my $cases = $g->{'dialect'}{'cases'};

	my $math = $cases->{'math_string'};
	my %mv;
	for my $i (0 .. $#{ $math->{'columns'} }) {
		$mv{ $math->{'columns'}[$i] } = $math->{'rows'}[0][$i];
	}
	is_deeply($mv{'pr'}, ['text', '0007'], 'printf returns text with its leading zeros kept');
	is_deeply($mv{'ro'}, ['real', '3.1400000000000001'], 'round returns a real');
	is_deeply($mv{'le'}, ['integer', '5'], 'length returns an integer');

	my $types = $cases->{'types_affinity'};
	is($types->{'rows'}[0][0][0], 'integer', 'id is integer');
	is($types->{'rows'}[0][4][1], '16', 'the committed transaction kept the update');
	is($types->{'rows'}[0][5][1], 'integer', 'typeof(score) is integer');

	my $jo = $cases->{'json_operator_query'};
	is_deeply($jo->{'rows'}[0][1], ['text', 'v'], 'the ->> operator extracts the value');
	like($jo->{'rows'}[0][2][1], qr/\{"b":\[1,2,3\]\}/, 'the -> operator returns JSON text');

	my $je = $cases->{'json_each_query'};
	is($je->{'row_count'}, 4, 'json_each streams the four array elements');
	is_deeply($je->{'rows'}[0][2], ['integer', '1'], 'json_each value type is integer');

	my $vl = $cases->{'values_list'};
	is($vl->{'row_count'}, 2, 'standalone VALUES returns two rows');

	my $ur = $cases->{'upsert_returning'};
	is_deeply($ur->{'rows'}[0][1], ['text', 'one-updated'], 'upsert returning gives the updated row');

	is_deeply($cases->{'cte_recursive_query'}{'rows'}[0][0], ['integer', '10'], 'recursive CTE sums to 10');
	is_deeply($cases->{'fts_match_query'}{'rows'}[0][0], ['text', 'the quick brown fox'], 'FTS MATCH finds the row');
	is_deeply($cases->{'json_extract_query'}{'rows'}[0][1], ['integer', '1'], 'json_extract path read');
	is_deeply($cases->{'attach_query'}{'rows'}[0][0], ['integer', '7'], 'ATTACH works');
	is($cases->{'alter_drop_column_query'}{'row_count'}, 2, 'ALTER TABLE DROP COLUMN leaves two columns');
	is_deeply($cases->{'integrity_check_ok'}{'rows'}[0][0], ['text', 'ok'], 'PRAGMA integrity_check answers ok');

	my $errs = $g->{'dialect'}{'errors'};
	like($errs->{'not_null_violation'}{'message'}, qr/NOT NULL constraint failed/, 'NOT NULL error parity');
	like($errs->{'unique_violation'}{'message'}, qr/UNIQUE constraint failed/, 'UNIQUE error parity');
}

# coverage maps corpus features to fixture statements
{
	my $cov = $g->{'coverage'};
	ok($cov->{'json1'}, 'json1 is covered');
	ok($cov->{'fts_match'}, 'fts_match is covered');
	ok($cov->{'cte'}, 'cte is covered');
	ok($cov->{'upsert'}, 'upsert is covered');
	ok($cov->{'json_operator'}, 'json_operator is covered');
	ok($cov->{'delete_limit'}, 'delete_limit is covered');
	ok($cov->{'alter_drop_column'}, 'alter_drop_column is covered');
	ok($cov->{'pragma'}, 'pragma is covered');
	ok(!exists $cov->{'not_a_real_feature'}, 'never invents features');
}

# --- --check detects drift ---------------------------------------------------
my $tmp = tempdir(CLEANUP => 1);

# --- --report summary on the SQLite baseline --------------------------------
{
	my $rep = "$tmp/sqlite-report.json";
	my ($rrc, $rout, $rerr) = run_differential('--report', $rep);
	is($rrc, 0, '--report runs the SQLite baseline') or diag("$rout$rerr");
	my $r = eval { JSON::PP->new->utf8->decode(slurp($rep)) };
	is(ref $r, 'HASH', '--report writes a JSON report') or diag("$@");
	is($r->{'schema'}, 'jawnql-differential-report/1', 'report schema');
	is($r->{'engine'}, 'sqlite', 'report engine is sqlite');
	is($r->{'status'}, 'pass', 'the SQLite baseline matches the golden');
	is($r->{'total'}, 48, '48 dialect checks');
	is($r->{'passed'}, 48, 'all passed');
	is($r->{'failed'}, 0, 'none failed');
	is($r->{'schema_matches'}, JSON::PP::true, 'schema matches the golden');
	is($r->{'schema_probes_passed'}, 12, 'twelve schema probes passed');
	is(scalar(keys %{ $r->{'cases'} || {} }), 48, 'every case has a verdict');

	my ($src, $sout, $serr) = run_differential('--report');
	is($src, 0, '--report without a path prints the report');
	my $sr = eval { JSON::PP->new->utf8->decode($sout) };
	is(ref $sr eq 'HASH' ? $sr->{'status'} : undef, 'pass', 'stdout report is the JSON summary');
}

{
	my $d2 = "$tmp/modified-dialect.sql";
	write_text($d2, slurp("$root/t/fixtures/jawnql-dialect.sql") . "\n-- \@case extra_case\nSELECT 1 AS extra;\n");
	my ($drc, $dout, $derr) = run_differential('--dialect', $d2, '--check');
	is($drc, 1, '--check fails when the dialect fixture changed');
	like($derr, qr/dialect fixture changed/, 'and names the changed fixture');
}

{
	my $c = JSON::PP->new->utf8->decode(slurp("$root/t/fixtures/jawnql-sql-corpus.json"));
	push @{ $c->{'features'} }, 'fake_feature';
	my $c2 = "$tmp/modified-corpus.json";
	write_text($c2, JSON::PP->new->utf8->canonical->encode($c));

	my ($crc, $cout, $cerr) = run_differential('--corpus', $c2, '--coverage');
	is($crc, 1, '--coverage fails on an uncovered corpus feature');
	like($cerr, qr/fake_feature/, 'and names the uncovered feature');

	($crc, $cout, $cerr) = run_differential('--corpus', $c2, '--check');
	is($crc, 1, '--check also refuses an uncovered corpus feature');
	like($cerr, qr/fake_feature/, 'and names it');
}

# --- the jawnql adapter comparison ------------------------------------------
($rc, $out, $err) = run_differential('--engine', 'jawnql');
is($rc, 2, '--engine jawnql without an adapter command is refused');
like($err, qr/needs --jawnql-cmd/, 'and asks for the command');

my $mini_dialect = "$tmp/mini.sql";
write_text($mini_dialect, <<'SQL');
-- @case one
SELECT 1 AS x;

-- @error bad
INSERT INTO nope VALUES (1);
SQL
my $mini_golden = "$tmp/mini-golden.json";
($rc, $out, $err) = run_differential(
	'--schema', "$root/database/schema.sql",
	'--dialect', $mini_dialect,
	'--golden', $mini_golden,
	'--write-golden',
);
is($rc, 0, 'a mini dialect fixture records its own golden') or diag("$out$err");
ok(-e $mini_golden, 'the mini golden exists');

my $good_adapter = "$tmp/good-adapter.pl";
write_text($good_adapter, <<'PERL');
use strict;
use warnings;
use JSON::PP;
local $/;
my $line = <STDIN>;
my $req = JSON::PP->new->utf8->decode($line);
my $sql = $req->{'sql'} // '';
if ($sql =~ /^\s*SELECT 1 AS x\s*$/i) {
	print JSON::PP->new->utf8->encode({
		'columns' => ['x'],
		'rows' => [[['integer', '1']]],
	}), "\n";
} else {
	print JSON::PP->new->utf8->encode({ 'error' => 'no such table: nope' }), "\n";
}
PERL
{
	my $good_report = "$tmp/good-report.json";
	my ($arc, $aout, $aerr) = run_differential(
		'--dialect', $mini_dialect,
		'--golden', $mini_golden,
		'--engine', 'jawnql',
		'--jawnql-cmd', "$^X $good_adapter",
		'--report', $good_report,
		'--verbose',
	);
	is($arc, 0, 'a matching jawnql adapter passes the golden comparison') or diag("$aout$aerr");
	like($aout, qr/matches SQLite golden on 1 cases and 1 error cases/, 'and reports the matched cases');
	my $gr = eval { JSON::PP->new->utf8->decode(slurp($good_report)) };
	is(ref $gr, 'HASH', 'the adapter comparison writes a report') or diag("$@");
	is($gr->{'engine'}, 'jawnql', 'report engine is jawnql');
	is($gr->{'status'}, 'pass', 'report status pass');
	is($gr->{'total'}, 2, 'two checks (one case, one error parity)');
	is($gr->{'passed'}, 2, 'both passed');
	is($gr->{'failed'}, 0, 'none failed');
	is_deeply($gr->{'mismatches'}, [], 'no mismatches listed');
}

my $bad_adapter = "$tmp/bad-adapter.pl";
write_text($bad_adapter, <<'PERL');
use strict;
use warnings;
use JSON::PP;
local $/;
my $line = <STDIN>;
print JSON::PP->new->utf8->encode({ 'error' => 'not implemented' }), "\n";
PERL
{
	my $bad_report = "$tmp/bad-report.json";
	my ($arc, $aout, $aerr) = run_differential(
		'--dialect', $mini_dialect,
		'--golden', $mini_golden,
		'--engine', 'jawnql',
		'--jawnql-cmd', "$^X $bad_adapter",
		'--report', $bad_report,
	);
	is($arc, 1, 'a mismatching jawnql adapter fails the comparison');
	like($aerr, qr/mismatches against SQLite golden/, 'and names the mismatches');
	like($aerr, qr/one: jawnql errored/, 'including the failing case');
	my $br = eval { JSON::PP->new->utf8->decode(slurp($bad_report)) };
	is(ref $br, 'HASH', 'the failing comparison writes a report') or diag("$@");
	is($br->{'status'}, 'fail', 'report status fail');
	is($br->{'total'}, 2, 'two checks');
	is($br->{'passed'}, 1, 'the error-parity check still passed');
	is($br->{'failed'}, 1, 'the case failed');
	like($br->{'mismatches'}[0] // '', qr/one: jawnql errored/, 'the mismatch is recorded in the report');
}

done_testing();
