#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/PowerLog.pm lib/JawnOS/Domain/Loader.pm t/fixtures/jawnql-power-bucket-scorecard.json scripts/jawnql_bench.pl scripts/jawnql_scorecard.pl docs/jawnql-scorecard.md docs/jawnql.md
# covers:    PowerLog's adapter-facing typed power_bucket rows and a synthetic
#            cold-profile/scorecard fixture for job 00000714. The fixture uses
#            temporary databases and a doc copy; live registry enablement stays
#            with JawnOS::DB/jawnqld under 00000957/00000954.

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
require "$root/lib/JawnOS/Domain/PowerLog.pm";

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
	return (defined $out ? $out : '', $? >> 8);
}

my $typed = subs::power_log_typed_bucket({
	device => 'SIG_TEST', bucket_start => '1799971200000', bucket_end => '1799972100000',
	samples => '2', battery_avg => '49.5', latency_ms => '12', latency_n => '2',
	plan_seconds => '{"balanced":900}', server_time => '1799972100000', ost => '1799972100000',
});
is($typed->{'bucket_start'}, 1_799_971_200_000, 'bucket_start becomes an epoch-ms integer');
is($typed->{'bucket_end'}, 1_799_972_100_000, 'bucket_end becomes an epoch-ms integer');
is($typed->{'samples'}, 2, 'samples becomes an integer');
is($typed->{'battery_avg'}, 49.5, 'battery_avg becomes a real');
is($typed->{'latency_ms'}, 12, 'latency_ms becomes a duration-ms integer');
is($typed->{'latency_n'}, 2, 'latency_n becomes an integer');
is($typed->{'plan_seconds'}, '{"balanced":900}', 'JSON text is preserved');
is($typed->{'device'}, 'SIG_TEST', 'text columns are preserved');

my $work = tempdir('jawnql-power-cold-fixture-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $db_path = "$work/power_bucket.db";
my $dbh = DBI->connect("dbi:SQLite:dbname=$db_path", '', '',
	{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
$dbh->do(q{CREATE TABLE power_bucket (
	uuid TEXT UNIQUE, device TEXT, device_name TEXT, kind TEXT, version TEXT, tier TEXT,
	bucket_start INTEGER, bucket_end INTEGER, samples INTEGER, battery_avg REAL,
	plan_seconds TEXT, latency_ms INTEGER, latency_n INTEGER, server_time INTEGER, ost INTEGER
)});

my $ins;
for my $i ( 0 .. 1199 ) {
	my $start = 1_799_971_200_000 + int($i / 4) * 900_000;
	my $bucket = {
		uuid => "fixture-$i", device => 'SIG_TEST', device_name => 'test-host',
		kind => 'machine', version => '0.1.9999', tier => '15m',
		bucket_start => "$start", bucket_end => $start + 900_000,
		samples => ($i % 4) + 1, battery_avg => 75.5,
		plan_seconds => '{"balanced":900}', latency_ms => 12, latency_n => 2,
		server_time => $start + 900_000, ost => $start + 900_000,
	};
	my $row = subs::power_log_typed_bucket($bucket);
	my @cols = sort keys %{$row};
	$ins ||= $dbh->prepare('INSERT INTO power_bucket (' . join(',', @cols) . ') VALUES ('
		. join(',', ('?') x scalar(@cols)) . ')');
	$ins->execute(@{$row}{@cols});
}
my $types = $dbh->selectrow_hashref(
	'SELECT typeof(bucket_start) AS bucket_start, typeof(battery_avg) AS battery_avg, '
	. 'typeof(samples) AS samples, typeof(plan_seconds) AS plan_seconds FROM power_bucket LIMIT 1'
);
is($types->{'bucket_start'}, 'integer', 'typed bucket_start is stored as INTEGER');
is($types->{'battery_avg'}, 'real', 'typed battery_avg is stored as REAL');
is($types->{'samples'}, 'integer', 'typed samples is stored as INTEGER');
is($types->{'plan_seconds'}, 'text', 'JSON text keeps its SQLite storage class');
$dbh->disconnect;

my ($cold_out, $cold_exit) = run_cmd($^X, "$root/scripts/jawnql_bench.pl",
	'--db', $db_path, '--cold-profile', '--cold-collections', 'power_bucket',
	'--cold-rows', '1200', '--json');
is($cold_exit, 0, 'cold profile measures the synthetic power_bucket fixture') or diag($cold_out);
my $cold = eval { JSON::PP->new->decode($cold_out) };
is(ref $cold eq 'HASH' ? $cold->{'schema'} : undef, 'jawnql-cold-profile/1', 'cold profile schema');
is(ref $cold eq 'HASH' ? $cold->{'collections'}{'power_bucket'}{'rows'} : undef, 1200,
	'cold profile reads every fixture row');
ok(ref $cold eq 'HASH' && $cold->{'collections'}{'power_bucket'}{'cold_over_plain'} < 0.875,
	'the synthetic collection meets the compression floor');
is(ref $cold eq 'HASH' ? $cold->{'collections'}{'power_bucket'}{'recommendation'} : undef,
	'enable_candidate', 'the measured fixture is an enable candidate');

my $doc_copy = "$work/scorecard.md";
spew($doc_copy, slurp("$root/docs/jawnql-scorecard.md"));
my ($score_out, $score_exit) = run_cmd($^X, "$root/scripts/jawnql_scorecard.pl",
	'--root', $root, '--only', 'house', '--db', "house=$db_path",
	'--fixtures', "$root/t/fixtures/jawnql-power-bucket-scorecard.json",
	'--budgets', "$root/t/fixtures/jawnql-scorecard-budgets.json",
	'--corpus', "$work/missing-corpus.json", '--differential-json', "$work/missing-differential.json",
	'--repeat', '1', '--writes', '5', '--slice', '8b-power-bucket-fixture',
	'--record', '--doc', $doc_copy);
is($score_exit, 0, 'scorecard records the synthetic fixture row') or diag($score_out);
my $doc = slurp($doc_copy);
my @rows = $doc =~ /^\| 8b-power-bucket-fixture \|.*$/mg;
is(scalar(@rows), 1, 'the fixture slice row appears exactly once');
like($rows[0], qr/sqlite baseline \(jawnql pending\)/, 'the fixture row keeps jawnql pending');

done_testing();
