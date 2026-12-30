# tests-for: scripts/jawnql_dualread.pl
use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use DBI;
use FindBin;

my $script = "$FindBin::Bin/../scripts/jawnql_dualread.pl";
ok(-f $script, 'jawnql_dualread.pl exists');

my $c = system($^X, '-c', $script);
is($c >> 8, 0, 'perl -c jawnql_dualread.pl');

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

done_testing();
