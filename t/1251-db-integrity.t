# tests-for: scripts/db_integrity.pl scripts/systemd/jawnos-db-integrity.service scripts/systemd/jawnos-db-integrity.timer
# covers:    The timed database integrity check: a healthy database answers ok
#            and exits 0; a damaged page or a mismatched index exits 1 with its
#            lines; the verdict is written to a report; the service runs the
#            script and the timer fires it every six hours.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
my $dir = tempdir(CLEANUP => 1);

sub run_check {
	my ($db, $report) = @_;
	my $out = "$dir/out.json";
	my $rc = system("$^X $root/scripts/db_integrity.pl --db '$db' --report '$report' --json > '$out' 2>/dev/null") >> 8;
	my $json = (-e $out && -s $out) ? eval { JSON::PP->new->decode(read_file($out)) } : undef;
	return ($rc, ref $json eq 'HASH' ? $json : {});
}

# --- a healthy database answers ok ------------------------------------------
my $healthy = "$dir/healthy.db";
{
	require DBI;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$healthy", '', '',
		{ RaiseError => 1, PrintError => 0 });
	$dbh->do('create table t(id integer primary key, a text)');
	$dbh->do('insert into t(a) values (?)', undef, 'x');
	$dbh->disconnect;
}
my $report = "$dir/report.json";
my ($rc, $json) = &run_check($healthy, $report);
is($rc, 0, 'a healthy database exits 0');
is($json->{'ok'}, 1, 'and reports ok');
is_deeply($json->{'lines'}, ['ok'], 'with the engine answer');
ok(-e $report, 'the verdict is written to the report');
my $banked = eval { JSON::PP->new->decode(read_file($report)) };
is(ref $banked eq 'HASH' ? $banked->{'ok'} : undef, 1, 'the report matches the check');

# --- a damaged page or index exits 1 with its lines ------------------------
my $tool = `command -v sqlite3 2>/dev/null`;
chomp $tool if defined $tool;
SKIP: {
	skip 'page-level corruption needs sqlite3', 3 unless defined $tool && length $tool;
	my $cpath = "$dir/corrupt.db";
	system($tool, $cpath,
		'create table t(id integer primary key, a text);'
		. 'create index i on t(a);'
		. 'with recursive c(x) as (select 1 union all select x+1 from c where x<500)'
		. ' insert into t(a) select \'name-\'||x from c;'
	);
	my $page = `$tool $cpath "select pageno from dbstat where name = 't' and pagetype = 'leaf' order by pageno limit 1"`;
	chomp $page;
	skip 'dbstat is not available', 3 unless $page =~ /^\d+$/;
	open(my $fh, '+<', $cpath) or die $!;
	binmode $fh;
	seek($fh, ($page - 1) * 4096 + 100, 0) or die $!;
	print {$fh} "\xff" x 300;
	close $fh;

	my ($crc, $cjson) = &run_check($cpath, "$dir/corrupt-report.json");
	is($crc, 1, 'a damaged database exits 1');
	is($cjson->{'ok'}, 0, 'and reports damage');
	ok(scalar @{ $cjson->{'lines'} || [] }, 'with the offending lines');
}

# --- the unit pair is wired ------------------------------------------------
my $service = read_file("$root/scripts/systemd/jawnos-db-integrity.service");
my $timer = read_file("$root/scripts/systemd/jawnos-db-integrity.timer");
like($service, qr{scripts/db_integrity\.pl}, 'the service runs the check');
like($timer, qr/OnCalendar=\*-\*-\* 00,06,12,18:00:00/, 'the timer runs every six hours');
like($timer, qr/Unit=jawnos-db-integrity\.service/, 'and fires the service');

done_testing();
