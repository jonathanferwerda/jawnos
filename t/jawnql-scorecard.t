#!/usr/bin/perl
# tests-for: scripts/jawnql_scorecard.pl scripts/jawnql_bench.pl docs/jawnql-scorecard.md t/fixtures/jawnql-scorecard-queries.json t/fixtures/jawnql-scorecard-budgets.json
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

# --- synthetic SQLite database for the house profile ------------------------

my $work = tempdir('jawnql-scorecard-test-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $db_path = "$work/house.db";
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
	is($r->{'correctness'}{'queries_total'}, 11, 'eleven fixture queries total');
	is($r->{'queries'}{'appointments_fts'}{'status'}, 'skipped_missing_table',
		'optional FTS table is skipped when absent');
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

# --- scripts/jawnql_scorecard.pl: SQLite baseline, pending jawnql ----------

my $baseline_json;
{
	my ($out, $exit) = run_cmd($^X, $scorecard,
		'--compare-sqlite', '--only', 'house', '--db', "house=$db_path",
		'--fixtures', $queries_fixture, '--budgets', $budgets_fixture,
		'--repeat', '2', '--writes', '10', '--slice', '0', '--json');
	is($exit, 0, 'scorecard --compare-sqlite exits 0 while jawnql is pending') or diag($out);
	$baseline_json = eval { JSON::PP->new->decode($out) };
	ok(ref $baseline_json eq 'HASH', 'scorecard prints JSON') or diag($@);
	is($baseline_json->{'schema'}, 'jawnql-scorecard/1', 'scorecard schema');
	is($baseline_json->{'slice'}, '0', 'slice label recorded');
	is($baseline_json->{'gate'}{'status'}, 'pending', 'jawnql side is pending in slice 0');
	my $p = $baseline_json->{'profiles'}{'house'};
	is($p->{'sqlite'}{'status'}, 'ok', 'sqlite baseline measured');
	is($p->{'jawnql'}{'status'}, 'not_implemented', 'jawnql engine is not built yet');
	is($p->{'compare'}{'status'}, 'pending', 'compare gate is pending');
	is($baseline_json->{'correctness'}{'corpus'}{'status'}, 'pending',
		'corpus fixture status is pending until published');
	my @pending = grep { ($_->{'status'} // '') eq 'pending' } @{ $baseline_json->{'gate'}{'checks'} };
	ok(scalar(@pending) >= 1, 'gate checks carry the pending jawnql entry');
}

# --strict turns the pending jawnql side into a failure.
{
	my ($out, $exit) = run_cmd($^X, $scorecard,
		'--compare-sqlite', '--strict', '--only', 'house', '--db', "house=$db_path",
		'--fixtures', $queries_fixture, '--budgets', $budgets_fixture,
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
		my ($out, $exit) = run_cmd($^X, $scorecard,
			'--only', 'house', '--db', "house=$db_path",
			'--fixtures', $queries_fixture, '--budgets', $budgets_fixture,
			'--repeat', '1', '--writes', '5', '--slice', 'test-slice',
			'--record', '--doc', $doc_copy);
		is($exit, 0, "scorecard --record exits 0 (run $run)") or diag($out);
	}
	my $doc_text = slurp($doc_copy);
	my @rows = $doc_text =~ /^\| test-slice \|.*$/mg;
	is(scalar(@rows), 1, 'recorded slice row appears exactly once');
	like($rows[0], qr/sqlite baseline \(jawnql pending\)/, 'recorded row names the sqlite baseline');
	my ($markdown, $mexit) = run_cmd($^X, $scorecard,
		'--only', 'house', '--db', "house=$db_path",
		'--fixtures', $queries_fixture, '--budgets', $budgets_fixture,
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
	my ($out, $exit) = run_cmd($^X, $scorecard,
		'--compare-sqlite', '--jawnql-bin', $fake_pass, '--only', 'house',
		'--db', "house=$db_path", '--fixtures', $queries_fixture,
		'--budgets', $generous_file, '--repeat', '1', '--writes', '5',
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
	my ($out, $exit) = run_cmd($^X, $scorecard,
		'--compare-sqlite', '--jawnql-bin', $fake_fail, '--only', 'house',
		'--db', "house=$db_path", '--fixtures', $queries_fixture,
		'--budgets', $budgets_fixture, '--repeat', '1', '--writes', '5',
		'--slice', 'test-fail', '--json');
	is($exit, 1, 'compare exits 1 on a latency/storage regression');
	my $r = eval { JSON::PP->new->decode($out) };
	is($r->{'gate'}{'status'}, 'fail', 'gate fails on regression');
	my ($storage) = grep { $_->{'name'} eq 'storage_total_bytes' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	is($storage->{'status'}, 'fail', 'storage budget gate fails');
	my ($latency) = grep { $_->{'name'} eq 'query_latency' } @{ $r->{'profiles'}{'house'}{'compare'}{'gates'} };
	is($latency->{'status'}, 'fail', 'latency budget gate fails');
}

done_testing();
