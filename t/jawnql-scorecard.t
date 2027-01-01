#!/usr/bin/perl
# tests-for: scripts/jawnql_scorecard.pl scripts/jawnql_bench.pl docs/jawnql-scorecard.md t/fixtures/jawnql-scorecard-queries.json t/fixtures/jawnql-scorecard-budgets.json t/fixtures/jawnql-compression-policy.json engine/crates/jawnql-bench/src/slice6b.rs engine/crates/jawnql-bench/src/bin/slice6b.rs
# covers:    the slice 0 SQLite-vs-jawnql scorecard harness on a synthetic
#            database: scripts/jawnql_bench.pl measures a copy (storage, query
#            hashes/latency, writes, power, memory, skipped optional tables) without
#            touching the source; scripts/jawnql_scorecard.pl records the SQLite
#            baseline with the jawnql side pending, gates pending under --strict,
#            writes/replaces a slice row via --record, and compares against a
#            jawnql CLI (pass with generous budgets, fail on latency/storage
#            regression). Budget fixture carries parity gates and the 12.5%
#            compression threshold. Fixtures only - no real database or private data.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use DBI ();
use Digest::SHA ();
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $bench = "$root/scripts/jawnql_bench.pl";
my $scorecard = "$root/scripts/jawnql_scorecard.pl";
my $queries_fixture = "$root/t/fixtures/jawnql-scorecard-queries.json";
my $budgets_fixture = "$root/t/fixtures/jawnql-scorecard-budgets.json";
my $scorecard_doc = "$root/docs/jawnql-scorecard.md";

my $json = JSON::PP->new->utf8->canonical;

my $slice6b_source = slurp("$root/engine/crates/jawnql-bench/src/slice6b.rs");
like($slice6b_source, qr/pub fn run_slice6b\(/, 'slice 6b bench measurement is public');
like($slice6b_source, qr/pub fn check_slice6b\(/, 'slice 6b hard checks are public');
like($slice6b_source, qr/encode_document/, 'slice 6b measurement exercises canonical JDoc encode/decode');
like($slice6b_source, qr/put_path_index/, 'slice 6b measurement exercises the storage path index');
like($slice6b_source, qr/path_index_lookup/, 'slice 6b measurement exercises path-index lookup');
like($slice6b_source, qr/build_btree_index/, 'slice 6b measurement exercises the B+tree index');
like($slice6b_source, qr/jawnql-bench\/1/, 'slice 6b measurement emits the jawnql-bench/1 document');
like(slurp("$root/engine/crates/jawnql-bench/src/bin/slice6b.rs"), qr/run_slice6b/, 'slice 6b bench binary prints the measurement');
like(slurp($scorecard_doc), qr/slice 6b jawnql-bench measurement/i, 'scorecard records the slice 6b jawnql bench cell');
like(slurp($scorecard), qr/FTS queries are measured by the search_latency gate/, 'FTS queries are excluded from the generic query latency gate');
like(slurp($scorecard), qr/'search_latency'/, 'the search_latency gate is wired');

sub slurp {
	my ($path) = @_;
	open my $fh, '<:raw', $path or die "cannot read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub spew {
	my ($path, $text) = @_;
	open my $fh, '>:raw', $path or die "cannot write $path: $!\n";
	print $fh $text;
	close $fh;
}

sub has_zstd {
	for my $dir (split /:/, ($ENV{'PATH'} // '')) {
		return 1 if -f "$dir/zstd" && -x "$dir/zstd";
	}
	return 0;
}

sub run_cmd {
	my (@cmd) = @_;
	my $pid = open my $fh, '-|', @cmd;
	die "cannot run @cmd: $!" unless defined $pid;
	local $/;
	my $out = <$fh>;
	close $fh;
	my $exit = $? >> 8;
	return (defined $out ? $out : '', $exit);
}

# --- fixtures: budgets ------------------------------------------------------

my $budgets = $json->decode(slurp($budgets_fixture));
is($budgets->{'schema'}, 'jawnql-scorecard-budgets/1', 'budget fixture schema');
is($budgets->{'storage'}{'total_bytes_ratio_max'}, 0.875, 'storage budget requires 12.5% savings');
is($budgets->{'storage'}{'compression_threshold_permille'}, 125, 'compression threshold is 12.5%');
is($budgets->{'speed'}{'latency_p50_ratio_max'}, 1.0, 'p50 parity budget');
is($budgets->{'speed'}{'latency_p95_ratio_max'}, 1.0, 'p95 parity budget');
is($budgets->{'speed'}{'write_ops_per_sec_ratio_min'}, 1.0, 'write throughput parity budget');
is($budgets->{'search'}{'latency_p50_ratio_max'}, 1.0, 'FTS search p50 parity budget');
is($budgets->{'search'}{'latency_p95_ratio_max'}, 1.0, 'FTS search p95 parity budget');
is($budgets->{'power'}{'fsyncs_per_commit_batch_max'}, 1, 'group commit one fsync per batch');
is($budgets->{'power'}{'idle_wakeups_max'}, 0, 'no idle wakeups');
ok($budgets->{'correctness'}{'parity_required'}, 'correctness parity required');
ok(exists $budgets->{'baseline_sqlite'}{'profiles'}{'house'}, 'budget fixture records the SQLite baseline');

my $queries = $json->decode(slurp($queries_fixture));
ok(ref $queries->{'profiles'} eq 'HASH', 'query fixture has profiles');
for my $profile (qw(house code_index memory_index)) {
	ok(ref $queries->{'profiles'}{$profile}{'queries'} eq 'ARRAY', "query profile $profile exists");
}

like(slurp($scorecard_doc), qr/jawnql-scorecard:auto:start/, 'scorecard doc has auto markers');
like(slurp($scorecard_doc), qr/12\.5\s*%/, 'scorecard doc states the 12.5% compression gate');
like(slurp($scorecard_doc), qr/Compression policy measurements/, 'scorecard doc records compression policy measurements');
{
	my $policy_fixture = "$root/t/fixtures/jawnql-compression-policy.json";
	my $policy = $json->decode(slurp($policy_fixture));
	is($policy->{'schema'}, 'jawnql-compression-policy/1', 'compression policy fixture schema');
	is($policy->{'threshold_permille'}, 125, 'compression policy fixture threshold');
	for my $profile (qw(house code_index memory_index)) {
		ok(ref $policy->{'profiles'}{$profile}{'collections'} eq 'ARRAY',
			"compression policy fixture has $profile collections");
	}
}

# --- synthetic SQLite database for the house profile ------------------------

my $work = tempdir('jawnql-scorecard-test-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $db_path = "$work/house.db";
my @no_corpus = ('--corpus', "$work/missing-corpus.json",
	'--differential-json', "$work/missing-differential.json");
{
	my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	$dbh->do(q{CREATE TABLE settings (
		setting TEXT, value TEXT, timestamp TEXT, id INTEGER PRIMARY KEY,
		app TEXT, server_time TEXT, device TEXT, browser_tab_id TEXT,
		uuid TEXT UNIQUE, ost TEXT, subsetting TEXT, seed TEXT)});
	$dbh->do(q{CREATE TABLE appointments (
		uuid TEXT UNIQUE, app TEXT, timestamp TEXT, status TEXT, data TEXT)});
	$dbh->do(q{CREATE TABLE websockets (
		uuid TEXT UNIQUE, app TEXT, connected TEXT, browser_tab_id TEXT,
		timestamp TEXT)});
	$dbh->do(q{CREATE TABLE cache (
		uuid TEXT UNIQUE, app TEXT, device TEXT, timestamp TEXT)});
	$dbh->do(q{CREATE TABLE blobs (
		id INTEGER PRIMARY KEY, note LONGTEXT, payload BLOB, vec BLOB)});
	$dbh->do(q{CREATE INDEX idx_blobs_note ON blobs(note)});

	my $ins = $dbh->prepare('INSERT INTO settings (setting,value,timestamp,app,server_time,device,uuid) VALUES (?,?,?,?,?,?,?)');
	for my $i (1 .. 30) {
		my $setting = $i == 1 ? 'payment_background_colour' : "setting_$i";
		$ins->execute($setting, "#66b5ff", '1793031947000', 'misc', '1793031947000',
			'computer', "setting-uuid-$i");
	}
	my $ai = $dbh->prepare('INSERT INTO appointments (uuid,app,timestamp,status,data) VALUES (?,?,?,?,?)');
	$ai->execute('appt-uuid-1', 'music', '1834519568881', 'done',
		'{"status":"done","total":12.5}');
	for my $i (2 .. 20) {
		$ai->execute("appt-uuid-$i", $i % 2 ? 'music' : 'journal',
			9999999999999 - $i, 'pending', "not-json-$i");
	}
	my $wi = $dbh->prepare('INSERT INTO websockets (uuid,app,connected,browser_tab_id,timestamp) VALUES (?,?,?,?,?)');
	for my $i (1 .. 5) {
		$wi->execute("ws-uuid-$i", 'chat', '1', 'tab-1', '1834519568881');
	}
	my $ci = $dbh->prepare('INSERT INTO cache (uuid,app,device,timestamp) VALUES (?,?,?,?)');
	for my $i (1 .. 10) {
		$ci->execute("cache-uuid-$i", 'chat', 'computer', '1834519568881');
	}
	# A compressible long-text/blob table and an incompressible pseudo-random
	# vector blob for the compression policy probe (decision 14 threshold).
	my $note = 'the quick brown fox jumps over the lazy dog; ' x 14;
	my $bo = $dbh->prepare('INSERT INTO blobs (id,note,payload,vec) VALUES (?,?,?,CAST(? AS BLOB))');
	for my $i (1 .. 40) {
		my $material = "row-$i";
		my $vec = '';
		while (length($vec) < 400) {
			$material = Digest::SHA::sha256($material);
			$vec .= $material;
		}
		$vec = substr($vec, 0, 400);
		$bo->execute($i, $note . " row $i", 'A' x 400, $vec);
	}
	$dbh->disconnect;
}

# --- scripts/jawnql_bench.pl ------------------------------------------------

{
	my ($out, $exit) = run_cmd($^X, $bench, '--db', $db_path,
		'--queries', $queries_fixture, '--profile', 'house',
		'--repeat', '3', '--writes', '25', '--json');
	is($exit, 0, 'jawnql_bench.pl exits 0 on the synthetic database')
		or diag($out);
	my $r = eval { JSON::PP->new->decode($out) };
	ok(ref $r eq 'HASH', 'bench prints a JSON result') or diag($@);
	is($r->{'schema'}, 'jawnql-bench/1', 'bench result schema');
	is($r->{'engine'}, 'sqlite', 'bench engine is sqlite');
	is($r->{'profile'}, 'house', 'bench profile is recorded');
	cmp_ok($r->{'storage'}{'checkpointed_bytes'}, '>', 0, 'bench measures checkpointed bytes');
	is($r->{'storage'}{'page_size'}, 4096, 'bench records page size');
	is($r->{'correctness'}{'queries_error'}, 0, 'no fixture query errored');
	is($r->{'correctness'}{'queries_ok'}, 10, 'ten queries ran (FTS optional table skipped)');
	is($r->{'correctness'}{'queries_total'}, 12, 'twelve fixture queries total');
	is($r->{'queries'}{'appointments_fts'}{'status'}, 'skipped_missing_table',
		'optional FTS table is skipped when absent');
	is($r->{'queries'}{'appointments_fts_ranked'}{'status'}, 'skipped_missing_table',
		'the call-site-shaped FTS query is skipped when the optional table is absent');
	my $lookup = $r->{'queries'}{'settings_lookup'};
	is($lookup->{'status'}, 'ok', 'settings_lookup ran');
	is($lookup->{'rows'}, 1, 'settings_lookup found one row');
	like($lookup->{'result_sha256'}, qr/\A[0-9a-f]{64}\z/, 'result hash is sha256');
	cmp_ok($lookup->{'latency'}{'p50_ms'}, '>=', 0, 'p50 is a positive millisecond value');
	is($r->{'queries'}{'appointments_json'}{'rows'}, 1, 'JSON query skipped malformed rows');
	is($r->{'writes'}{'status'}, 'ok', 'write benchmark ran');
	cmp_ok($r->{'writes'}{'insert_ops_per_sec'}, '>', 0, 'insert throughput measured');
	cmp_ok($r->{'writes'}{'ops'}, '==', 25, 'write probe used requested row count');
	ok(defined $r->{'power'}{'cpu_ms'}, 'cpu time measured');
	ok(defined $r->{'memory'}{'rss_peak_mb'}, 'peak RSS measured');
	is($r->{'power'}{'network_bytes'}, 0, 'no network bytes');
	is(-s $db_path > 0, 1, 'source database still present');
}

# --- compression policy probe (decision 14, section 5.5 of the format) -----

subtest 'compression policy probe' => sub {
	if (!has_zstd()) {
		plan skip_all => 'zstd CLI not installed';
	}
	my ($out, $exit) = run_cmd($^X, $bench, '--db', $db_path,
		'--compress-profile', '--compress-pages', '16', '--compress-db-pages', '32',
		'--compress-values', '20', '--compress-collections', '20', '--json');
	is($exit, 0, 'jawnql_bench.pl --compress-profile exits 0') or diag($out);
	my $c = eval { JSON::PP->new->decode($out) };
	ok(ref $c eq 'HASH', 'compress profile prints JSON') or diag($@);
	is($c->{'schema'}, 'jawnql-compress-profile/1', 'compress profile schema');
	is($c->{'status'}, 'ok', 'compress profile status ok');
	ok(defined $c->{'zstd_version'}, 'zstd version recorded');
	ok(defined $c->{'database_sample'}{'zstd1'}{'ratio'}, 'database sample ratio measured');
	my $blobs = $c->{'collections'}{'blobs'};
	ok(defined $blobs, 'blobs collection measured');
	ok($blobs->{'threshold_met'}, 'compressible blobs collection meets >=12.5%');
	like($blobs->{'recommended_codec'}, qr/^zstd:/, 'compressible collection recommends zstd');
	my %overflow = map { $_->{'column'} => $_ } @{ $c->{'overflow_columns'} || [] };
	ok(defined $overflow{'payload'}, 'compressible payload column sampled');
	ok($overflow{'payload'}{'threshold_met'}, 'payload overflow meets >=12.5%');
	ok(defined $overflow{'vec'}, 'incompressible vec column sampled');
	ok(!$overflow{'vec'}{'threshold_met'}, 'incompressible vec misses the 12.5% threshold');
	is($overflow{'vec'}{'recommended_codec'}, 'none', 'incompressible vec recommends none');
};

# --- scripts/jawnql_scorecard.pl: SQLite baseline, pending jawnql ----------

my $baseline_json;
{
	my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--compare-sqlite', '--compression', '--compression-top', '10',
		'--only', 'house', '--db', "house=$db_path",
		'--fixtures', $queries_fixture, '--budgets', $budgets_fixture,
		'--corpus', "$work/missing-corpus.json",
		'--differential-json', "$work/missing-differential.json",
		'--repeat', '2', '--writes', '10', '--slice', '0', '--json');
	is($exit, 0, 'scorecard --compare-sqlite exits 0 while jawnql is pending') or diag($out);
	$baseline_json = eval { JSON::PP->new->decode($out) };
	ok(ref $baseline_json eq 'HASH', 'scorecard prints JSON') or diag($@);
	is($baseline_json->{'schema'}, 'jawnql-scorecard/1', 'scorecard schema');
	is($baseline_json->{'slice'}, '0', 'slice label recorded');
	is($baseline_json->{'compression'}, 1, 'compression flag recorded in the report');
	is($baseline_json->{'gate'}{'status'}, 'pending', 'jawnql side is pending in slice 0');
	my $p = $baseline_json->{'profiles'}{'house'};
	if (has_zstd()) {
		my $comp = $p->{'compression'};
		ok(ref $comp eq 'HASH', 'scorecard measured compression for house');
		is($comp->{'status'}, 'ok', 'scorecard compression probe status ok');
		cmp_ok($comp->{'summary'}{'collections_measured'}, '>=', 1, 'scorecard compression measured collections');
		my ($cgate) = grep { ($_->{'name'} // '') eq "house\0compression_probe" }
			@{ $baseline_json->{'gate'}{'checks'} };
		ok(defined $cgate, 'compression_probe gate check present');
		is(defined $cgate ? $cgate->{'status'} : undef, 'pass', 'compression probe gate passes');
	}
	else {
		skip 'zstd CLI not installed', 5;
	}
	is($p->{'sqlite'}{'status'}, 'ok', 'sqlite baseline measured');
	is($p->{'jawnql'}{'status'}, 'not_implemented', 'jawnql engine is not built yet');
	is($p->{'compare'}{'status'}, 'pending', 'compare gate is pending');
	is($baseline_json->{'correctness'}{'corpus'}{'status'}, 'pending',
		'corpus fixture status is pending when absent');
	is($baseline_json->{'correctness'}{'differential'}{'status'}, 'pending',
		'differential report status is pending when absent');
	my @pending = grep { ($_->{'status'} // '') eq 'pending' } @{ $baseline_json->{'gate'}{'checks'} };
	ok(scalar(@pending) >= 1, 'gate checks carry the pending jawnql entry');
}

# corpus + differential golden shapes are folded into correctness
{
	my $corpus_file = "$work/sql-corpus.json";
	spew($corpus_file, $json->encode({
		schema => 1,
		statements => [ { id => 's1' }, { id => 's2' }, { id => 's3' } ],
		assignments => [ { feature => 'a' }, { feature => 'b' } ],
		unsupported => [ { feature => 'c', job => '00000704' } ],
		features => [ 'a', 'b' ],
	}));
	my $diff_file = "$work/differential-golden.json";
	spew($diff_file, $json->encode({
		schema => 1,
		sqlite_version => '3.46.1',
		dialect => { cases => { one => {}, two => {} }, errors => [ 'e1' ] },
		schema_probes => { p1 => [], p2 => [] },
		coverage => { a => [], b => [] },
		schema_statements_ok => 198,
	}));
	my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--only', 'house', '--db', "house=$db_path",
		'--fixtures', $queries_fixture, '--budgets', $budgets_fixture,
		'--corpus', $corpus_file, '--differential-json', $diff_file,
		'--repeat', '1', '--writes', '5', '--slice', 'corpus-shape', '--json');
	is($exit, 0, 'scorecard folds the corpus and differential fixtures') or diag($out);
	my $r = eval { JSON::PP->new->decode($out) };
	my $corpus = $r->{'correctness'}{'corpus'};
	is($corpus->{'status'}, 'available', 'corpus status available');
	is($corpus->{'entries'}, 3, 'corpus statement count recorded');
	is($corpus->{'assignments'}, 2, 'corpus assignments count recorded');
	is($corpus->{'unsupported'}, 1, 'corpus unsupported count recorded');
	my $diff = $r->{'correctness'}{'differential'};
	is($diff->{'status'}, 'available', 'differential golden available');
	is($diff->{'golden'}, 1, 'differential golden flag set');
	is($diff->{'dialect_cases'}, 2, 'differential dialect cases counted');
	is($diff->{'schema_probes'}, 2, 'differential schema probes counted');
	is($diff->{'coverage_features'}, 2, 'differential coverage features counted');
	my ($md, $mexit) = run_cmd($^X, $scorecard, '--root', $work,
		'--only', 'house', '--db', "house=$db_path",
		'--fixtures', $queries_fixture, '--budgets', $budgets_fixture,
		'--corpus', $corpus_file, '--differential-json', $diff_file,
		'--repeat', '1', '--writes', '5', '--slice', 'corpus-shape', '--markdown');
	is($mexit, 0, 'scorecard markdown with corpus exits 0');
	like($md, qr/corpus available \(3 statements, 1 unsupported assigned\)/, 'markdown row names the corpus count');
	like($md, qr/differential golden \(2 dialect cases, 2 probes\)/, 'markdown row names the differential golden');
}

# --strict turns the pending jawnql side into a failure.
{
	my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--compare-sqlite', '--strict', '--only', 'house', '--db', "house=$db_path",
		'--fixtures', $queries_fixture, '--budgets', $budgets_fixture, @no_corpus,
		'--repeat', '1', '--writes', '5', '--slice', '0', '--json');
	is($exit, 1, 'scorecard --strict exits 1 while jawnql is pending');
	my $r = eval { JSON::PP->new->decode($out) };
	is($r->{'gate'}{'status'}, 'fail', 'strict pending becomes gate fail');
}

# --record updates a doc idempotently.
{
	my $doc_copy = "$work/scorecard.md";
	spew($doc_copy, slurp($scorecard_doc));
	for my $run (1, 2) {
		my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
			'--only', 'house', '--db', "house=$db_path",
			'--fixtures', $queries_fixture, '--budgets', $budgets_fixture, @no_corpus,
			'--repeat', '1', '--writes', '5', '--slice', 'test-slice',
			'--record', '--doc', $doc_copy);
		is($exit, 0, "scorecard --record exits 0 (run $run)") or diag($out);
	}
	my $doc_text = slurp($doc_copy);
	my @rows = $doc_text =~ /^\| test-slice \|.*$/mg;
	is(scalar(@rows), 1, 'recorded slice row appears exactly once');
	like($rows[0], qr/sqlite baseline \(jawnql pending\)/, 'recorded row names the sqlite baseline');
	my ($markdown, $mexit) = run_cmd($^X, $scorecard, '--root', $work,
		'--only', 'house', '--db', "house=$db_path",
		'--fixtures', $queries_fixture, '--budgets', $budgets_fixture, @no_corpus,
		'--repeat', '1', '--writes', '5', '--slice', 'base', '--markdown');
	is($mexit, 0, 'scorecard --markdown exits 0');
	like($markdown, qr/^\| base \| .* \| baseline \|\s*$/m, 'markdown row has the slice columns');
}

# --- compare against a fake jawnql CLI --------------------------------------

sub write_fake_jawnql {
	my ($path, $mutate) = @_;
	my $script = <<"PERL";
#!/usr/bin/perl
use strict;
use warnings;
use JSON::PP ();
BEGIN { require '$bench'; }
my \%arg;
while (\@ARGV) {
	my \$key = shift \@ARGV;
	\$arg{\$key} = shift \@ARGV if \$key =~ /^--/;
}
my \$result = JawnQL::Bench::measure(
	engine  => 'sqlite',
	db      => \$arg{'--db'},
	queries => \$arg{'--queries'},
	profile => \$arg{'--profile'},
	label   => \$arg{'--profile'},
	repeat  => \$arg{'--repeat'},
	writes  => \$arg{'--writes'},
);
\$result->{'engine'} = 'jawnql';
$mutate
print JSON::PP->new->utf8->canonical->encode(\$result), "\\n";
PERL
	spew($path, $script);
	chmod 0755, $path or die "chmod $path: $!";
	return $path;
}

my $generous = $json->decode(slurp($budgets_fixture));
$generous->{'storage'}{'total_bytes_ratio_max'} = 10;
$generous->{'speed'}{'latency_p50_ratio_max'} = 100;
$generous->{'speed'}{'latency_p95_ratio_max'} = 100;
$generous->{'speed'}{'write_ops_per_sec_ratio_min'} = 0.001;
$generous->{'speed'}{'single_commit_p50_ratio_max'} = 100;
$generous->{'speed'}{'startup_ratio_max'} = 100;
$generous->{'power'}{'cpu_ms_ratio_max'} = 100;
$generous->{'memory'}{'desktop_rss_peak_mb_max'} = 4096;
my $generous_file = "$work/budgets-generous.json";
spew($generous_file, $json->encode($generous));

my $fake_pass = write_fake_jawnql("$work/jawnql-pass", '');
{
	my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--compare-sqlite', '--jawnql-bin', $fake_pass, '--only', 'house',
		'--db', "house=$db_path", '--fixtures', $queries_fixture,
		'--budgets', $generous_file, @no_corpus, '--repeat', '1', '--writes', '5',
		'--slice', 'test-pass', '--json');
	is($exit, 0, 'compare passes with a parity jawnql CLI and generous budgets') or diag($out);
	my $r = eval { JSON::PP->new->decode($out) };
	is($r->{'gate'}{'status'}, 'pass', 'gate passes when jawnql matches SQLite');
	is($r->{'profiles'}{'house'}{'compare'}{'status'}, 'pass', 'profile compare passes');
	my ($parity) = grep { $_->{'name'} eq 'correctness_parity' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	is($parity->{'status'}, 'pass', 'query result hashes/counts match');
}

my $fake_fail = write_fake_jawnql("$work/jawnql-fail", <<'MUTATE');
for my $q (values %{ $result->{'queries'} }) {
	next unless ($q->{'status'} // '') eq 'ok';
	$q->{'latency'}{'p50_ms'} *= 2;
	$q->{'latency'}{'p95_ms'} *= 2;
}
$result->{'storage'}{'checkpointed_bytes'} *= 2;
MUTATE
{
	my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--compare-sqlite', '--jawnql-bin', $fake_fail, '--only', 'house',
		'--db', "house=$db_path", '--fixtures', $queries_fixture,
		'--budgets', $budgets_fixture, @no_corpus, '--repeat', '1', '--writes', '5',
		'--slice', 'test-fail', '--json');
	is($exit, 1, 'compare exits 1 on a latency/storage regression');
	my $r = eval { JSON::PP->new->decode($out) };
	is($r->{'gate'}{'status'}, 'fail', 'gate fails on regression');
	my ($storage) = grep { $_->{'name'} eq 'storage_total_bytes' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	is($storage->{'status'}, 'fail', 'storage budget gate fails');
	my ($latency) = grep { $_->{'name'} eq 'query_latency' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	is($latency->{'status'}, 'fail', 'latency budget gate fails');
}

# Search (FTS) latency budget: a tiny FTS5 database and one-query fixture
# must pass the search_latency gate at parity and fail when the jawnql FTS
# latency regresses beyond the search budget.
{
	my $fts_db = "$work/fts.db";
	my $dbh = DBI->connect("dbi:SQLite:dbname=$fts_db", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	$dbh->do(q{CREATE VIRTUAL TABLE docs_fts USING fts5(body, tokenize='unicode61')});
	my $ins = $dbh->prepare('INSERT INTO docs_fts (body) VALUES (?)');
	for my $row ('alpha beta gamma', 'beta delta', 'gamma epsilon') {
		$ins->execute($row);
	}
	$dbh->disconnect;
	my $fts_fixture = "$work/fts-queries.json";
	spew($fts_fixture, $json->encode({
		schema => 'jawnql-scorecard-queries/1',
		profiles => {
			house => {
				queries => [
					{
						name => 'docs_fts', kind => 'fts',
						sql => 'SELECT rowid FROM docs_fts WHERE docs_fts MATCH ? LIMIT 10',
						sample => [ { table => 'docs_fts', column => 'body', where => 'body IS NOT NULL', format => 'fts_phrase' } ],
					},
				],
			},
		},
	}));
	my $fts_budget = $json->decode(slurp($budgets_fixture));
	# The fake CLI re-measures latency in a separate process, so use a small
	# headroom over parity for the pass case (the fixture pins the real 1.0
	# parity budget above) while the regression case is far beyond it.
	$fts_budget->{'search'}{'latency_p50_ratio_max'} = 2;
	$fts_budget->{'search'}{'latency_p95_ratio_max'} = 2;
	$fts_budget->{'storage'}{'total_bytes_ratio_max'} = 10;
	$fts_budget->{'speed'}{'latency_p50_ratio_max'} = 100;
	$fts_budget->{'speed'}{'latency_p95_ratio_max'} = 100;
	$fts_budget->{'speed'}{'write_ops_per_sec_ratio_min'} = 0.001;
	$fts_budget->{'speed'}{'single_commit_p50_ratio_max'} = 100;
	$fts_budget->{'speed'}{'startup_ratio_max'} = 100;
	$fts_budget->{'power'}{'cpu_ms_ratio_max'} = 100;
	$fts_budget->{'memory'}{'desktop_rss_peak_mb_max'} = 4096;
	my $fts_budget_file = "$work/budgets-fts.json";
	spew($fts_budget_file, $json->encode($fts_budget));
	my $fake_fts_pass = write_fake_jawnql("$work/jawnql-fts-pass", '');
	my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--compare-sqlite', '--jawnql-bin', $fake_fts_pass, '--only', 'house',
		'--db', "house=$fts_db", '--fixtures', $fts_fixture,
		'--budgets', $fts_budget_file, @no_corpus, '--repeat', '1', '--writes', '5',
		'--slice', 'test-fts-pass', '--json');
	is($exit, 0, 'compare passes with a parity FTS query') or diag($out);
	my $r = eval { JSON::PP->new->decode($out) };
	my ($search) = grep { $_->{'name'} eq 'search_latency' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	is($search && $search->{'status'}, 'pass', 'search_latency gate passes at parity');

	my $fake_fts_slow = write_fake_jawnql("$work/jawnql-fts-slow", <<'MUTATE');
for my $q (values %{ $result->{'queries'} }) {
	next unless ($q->{'kind'} // '') eq 'fts';
	$q->{'latency'}{'p50_ms'} = ($q->{'latency'}{'p50_ms'} || 0) * 2 + 1;
	$q->{'latency'}{'p95_ms'} = ($q->{'latency'}{'p95_ms'} || 0) * 2 + 1;
}
MUTATE
	($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--compare-sqlite', '--jawnql-bin', $fake_fts_slow, '--only', 'house',
		'--db', "house=$fts_db", '--fixtures', $fts_fixture,
		'--budgets', $fts_budget_file, @no_corpus, '--repeat', '1', '--writes', '5',
		'--slice', 'test-fts-fail', '--json');
	is($exit, 1, 'compare fails when FTS latency regresses beyond the search budget');
	$r = eval { JSON::PP->new->decode($out) };
	($search) = grep { $_->{'name'} eq 'search_latency' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	is($search && $search->{'status'}, 'fail', 'search_latency gate fails on an FTS regression');
}
# Order-unspecified/tie semantics: a hash difference with the same row count is
# accepted (SQL does not define that order), while a row-count difference fails.
my $fake_order = write_fake_jawnql("$work/jawnql-order", <<'MUTATE');
for my $q (values %{ $result->{'queries'} }) {
	next unless ($q->{'status'} // '') eq 'ok';
	$q->{'result_sha256'} = '0' x 64;
	$q->{'order_unspecified'} = JSON::PP::true;
	last;
}
MUTATE
{
	my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--compare-sqlite', '--jawnql-bin', $fake_order, '--only', 'house',
		'--db', "house=$db_path", '--fixtures', $queries_fixture,
		'--budgets', $generous_file, @no_corpus, '--repeat', '1', '--writes', '5',
		'--slice', 'test-order', '--json');
	is($exit, 0, 'compare accepts an order-unspecified hash difference with matching row counts') or diag($out);
	my $r = eval { JSON::PP->new->decode($out) };
	my ($parity) = grep { $_->{'name'} eq 'correctness_parity' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	is($parity->{'status'}, 'pass', 'correctness_parity passes with an accepted order-unspecified difference');
	like($parity->{'detail'}, qr/accepted order-unspecified \(.*unordered-limit/, 'detail names the accepted order-unspecified query');
	my ($pend) = grep { $_->{'name'} eq 'jawnql_pending_queries' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	ok(!$pend, 'order-unspecified difference is not a pending query gap');
}
# Order-ties: an ORDER BY tie-break difference is accepted the same way.
my $fake_ties = write_fake_jawnql("$work/jawnql-ties", <<'MUTATE');
for my $q (values %{ $result->{'queries'} }) {
	next unless ($q->{'status'} // '') eq 'ok';
	$q->{'result_sha256'} = '0' x 64;
	$q->{'order_ties'} = JSON::PP::true;
	last;
}
MUTATE
{
	my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--compare-sqlite', '--jawnql-bin', $fake_ties, '--only', 'house',
		'--db', "house=$db_path", '--fixtures', $queries_fixture,
		'--budgets', $generous_file, @no_corpus, '--repeat', '1', '--writes', '5',
		'--slice', 'test-ties', '--json');
	is($exit, 0, 'compare accepts an order-ties hash difference with matching row counts') or diag($out);
	my $r = eval { JSON::PP->new->decode($out) };
	my ($parity) = grep { $_->{'name'} eq 'correctness_parity' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	is($parity->{'status'}, 'pass', 'correctness_parity passes with an accepted order-ties difference');
	like($parity->{'detail'}, qr/accepted order-unspecified \(.*order-ties/, 'detail names the accepted order-ties query');
}
my $fake_rows = write_fake_jawnql("$work/jawnql-rows", <<'MUTATE');
for my $q (values %{ $result->{'queries'} }) {
	next unless ($q->{'status'} // '') eq 'ok';
	$q->{'rows'} = ($q->{'rows'} // 0) + 1;
	$q->{'order_unspecified'} = JSON::PP::true;
	last;
}
MUTATE
{
	my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--compare-sqlite', '--jawnql-bin', $fake_rows, '--only', 'house',
		'--db', "house=$db_path", '--fixtures', $queries_fixture,
		'--budgets', $generous_file, @no_corpus, '--repeat', '1', '--writes', '5',
		'--slice', 'test-rows', '--json');
	is($exit, 1, 'compare fails when an order-unspecified query has a different row count');
	my $r = eval { JSON::PP->new->decode($out) };
	my ($parity) = grep { $_->{'name'} eq 'correctness_parity' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	is($parity->{'status'}, 'fail', 'correctness_parity fails on a row-count mismatch');
}
# --- --jawnql-store measures a built store from importer + import-bundle -----
my $fake_imp = "$work/fake-import-sqlite";
spew($fake_imp, <<'PERL');
#!/usr/bin/perl
use strict; use warnings; use File::Path qw(make_path);
my %arg; while (@ARGV) { my $k = shift @ARGV; $arg{$k} = shift @ARGV if $k =~ /^--/; }
make_path($arg{'--dest'});
open my $fh, '>', "$arg{'--dest'}/manifest.json" or die $!;
print $fh "{}\n";
close $fh;
print qq({"ok":1,"schema":"jawnql-import-sqlite/1"}\n);
PERL
chmod 0755, $fake_imp;
my $fake_bundle = "$work/fake-import-bundle";
spew($fake_bundle, <<'PERL');
#!/usr/bin/perl
use strict; use warnings;
my %arg; while (@ARGV) { my $k = shift @ARGV; $arg{$k} = shift @ARGV if $k =~ /^--/; }
open my $fh, '>:raw', $arg{'--db'} or die $!;
print $fh ('x' x 512);
close $fh;
open my $w, '>:raw', "$arg{'--db'}.jwal" or die $!;
print $w ('w' x 128);
close $w;
print qq({"ok":true,"tables":1,"rows":1,"mismatches":[]}\n);
PERL
chmod 0755, $fake_bundle;
{
	my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--compare-sqlite', '--jawnql-bin', $fake_pass, '--only', 'house',
		'--db', "house=$db_path", '--fixtures', $queries_fixture,
		'--budgets', $generous_file, @no_corpus, '--repeat', '1', '--writes', '5',
		'--jawnql-store', '--store-timeout', '60',
		'--store-import-cmd', $fake_imp, '--store-bundle-cmd', $fake_bundle,
		'--slice', 'test-store', '--json');
	is($exit, 0, 'compare passes with a measured jawnql store') or diag($out);
	my $r = eval { JSON::PP->new->decode($out) };
	my ($storage) = grep { $_->{'name'} eq 'storage_total_bytes' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	ok($storage, 'measuring the built store emits a storage_total_bytes gate');
	is($storage->{'status'}, 'pass', 'the measured store ratio passes the storage budget');
	is($r->{'profiles'}{'house'}{'jawnql'}{'storage'}{'checkpointed_bytes'}, 640, 'measured store bytes = db + jwal');
}
{
	my $slow_imp = "$work/fake-import-slow";
	spew($slow_imp, "#!/bin/sh\nsleep 5\n");
	chmod 0755, $slow_imp;
	my ($out, $exit) = run_cmd($^X, $scorecard, '--root', $work,
		'--compare-sqlite', '--jawnql-bin', $fake_pass, '--only', 'house',
		'--db', "house=$db_path", '--fixtures', $queries_fixture,
		'--budgets', $generous_file, @no_corpus, '--repeat', '1', '--writes', '5',
		'--jawnql-store', '--store-timeout', '1',
		'--store-import-cmd', $slow_imp, '--store-bundle-cmd', $fake_bundle,
		'--slice', 'test-store-timeout', '--json');
	my $r = eval { JSON::PP->new->decode($out) };
	my ($storage) = grep { $_->{'name'} eq 'storage_pending' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	ok($storage, 'a timed-out store import keeps storage_pending');
	like($storage->{'detail'}, qr/timed out after 1s/, 'the pending note names the timeout');
}

# --- --differential-cmd wires the differential oracle into the scorecard -----
{
	my $mini_dialect = "$work/diff-dialect.sql";
	spew($mini_dialect, "-- \@case one\nSELECT 1 AS x;\n\n-- \@error bad\nINSERT INTO nope VALUES (1);\n");
	my $mini_golden = "$work/diff-golden.json";
	my ($wout, $wexit) = run_cmd($^X, "$root/scripts/jawnql_differential.pl",
		'--root', $root, '--schema', "$root/database/schema.sql",
		'--dialect', $mini_dialect, '--golden', $mini_golden, '--write-golden');
	is($wexit, 0, 'mini differential golden recorded for the scorecard test') or diag($wout);

	my $good_diff = "$work/diff-good.pl";
	spew($good_diff, <<'PERL');
use strict;
use warnings;
use JSON::PP;
local $/;
my $req = JSON::PP->new->utf8->decode(<STDIN>);
my $sql = $req->{'sql'} // '';
if ($sql =~ /^\s*SELECT 1 AS x\s*$/i) {
	print JSON::PP->new->utf8->encode({ columns => ['x'], rows => [[['integer', '1']]] }), "\n";
} else {
	print JSON::PP->new->utf8->encode({ error => 'no such table: nope' }), "\n";
}
PERL
	my ($out, $exit) = run_cmd($^X, $scorecard,
		'--only', 'house', '--db', "house=$db_path", '--fixtures', $queries_fixture,
		'--budgets', $generous_file, @no_corpus,
		'--differential-json', $mini_golden, '--dialect', $mini_dialect,
		'--differential-cmd', "$^X $good_diff",
		'--repeat', '1', '--writes', '5', '--slice', 'test-diff', '--json');
	is($exit, 0, 'scorecard passes with a matching differential adapter') or diag($out);
	my $r = eval { JSON::PP->new->decode($out) };
	is($r->{'correctness'}{'differential'}{'status'}, 'available', 'differential report folded as available');
	is($r->{'correctness'}{'differential'}{'total'}, 2, 'differential report total folded');
	is($r->{'correctness'}{'differential'}{'passed'}, 2, 'differential report passed folded');
	is($r->{'correctness'}{'differential'}{'failed'}, 0, 'differential report failed folded');
	my ($gate) = grep { $_->{'name'} eq 'differential_oracle' } @{ $r->{'gate'}{'checks'} || [] };
	ok($gate, 'a differential_oracle gate row is recorded');
	is($gate->{'status'}, 'pass', 'the differential gate passes');

	my $bad_diff = "$work/diff-bad.pl";
	spew($bad_diff, <<'PERL');
use strict;
use warnings;
use JSON::PP;
local $/;
<STDIN>;
print JSON::PP->new->utf8->encode({ error => 'not implemented' }), "\n";
PERL
	my ($bout, $bexit) = run_cmd($^X, $scorecard,
		'--only', 'house', '--db', "house=$db_path", '--fixtures', $queries_fixture,
		'--budgets', $generous_file, @no_corpus,
		'--differential-json', $mini_golden, '--dialect', $mini_dialect,
		'--differential-cmd', "$^X $bad_diff",
		'--repeat', '1', '--writes', '5', '--slice', 'test-diff-fail', '--json');
	is($bexit, 1, 'scorecard fails on a mismatching differential adapter');
	my $br = eval { JSON::PP->new->decode($bout) };
	is($br->{'correctness'}{'differential'}{'status'}, 'fail', 'differential report folded as fail');
	is($br->{'correctness'}{'differential'}{'failed'}, 1, 'one differential check failed');
	my ($bgate) = grep { $_->{'name'} eq 'differential_oracle' } @{ $br->{'gate'}{'checks'} || [] };
	is($bgate->{'status'}, 'fail', 'the differential gate fails');
}

done_testing();
