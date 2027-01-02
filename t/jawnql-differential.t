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
our @diff_scratch;
# A run cut short (Ctrl-C, a timeout kill) used to leave these empty captures
# beside the repo root, and two were committed by accident (v0.2.48): the map
# then saw unmapped paths and t/93's scoped-run check failed. The END block
# removes them on any exit; .gitignore keeps them out of git if one survives.
END { unlink grep { defined && length && -e } @diff_scratch }
sub run_differential {
	my (@args) = @_;
	$seq++;
	my $out = "$root/.jawnql-diff-out.$$.$seq";
	my $err = "$root/.jawnql-diff-err.$$.$seq";
	push @diff_scratch, $out, $err;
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

is($g->{'schema_statements_ok'}, 241, 'the real schema loads all 241 statements (six FTS triggers removed; the parts table adds three; the runtime house tables and indexes add 46)');
is(scalar(keys %{ $g->{'schema_probes'} }), 12, 'all 12 schema probes ran');
is(scalar(keys %{ $g->{'dialect'}{'cases'} }), 67, 'all 67 dialect cases ran');
is(scalar(keys %{ $g->{'dialect'}{'errors'} }), 5, 'all 5 error-parity cases failed as expected');
like($g->{'sqlite_version'}, qr/^\d+\.\d+/, 'the SQLite version is recorded');

# schema probes cover the real schema shape
{
	my $objs = $g->{'schema_probes'}{'schema_objects'}{'rows'};
	my %counts = map { $_->[0][1] => $_->[1][1] } @$objs;
	ok(($counts{'table'} // 0) >= 90, 'the schema has the house tables (' . ($counts{'table'} // 0) . ')');
	ok(($counts{'index'} // 0) >= 180, 'and its indexes (' . ($counts{'index'} // 0) . ')');
	is(($counts{'trigger'} // 0), 0, 'and no legacy FTS triggers (the DAL maintains both indexes)');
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

	my $mut = $cases->{'json_mutation_query'};
	is_deeply($mut->{'rows'}[0][0], ['text', '{"a":9,"b":2,"c":3}'], 'json_set inserts a missing key and replaces one');
	is_deeply($mut->{'rows'}[0][1], ['text', '{"a":1,"b":2}'], 'json_insert leaves an existing key and adds a new one');
	is_deeply($mut->{'rows'}[0][2], ['text', '{"a":9}'], 'json_replace changes only an existing key');
	is_deeply($mut->{'rows'}[0][3], ['text', '{"b":2}'], 'json_remove drops the named path');
	is_deeply($mut->{'rows'}[0][4], ['text', '[1,20,3,4]'], 'json_set updates an array slot and appends with $[#]');

	my $patch = $cases->{'json_patch_query'};
	is_deeply($patch->{'rows'}[0][0], ['text', '{"a":1,"b":3,"c":4}'], 'json_patch merges an RFC 7396 patch');
	is_deeply($patch->{'rows'}[0][1], ['text', '{}'], 'and a null patch member removes the key');
	is_deeply($patch->{'rows'}[0][2], ['text', '"a\\"b"'], 'json_quote escapes a quoted string');

	my $val = $cases->{'json_valid_query'};
	is_deeply($val->{'rows'}[0][2], ['integer', '0'], 'json_valid refuses malformed JSON without raising');
	is_deeply($val->{'rows'}[0][4], ['integer', '0'], 'json_valid refuses trailing garbage');
	is_deeply($val->{'rows'}[0][6], ['null', undef], 'json_valid(NULL) is NULL');

	my $nq = $cases->{'json_nested_quoted_query'};
	is_deeply($nq->{'rows'}[0][0], ['text', 'x'], 'a quoted key path reaches a nested value');
	is_deeply($nq->{'rows'}[0][1], ['text', '20'], '-> returns the nested number as JSON text');
	is_deeply($nq->{'rows'}[0][2], ['integer', '20'], '->> returns the nested number as an integer');
	is_deeply($nq->{'rows'}[0][3], ['text', 'text'], 'typeof of -> is text');
	is_deeply($nq->{'rows'}[0][4], ['text', 'integer'], 'typeof of ->> is the value type');

	my $tl = $cases->{'json_type_length_query'};
	is_deeply($tl->{'rows'}[0][0], ['integer', '3'], 'json_array_length counts the array');
	is_deeply($tl->{'rows'}[0][2], ['null', undef], 'json_array_length of a missing path is NULL');
	is_deeply($tl->{'rows'}[0][3], ['text', 'null'], 'json_type names null');
	is_deeply($tl->{'rows'}[0][6], ['text', 'integer'], 'json_type names integer');
	is_deeply($tl->{'rows'}[0][7], ['text', 'real'], 'json_type names real');
	is_deeply($tl->{'rows'}[0][9], ['text', 'array'], 'json_type names array');
	is_deeply($tl->{'rows'}[0][11], ['null', undef], 'json_type of a missing path is NULL');

	my $grp = $cases->{'json_group_query'};
	is_deeply($grp->{'rows'}[0][0], ['text', '["a","b"]'], 'json_group_array follows the aggregate order');
	is_deeply($grp->{'rows'}[0][1], ['text', '{"a":10,"b":20}'], 'json_group_object builds key/value pairs');
	is_deeply($grp->{'rows'}[0][2], ['text', '[null,"x"]'], 'json_group_array keeps a NULL element as JSON null');

	my $par = $cases->{'json_doc_parity_query'};
	is($par->{'row_count'}, 2, 'legacy JSON text and JSONB document rows are compared');
	is_deeply($par->{'rows'}[0][1], ['integer', '1'], 'json_extract agrees on text and binary documents');
	is_deeply($par->{'rows'}[0][2], ['integer', '1'], 'json_type agrees on text and binary documents');
	is_deeply($par->{'rows'}[0][3], ['integer', '1'], 'json_array_length agrees on text and binary documents');
	is_deeply($par->{'rows'}[0][4], ['integer', '1'], '->> agrees on text and binary documents');
	is_deeply($par->{'rows'}[0][5], ['text', 'text'], 'the legacy column stays TEXT');
	is_deeply($par->{'rows'}[0][6], ['text', 'blob'], 'and the JSONB column stays BLOB');

	my $errs = $g->{'dialect'}{'errors'};
	like($errs->{'not_null_violation'}{'message'}, qr/NOT NULL constraint failed/, 'NOT NULL error parity');
	like($errs->{'unique_violation'}{'message'}, qr/UNIQUE constraint failed/, 'UNIQUE error parity');
	like($errs->{'json_malformed_extract'}{'message'}, qr/malformed JSON/, 'malformed JSON error parity for extraction');
	like($errs->{'json_malformed_set'}{'message'}, qr/malformed JSON/, 'malformed JSON error parity for mutation');
	like($errs->{'json_bad_path'}{'message'}, qr/bad JSON path/, 'bad JSON path error parity');

	# round-2/round-3 sampled shapes (job 00001270)
	my $mw = $cases->{'mixed_wildcard_rowid'};
	is_deeply($mw->{'columns'}, [qw(_rowid id name grp score note tag)], 'the wildcard expands after the expression column');
	is_deeply($mw->{'rows'}[0][0], ['integer', '1'], 'the _rowid column carries the rowid');
	is_deeply($mw->{'rows'}[5][1], ['integer', '6'], 'and the wildcard keeps the full row');
	is_deeply($mw->{'allowances'}, ['order_unspecified'], 'a scan without ORDER BY records its order allowance');

	my $oc = $cases->{'order_by_cast_limit'};
	is($oc->{'row_count'}, 1, 'ORDER BY an expression with LIMIT 1 returns one row');
	is_deeply($oc->{'rows'}[0][0], ['text', 'two'], 'CAST sorts the text column numerically');
	ok(!exists $oc->{'allowances'}, 'a LIMIT over a unique ordering key needs no allowance');

	my $tl = $cases->{'text_affinity_literal_le'};
	is($tl->{'row_count'}, 3, 'TEXT affinity compares the literal as text: 0, -1 and the empty string');
	is_deeply([ map { $_->[0][1] } @{ $tl->{'rows'} } ], ['1', '2', '5'], 'and excludes the numeric-looking abc and 10');
	my $te = $cases->{'text_affinity_literal_eq'};
	is($te->{'row_count'}, 1, 'text_col = 0 matches only the text 0');
	is_deeply($te->{'rows'}[0][0], ['integer', '1'], 'and not the empty string or abc');

	my $fc = $cases->{'float_sum_compensated'};
	is_deeply($fc->{'rows'}[0][0], ['real', '0.59999999999999998'], 'compensated SUM matches SQLite bits for 0.1+0.2+0.3');
	is_deeply($fc->{'rows'}[0][2], ['real', '0.19999999999999998'], 'and AVG of the same rows');
	my $fx = $cases->{'float_sum_cancel'};
	is_deeply($fx->{'rows'}[0][0], ['real', '1'], 'compensated SUM keeps the middle term when 1e100 cancels');

	my $gc = $cases->{'group_concat_rowid_order'};
	is_deeply($gc->{'rows'}[1][1], ['text', '4,3'], 'group_concat follows SQLite covering-index scan order');
	is_deeply($gc->{'allowances'}, ['group_concat_order'], 'and records the member-order allowance');

	my $nb = $cases->{'non_utf8_text_roundtrip'};
	is($nb->{'row_count'}, 3, 'non-UTF-8 TEXT rows round-trip');
	is_deeply($nb->{'rows'}[0][1], ['text', 'text'], 'invalid UTF-8 bytes stay a TEXT value');
	is_deeply($nb->{'rows'}[0][2], ['text', '41FF42'], 'and keep their exact bytes');
	is_deeply($nb->{'rows'}[0][3], ['integer', '3'], 'length counts bytes');
	is_deeply($nb->{'rows'}[1][2], ['text', '80'], 'a lone 0x80 byte survives too');

	my $ne = $cases->{'correlated_not_exists'};
	is_deeply([ map { $_->[0][1] } @{ $ne->{'rows'} } ], ['2', '3', '4'], 'correlated NOT EXISTS keeps the unmatched rows');
	my $ci = $cases->{'correlated_in_subquery'};
	is($ci->{'row_count'}, 1, 'correlated IN matches one outer row');
	is_deeply($ci->{'rows'}[0][1], ['text', 'a'], 'and names the correlated key');

	# round-4 LIKE ESCAPE and COLLATE NOCASE (job 00001283)
	my $le = $cases->{'like_escape_query'};
	my %lev;
	for my $i (0 .. $#{ $le->{'columns'} }) {
		$lev{ $le->{'columns'}[$i] } = $le->{'rows'}[0][$i];
	}
	is_deeply($lev{'escaped_percent'}, ['integer', '1'], 'ESCAPE makes % literal in the pattern');
	is_deeply($lev{'escaped_percent_miss'}, ['integer', '0'], 'and a literal % does not match other text');
	is_deeply($lev{'trailing_escape'}, ['integer', '0'], 'a trailing escape char never matches (SQLite)');
	is_deeply($lev{'negated_miss'}, ['integer', '1'], 'NOT LIKE ... ESCAPE negates the comparison');
	is_deeply($lev{'null_escape'}, ['null', undef], 'a NULL escape yields NULL');

	my $nc = $cases->{'collate_nocase_query'};
	is_deeply(
		[ map { $_->[1] } @{ $nc->{'rows'}[0] } ],
		['1', '1', '0', '1', '0'],
		'NOCASE folds ASCII letters and leaves BINARY case-sensitive',
	);
	my $no = $cases->{'collate_nocase_order_query'};
	is_deeply([ map { $_->[0][1] } @{ $no->{'rows'} } ], ['A', 'a', 'b'], 'ORDER BY COLLATE NOCASE sorts case-insensitively');
	my $na = $cases->{'collate_nocase_affinity_query'};
	is_deeply($na->{'rows'}[0][0], ['integer', '1'], 'a numeric literal keeps the column TEXT affinity before NOCASE');
	is_deeply($na->{'rows'}[0][1], ['integer', '1'], 'and NOCASE matches the folded text');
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
	is($r->{'total'}, 72, '72 dialect checks');
	is($r->{'passed'}, 72, 'all passed');
	is($r->{'failed'}, 0, 'none failed');
	is($r->{'schema_matches'}, JSON::PP::true, 'schema matches the golden');
	is($r->{'schema_probes_passed'}, 12, 'twelve schema probes passed');
	is(scalar(keys %{ $r->{'cases'} || {} }), 72, 'every case has a verdict');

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

# --- -- @allow allowances -----------------------------------------------------
{
	my $allow_dialect = "$tmp/allow.sql";
	write_text($allow_dialect, <<'SQL');
-- @case plain
SELECT 1 AS x;

-- @case unordered
-- @allow order_unspecified
SELECT 2 AS y;
SQL
	my $allow_golden = "$tmp/allow-golden.json";
	my ($arc, $aout, $aerr) = run_differential(
		'--schema', "$root/database/schema.sql",
		'--dialect', $allow_dialect,
		'--golden', $allow_golden,
		'--write-golden',
	);
	is($arc, 0, 'the allowance fixture records its own golden') or diag("$aout$aerr");
	my $ag = eval { JSON::PP->new->utf8->decode(slurp($allow_golden)) };
	is_deeply($ag->{'dialect'}{'cases'}{'unordered'}{'allowances'}, ['order_unspecified'], 'the golden records the case allowance');
	ok(!exists $ag->{'dialect'}{'cases'}{'plain'}{'allowances'}, 'a case with no @allow records none');

	my $allow_adapter = "$tmp/allow-adapter.pl";
	write_text($allow_adapter, <<'PERL');
use strict;
use warnings;
use JSON::PP;
local $/;
my $req = JSON::PP->new->utf8->decode(<STDIN>);
my $sql = $req->{'sql'} // '';
if ($sql =~ /^\s*SELECT 1 AS x\s*$/i) {
	print JSON::PP->new->utf8->encode({ 'columns' => ['x'], 'rows' => [[['integer', '1']]] }), "\n";
} else {
	# same column names and row count, only the order-only value differs
	print JSON::PP->new->utf8->encode({ 'columns' => ['y'], 'rows' => [[['integer', '9']]] }), "\n";
}
PERL
	my $allow_report = "$tmp/allow-report.json";
	my ($brc, $bout, $berr) = run_differential(
		'--dialect', $allow_dialect,
		'--golden', $allow_golden,
		'--engine', 'jawnql',
		'--jawnql-cmd', "$^X $allow_adapter",
		'--report', $allow_report,
	);
	is($brc, 0, 'an allowance accepts a same-shape hash difference') or diag("$bout$berr");
	like($bout, qr/1 accepted by allowance: unordered\(order_unspecified\)/, 'and names the accepted case');
	my $ar = eval { JSON::PP->new->utf8->decode(slurp($allow_report)) };
	is_deeply($ar->{'accepted'}, ['unordered(order_unspecified)'], 'the report lists the accepted case');
	is($ar->{'passed'}, 2, 'the accepted case counts as passed');
	is($ar->{'cases'}{'unordered'}, 'accepted order_unspecified', 'and its verdict names the allowance');

	my $short_adapter = "$tmp/allow-short-adapter.pl";
	write_text($short_adapter, <<'PERL');
use strict;
use warnings;
use JSON::PP;
local $/;
my $req = JSON::PP->new->utf8->decode(<STDIN>);
my $sql = $req->{'sql'} // '';
if ($sql =~ /^\s*SELECT 1 AS x\s*$/i) {
	print JSON::PP->new->utf8->encode({ 'columns' => ['x'], 'rows' => [[['integer', '1']]] }), "\n";
} else {
	print JSON::PP->new->utf8->encode({ 'columns' => ['y'], 'rows' => [] }), "\n";
}
PERL
	my ($crc, $cout, $cerr) = run_differential(
		'--dialect', $allow_dialect,
		'--golden', $allow_golden,
		'--engine', 'jawnql',
		'--jawnql-cmd', "$^X $short_adapter",
	);
	is($crc, 1, 'an allowance never accepts a row-count difference');
	like($cerr, qr/unordered: result hash differs/, 'the row-count difference is still reported');

	my $bad_dialect = "$tmp/allow-bad.sql";
	write_text($bad_dialect, "-- \@allow made_up\nSELECT 1 AS x;\n");
	my ($drc, $dout, $derr) = run_differential('--dialect', $bad_dialect, '--golden', $allow_golden, '--check');
	isnt($drc, 0, 'an unknown @allow name is refused');
	like($derr, qr/unknown \@allow name\(s\) made_up/, 'and the refused name is reported');

	my $stripped = eval { JSON::PP->new->utf8->decode(slurp($allow_golden)) };
	delete $stripped->{'dialect'}{'cases'}{'unordered'}{'allowances'};
	my $stripped_golden = "$tmp/allow-stripped.json";
	write_text($stripped_golden, JSON::PP->new->utf8->canonical->pretty->encode($stripped));
	my ($mrc, $mout, $merr) = run_differential(
		'--dialect', $allow_dialect,
		'--golden', $stripped_golden,
		'--check',
	);
	is($mrc, 1, '--check fails when a recorded allowance was removed from the golden');
	like($merr, qr/dialect\/unordered allowances drifted/, 'and names the drifted allowances');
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
