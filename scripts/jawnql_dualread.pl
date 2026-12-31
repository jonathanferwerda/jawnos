#!/usr/bin/perl
# jawnql_dualread.pl - shadow dual-read comparison for jawnql slice 10.
# tests-for: scripts/jawnql_dualread.pl
#
#   perl scripts/jawnql_dualread.pl --sqlite-db database/jawnos.db \
#       --queries t/fixtures/jawnql-dualread-queries.sql --json
#   perl scripts/jawnql_dualread.pl --sqlite-db copy.db \
#       --engine jawnql --jawnql-cmd 'perl scripts/some_jawnql_adapter.pl' \
#       --report /tmp/dualread.json
#   perl scripts/jawnql_dualread.pl --sqlite-db copy.db --live \
#       --queries t/fixtures/jawnql-dualread-queries.sql --json --report /tmp/dualread.json
#   perl scripts/jawnql_dualread.pl --sqlite-db copy.db --rollback-drill --json
#
# --rollback-drill (slice 10, job 00000957) exercises the tested rollback on a
# COPY of the source: a marker row written through the default SQLite engine
# must read back (a) with the jawnql opt-in requested but the daemon
# unreachable (house_connection falls back to SQLite) and (b) with the opt-in
# off. The source database is never written.
#
# Slice 10 keeps SQLite as the source of truth while the jawnql engine and the
# database_engine=jawnql read dispatch land. The same read workload runs against
# the SQLite copy and, when an engine adapter is enabled, the jawnql side; both
# are canonicalised to column names plus [typeof, value] cells, hashed, and
# reported per query as match / mismatch / error. This is the live-read shadow
# companion to the fixed golden oracle in scripts/jawnql_differential.pl and
# speaks the same one-JSON-line adapter wire:
#   stdin  {"sql":"..."}
#   stdout {"columns":[...],"rows":[[[type,value],...],...]}  or {"error":"..."}
#
# Gating: before the engine row importer + JawnOS::DB adapter / read dispatch
# exist, the jawnql leg is reported skipped/pending rather than failing, so the
# SQLite baseline and report stay green. --require-jawnql turns that pending
# state into a hard failure for a future cutover CI gate.
#
# Exit: 0 baseline ok and jawnql matched or pending; 1 query error / jawnql
#       mismatch / jawnql error / required-pending; 2 usage or db/fixture error.
# Slice 10 disjoint shadow tool; writes neither store.
use strict;
use warnings;
use utf8;

binmode STDOUT, ':encoding(UTF-8)';
binmode STDERR, ':encoding(UTF-8)';

use FindBin;
use lib "$FindBin::Bin/../lib";

use Getopt::Long qw(GetOptionsFromArray);
use JSON::PP ();
use Digest::SHA qw(sha256_hex);
use DBI;
use IPC::Open2 qw(open2);
use Text::ParseWords qw(shellwords);

my %opt;
my $ok = GetOptionsFromArray(\@ARGV, \%opt,
	'sqlite-db=s', 'schema=s', 'queries=s',
	'engine=s', 'jawnql-cmd=s', 'require-jawnql',
	'live', 'jawnql-db=s', 'jawnql-bin=s', 'jawnql-adapter=s',
	'rollback-drill', 'jawnql-socket=s', 'json', 'report=s', 'verbose', 'help|h',
);

sub usage {
	print <<'USAGE';
usage: perl scripts/jawnql_dualread.pl [OPTIONS]

  --sqlite-db PATH    SQLite database copy to read (default database/jawnos.db)
  --schema PATH       schema.sql to load into a fresh/empty db (fixtures)
  --queries FILE      read workload, ;-separated SELECT statements (default: SELECT 1)
  --engine NAME       sqlite (default) or jawnql to enable the engine leg
  --jawnql-cmd CMD    external jawnql adapter for --engine jawnql (JSON stdin/stdout)
  --live              enable the jawnql leg through scripts/jawnql_dualread_adapter.pl
                      against --jawnql-db (default the --sqlite-db copy)
  --jawnql-db PATH    SQLite copy/store the live jawnql adapter reads (implies --live)
  --jawnql-bin PATH   jawnql engine binary for the live adapter (default JAWNQL_BIN/staged)
  --jawnql-adapter PATH  live adapter script (default scripts/jawnql_dualread_adapter.pl)
  --require-jawnql    fail if the jawnql leg is pending/unavailable (future cutover gate)
  --rollback-drill      tested rollback on a COPY: opt-in-on fallback and opt-in-off
                      both serve the marker row from SQLite, source untouched
  --jawnql-socket PATH  jawnql daemon socket for the rollback drill opt-in step
                      (default /nonexistent/jawnqld.sock: the unreachable-daemon case)
  --json              print the report object as JSON
  --report PATH       also write the JSON report to PATH
  --verbose           print each query/status
  -h, --help          this text

Exit 0 = baseline ok and jawnql matched or pending; 1 = mismatch/error/required-pending;
2 = usage or db/fixture error. Slice 10 disjoint shadow tool; writes neither store.
USAGE
}

unless ($ok) {
	print STDERR "jawnql_dualread: bad arguments (see --help)\n";
	exit 2;
}
if ($opt{help}) {
	usage();
	exit 0;
}

my $db_path    = $opt{'sqlite-db'} // 'database/jawnos.db';
my $schema     = $opt{'schema'};
my $queries_f  = $opt{'queries'};
my $engine     = lc($opt{'engine'} // 'sqlite');
my $jawnql_cmd = $opt{'jawnql-cmd'};
my $require_jq = $opt{'require-jawnql'} ? 1 : 0;
my $as_json    = $opt{'json'} ? 1 : 0;
my $verbose    = $opt{'verbose'} ? 1 : 0;
my $json = JSON::PP->new->canonical->utf8;

my $live       = ($opt{'live'} || (defined $opt{'jawnql-db'} && length $opt{'jawnql-db'})) ? 1 : 0;
my $jq_db      = $opt{'jawnql-db'};
my $jq_bin     = $opt{'jawnql-bin'};
my $jq_adapter = $opt{'jawnql-adapter'} // "$FindBin::Bin/jawnql_dualread_adapter.pl";
$engine = 'jawnql' if $live;

sub shell_quote {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

if ($live && !(defined $jawnql_cmd && length $jawnql_cmd)) {
	my $copy = (defined $jq_db && length $jq_db) ? $jq_db : $db_path;
	$jq_db = $copy;
	my @cmd = ($^X, $jq_adapter, '--jawnql-db', $copy);
	push @cmd, '--jawnql-bin', $jq_bin if defined $jq_bin && length $jq_bin;
	$jawnql_cmd = join(' ', map { shell_quote($_) } @cmd);
}

sub infer_type {
	my ($v) = @_;
	return 'null' unless defined $v;
	return 'integer' if $v =~ /^-?\d+$/;
	return 'real'    if $v =~ /^-?\d+\.\d+$/;
	return 'text';
}

sub canon_cell {
	my ($v) = @_;
	return [ infer_type($v), $v ];
}

sub result_sha {
	my ($res) = @_;
	return sha256_hex($json->encode([ $res->{columns}, $res->{rows} ]));
}

# Bench-style digest (scripts/jawnql_bench.pl rows_digest / engine
# jawnql-bench rows_digest): canonical JSON (ascii escaped) of the raw rows,
# sha256. The engine bench reports this digest for a query even while the
# typed row export is pending, so dualread compares it against the SQLite
# rows of the same query and reports digest parity separately from the
# typed-row comparison.
sub bench_rows_digest {
	my ($rows) = @_;
	my $row_count = ref $rows eq 'ARRAY' ? scalar @$rows : 0;
	my $text;
	{
		local $SIG{__WARN__} = sub { };
		$text = eval { JSON::PP->new->canonical->allow_nonref->ascii->encode($rows) };
	}
	if (!defined $text) {
		my @parts;
		for my $row (@$rows) {
			push @parts, join("\x1f", map { defined $_ ? "V:" . $_ : "U" } @$row);
		}
		$text = join("\x1e", @parts);
	}
	return ($row_count, sha256_hex($text));
}

sub split_queries {
	my ($text) = @_;
	my @out;
	# Strip whole-line comments before splitting on `;`, so a comment that names a
	# semicolon (like the house workload header) cannot become a fake statement.
	my $clean = join("\n", grep { !/^\s*--/ } split /\n/, $text);
	for my $chunk (split /;/, $clean) {
		my @lines;
		for my $line (split /\n/, $chunk) {
			push @lines, $line;
		}
		my $sql = join("\n", @lines);
		$sql =~ s/^\s+|\s+$//g;
		push @out, $sql if length $sql;
	}
	return @out;
}

sub load_queries {
	my ($path) = @_;
	return ('SELECT 1 AS ok') unless defined $path && length $path;
	open my $fh, '<:encoding(UTF-8)', $path or die "cannot read queries $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	my @q = split_queries($text);
	die "no read statements found in $path\n" unless @q;
	return @q;
}

sub connect_sqlite {
	my ($path, $schema_path) = @_;
	my $fresh = (!-e $path) || (!-s $path);
	my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
		RaiseError => 0, PrintError => 0, AutoCommit => 1,
	});
	die "cannot open SQLite db '$path': $DBI::errstr\n" unless $dbh;
	if (defined $schema_path && length $schema_path && $fresh) {
		open my $sfh, '<:encoding(UTF-8)', $schema_path or die "cannot read schema $schema_path: $!";
		local $/;
		my $ddl = <$sfh>;
		close $sfh;
		$dbh->do($ddl) or die "schema load failed: " . $dbh->errstr . "\n";
	}
	return $dbh;
}

sub run_sqlite_query {
	my ($dbh, $sql) = @_;
	my $sth = $dbh->prepare($sql);
	unless ($sth) {
		return { error => $dbh->errstr // 'prepare failed' };
	}
	unless ($sth->execute) {
		my $err = $sth->errstr // 'execute failed';
		$sth->finish;
		return { error => $err };
	}
	my $cols = $sth->{NAME} || [];
	my $rows = [];
	my @raw;
	while (my $r = $sth->fetchrow_arrayref) {
		push @raw, [ @$r ];
		push @$rows, [ map { canon_cell($_) } @$r ];
	}
	if ($sth->err) {
		my $err = $sth->errstr;
		$sth->finish;
		return { error => $err };
	}
	$sth->finish;
	my ($bench_rows, $bench_sha) = bench_rows_digest(\@raw);
	return {
		columns => [ @$cols ], rows => $rows,
		bench_rows => $bench_rows, bench_sha256 => $bench_sha,
	};
}

# Spawn the jawnql adapter once per query (same wire as jawnql_differential.pl).
sub run_jawnql {
	my ($cmd, $sql) = @_;
	my @args = shellwords($cmd);
	return { error => 'empty --jawnql-cmd' } unless @args;
	my ($out, $in);
	my $pid = eval { open2($out, $in, @args) };
	return { error => "cannot start jawnql adapter: $@" } unless $pid;
	my $res = eval {
		print {$in} $json->encode({ sql => $sql }), "\n";
		close $in;
		local $/ = "\n";
		my $line = <$out>;
		close $out;
		waitpid $pid, 0;
		return { error => 'adapter returned no response' } unless defined $line && length $line;
		my $decoded = eval { $json->decode($line) };
		return { error => "bad adapter JSON: $@" } unless $decoded && ref $decoded eq 'HASH';
		return $decoded; # {columns,rows} or {error}
	};
	if ($@) {
		waitpid $pid, 0;
		return { error => "jawnql adapter error: $@" };
	}
	return $res;
}

sub first_diff {
	my ($a, $b) = @_;
	my $ar = $a->{rows} || [];
	my $br = $b->{rows} || [];
	return 'row count ' . scalar(@$ar) . ' vs ' . scalar(@$br) if @$ar != @$br;
	for my $r (0 .. $#$ar) {
		my $ra = $ar->[$r] || [];
		my $rb = $br->[$r] || [];
		for my $c (0 .. $#$ra) {
			my $x = $ra->[$c]; my $y = $rb->[$c];
			my $tx = ref $x ? join('|', @$x) : defined $x ? $x : 'null';
			my $ty = ref $y ? join('|', @$y) : defined $y ? $y : 'null';
			return "row $r col $c: sqlite=[$tx] jawnql=[$ty]" if $tx ne $ty;
		}
	}
	return 'canonical hash differs';
}

sub run_rollback_drill {
	my (%a) = @_;
	my $source = $a{source};
	die "rollback drill source $source is missing\n" unless defined $source && -e $source;
	require File::Temp;
	require File::Copy;
	require JawnOS::DB;
	my $dir = File::Temp::tempdir(CLEANUP => 1);
	my $copy = "$dir/rollback-drill.db";
	File::Copy::copy($source, $copy) or die "cannot copy $source to $copy: $!\n";
	my $marker = 'rollback-drill-' . $$;
	my @steps;
	my $step = sub {
		my ($name, $engine, $wanted) = @_;
		push @steps, { step => $name, engine => $engine, ok => ($engine eq $wanted ? 1 : 0) };
	};
	my $base = JawnOS::DB->new(dbfile => $copy);
	$base->query('CREATE TABLE IF NOT EXISTS dualread_drill (marker TEXT)');
	$base->insert('dualread_drill', { marker => $marker });
	$step->('baseline_sqlite', $base->engine, 'sqlite');
	my $seen = $base->query('SELECT marker FROM dualread_drill WHERE marker = ?', $marker)->hash;
	$steps[-1]{ok} = 0 unless $seen && ($seen->{marker} // '') eq $marker;
	my $optin = JawnOS::DB->house_connection(
		dbfile => $copy, engine => 'jawnql',
		jawnql_socket => $a{socket} // '/nonexistent/jawnqld.sock');
	$step->('optin_jawnql_daemon_unreachable_fallback', $optin->engine, 'sqlite');
	$seen = $optin->query('SELECT marker FROM dualread_drill WHERE marker = ?', $marker)->hash;
	$steps[-1]{ok} = 0 unless $seen && ($seen->{marker} // '') eq $marker;
	my $off = JawnOS::DB->new(dbfile => $copy);
	$step->('optin_off_sqlite_serves', $off->engine, 'sqlite');
	$seen = $off->query('SELECT marker FROM dualread_drill WHERE marker = ?', $marker)->hash;
	$steps[-1]{ok} = 0 unless $seen && ($seen->{marker} // '') eq $marker;
	my $intact = (grep { $_->{ok} } @steps) == @steps ? 1 : 0;
	return {
		tool => 'jawnql_dualread', schema_version => 1, drill => 'rollback',
		generated_at => time(), source_db => $source, copy_db => $copy,
		marker => $marker, steps => \@steps,
		data_intact => ($intact ? \1 : \0),
	};
}

if ($opt{'rollback-drill'}) {
	my $report = eval { run_rollback_drill(source => $db_path, socket => $opt{'jawnql-socket'}) };
	if ($@) { print STDERR "jawnql_dualread: rollback drill: $@"; exit 2; }
	my $text = $json->encode($report);
	if (defined $opt{report} && length $opt{report}) {
		open my $rfh, '>:encoding(UTF-8)', $opt{report} or die "cannot write report $opt{report}: $!";
		print {$rfh} $text, "\n";
		close $rfh;
	}
	if ($as_json) { print $text, "\n"; }
	else {
		print "jawnql rollback drill: " . ($report->{data_intact} ? 'data intact' : 'FAILED')
			. " (" . join(', ', map { "$_->{step}=$_->{engine}" } @{ $report->{steps} }) . ")\n";
	}
	exit($report->{data_intact} ? 0 : 1);
}

my @queries = eval { load_queries($queries_f) };
if ($@) {
	print STDERR "jawnql_dualread: $@";
	exit 2;
}

my $dbh = eval { connect_sqlite($db_path, $schema) };
if ($@) {
	print STDERR "jawnql_dualread: $@";
	exit 2;
}

my $jawnql_enabled = ($engine eq 'jawnql' && defined $jawnql_cmd && length $jawnql_cmd) ? 1 : 0;
my $pending_reason;
if ($engine ne 'jawnql') {
	$pending_reason = "engine=$engine (database_engine=jawnql read dispatch not enabled; slice 10 remainder)";
} elsif (!$jawnql_enabled) {
	$pending_reason = 'engine=jawnql but no --jawnql-cmd/--live adapter (JawnOS::DB/read path pending)';
}

my ($sqlite_ok, $sqlite_errors, $jq_ran, $jq_match, $jq_mismatch, $jq_errors, $jq_skipped, $jq_pending, $digest_match, $digest_mismatch) = (0) x 10;
my (@results, @blockers);
my %blocker_seen;

for my $i (0 .. $#queries) {
	my $sql = $queries[$i];
	my $rec = { id => $i + 1, sql => $sql, status => 'ok' };
	my $lite = run_sqlite_query($dbh, $sql);
	if (exists $lite->{error}) {
		$sqlite_errors++;
		$rec->{status} = 'sqlite_error';
		$rec->{error}  = $lite->{error};
		push @results, $rec;
		print STDERR "jawnql_dualread: sqlite query $i error: $lite->{error}\n" if $verbose;
		next;
	}
	$sqlite_ok++;
	$rec->{sqlite_sha} = result_sha($lite);
	$rec->{sqlite_rows} = scalar @{ $lite->{rows} };
	$rec->{sqlite_bench_sha256} = $lite->{bench_sha256};

	if ($jawnql_enabled) {
		$jq_ran++;
		my $jq = run_jawnql($jawnql_cmd, $sql);
		if ($jq->{pending}) {
			# Live leg reached the jawnql engine but this query is blocked (an
			# unsupported shape or the pending row-returning read dispatch): record
			# the per-query status and blocker instead of calling it drift.
			$jq_pending++;
			$rec->{status} = 'jawnql_pending';
			$rec->{pending_code} = $jq->{code} // 'PENDING';
			$rec->{blocker} = $jq->{blocker} // $jq->{error} // 'jawnql leg blocked';
			$rec->{jawnql_error} = $jq->{error} if defined $jq->{error};
			$rec->{rows} = $jq->{rows} if defined $jq->{rows};
			$rec->{result_sha256} = $jq->{result_sha256} if defined $jq->{result_sha256};
			# The engine bench reports row count + bench-style digest even while
			# the typed row export is pending; compare it with the same digest of
			# the SQLite rows to record whether the two engines agreed on the
			# result (independent of, and never replacing, the pending status).
			if (defined $jq->{result_sha256} && defined $lite->{bench_sha256}) {
				my $rows_ok = defined $jq->{rows} ? ($jq->{rows} == $lite->{bench_rows} ? 1 : 0) : 1;
				my $parity = ($rows_ok && $jq->{result_sha256} eq $lite->{bench_sha256}) ? 'match' : 'mismatch';
				$rec->{digest_parity} = $parity;
				$digest_match++ if $parity eq 'match';
				$digest_mismatch++ if $parity eq 'mismatch';
			}
			$rec->{engine_version} = $jq->{engine_version} if defined $jq->{engine_version};
			$rec->{engine_path} = $jq->{engine_path} if defined $jq->{engine_path};
			my $key = $rec->{pending_code} . '|' . $rec->{blocker};
			push @blockers, { query => $rec->{id}, code => $rec->{pending_code}, message => $rec->{blocker} }
				unless $blocker_seen{$key}++;
		} elsif (exists $jq->{error}) {
			# SQLite succeeded, so an engine/adapter error is a reported mismatch, not parity.
			$jq_errors++;
			$rec->{status} = 'jawnql_error';
			$rec->{jawnql_error} = $jq->{error};
			$rec->{jawnql_sha} = undef;
		} else {
			my $jq_sha = result_sha($jq);
			$rec->{jawnql_sha} = $jq_sha;
			if ($jq_sha eq $rec->{sqlite_sha}) {
				$jq_match++;
				$rec->{status} = 'match';
			} else {
				$jq_mismatch++;
				$rec->{status} = 'mismatch';
				$rec->{first_diff} = first_diff($lite, $jq);
			}
		}
	} else {
		$jq_skipped++;
		$rec->{status} = 'jawnql_pending';
		$rec->{reason} = $pending_reason;
	}
	push @results, $rec;
}

$dbh->disconnect;

my $leg_status = $jawnql_enabled ? 'ran' : ($require_jq ? 'required_unavailable' : 'skipped');
my $report = {
	tool => 'jawnql_dualread',
	schema_version => 1,
	generated_at => time(),
	sqlite_db => $db_path,
	engine => $engine,
	opt_in => ($jawnql_enabled ? \1 : \0),
	jawnql_leg => $leg_status,
	pending_reason => $pending_reason,
	summary => {
		queries => scalar(@queries),
		sqlite_ok => $sqlite_ok,
		sqlite_errors => $sqlite_errors,
		jawnql_ran => $jq_ran,
		matched => $jq_match,
		mismatched => $jq_mismatch,
		jawnql_errors => $jq_errors,
		jawnql_skipped => $jq_skipped,
		jawnql_pending => $jq_pending,
		digest_matched => $digest_match,
		digest_mismatched => $digest_mismatch,
	},
	blockers => \@blockers,
	results => \@results,
};

my $json_text = $json->encode($report);
if (defined $opt{report} && length $opt{report}) {
	open my $rfh, '>:encoding(UTF-8)', $opt{report} or die "cannot write report $opt{report}: $!";
	print {$rfh} $json_text, "\n";
	close $rfh;
}

unless ($as_json) {
	print "jawnql dual-read: $sqlite_ok sqlite ok, $sqlite_errors errors; ";
	if ($jawnql_enabled) {
		print "jawnql $jq_match match / $jq_mismatch mismatch / $jq_errors error / $jq_pending pending across $jq_ran"
			. " ($digest_match digest match / $digest_mismatch digest mismatch)\n";
	} else {
		print "jawnql leg $leg_status ($jq_skipped pending) - $pending_reason\n";
	}
	for my $rec (@results) {
		next if $rec->{status} eq 'ok' || $rec->{status} eq 'match';
		if ($rec->{status} eq 'jawnql_pending') {
			print "  [$rec->{id}] jawnql_pending ($rec->{pending_code}): " . ($rec->{blocker} // '') . "\n";
			next;
		}
		print "  [$rec->{id}] $rec->{status}: " . ($rec->{first_diff} || $rec->{error} || $rec->{jawnql_error} || '') . "\n";
		print "  [$rec->{id}] digest parity mismatch: engine $rec->{result_sha256} vs sqlite $rec->{sqlite_bench_sha256}\n"
			if ($rec->{digest_parity} // '') eq 'mismatch';
	}
} else {
	print $json_text, "\n";
}

my $drift = ($sqlite_errors || $jq_mismatch || $jq_errors || $digest_mismatch) ? 1 : 0;
if ($require_jq && !$jawnql_enabled) {
	print STDERR "jawnql_dualread: --require-jawnql but the jawnql leg is unavailable: $pending_reason\n";
	$drift = 1;
} elsif ($require_jq && ($jq_pending || $jq_skipped)) {
	print STDERR "jawnql_dualread: --require-jawnql but $jq_pending pending / $jq_skipped skipped jawnql query/queries are blocked\n";
	$drift = 1;
}
exit($drift ? 1 : 0);
