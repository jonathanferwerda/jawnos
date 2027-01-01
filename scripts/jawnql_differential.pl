#!/usr/bin/perl
# jawnql_differential.pl - the SQLite differential oracle for jawnql slice 0.
#
#   perl scripts/jawnql_differential.pl
#   perl scripts/jawnql_differential.pl --check
#   perl scripts/jawnql_differential.pl --write-golden
#   perl scripts/jawnql_differential.pl --coverage
#   perl scripts/jawnql_differential.pl --json
#   perl scripts/jawnql_differential.pl --engine jawnql --jawnql-cmd 'perl scripts/jawnql_cli_stub.pl'
#
# The oracle loads the real house schema (database/schema.sql) into SQLite and
# runs two suites:
#
#   schema   fixed introspection probes over the real schema (objects, table
#            and index lists, partial/expression indexes, FTS tables, pragma
#            table info, query plan)
#   dialect  every statement in t/fixtures/jawnql-dialect.sql, which exercises
#            the dialect features the SQL corpus finds in the house, including
#            JSON1, CTEs, upserts, FTS5, date functions and error parity
#
# Each result is canonicalised to column names plus rows of [typeof, value]
# cells and hashed. --write-golden records the SQLite baseline in
# t/fixtures/jawnql-differential.json; --check fails when a result or a fixture
# changed without the golden being regenerated. --coverage asserts every
# dialect feature in t/fixtures/jawnql-sql-corpus.json is tagged by at least
# one fixture statement, so the corpus cannot grow a feature the oracle cannot
# measure.
#
# Comparing a future jawnql engine: --engine jawnql --jawnql-cmd 'CMD' spawns
# CMD once per statement. CMD reads one JSON line {"sql":"..."} on stdin and
# writes one JSON line on stdout: {"columns":[...],"rows":[[[type,value],...]]}
# or {"error":"message"}. For each case the oracle compares the canonical
# columns/rows with the SQLite golden (errors compare as error parity, not
# message text) and exits 1 on any mismatch. A case whose fixture statement
# carries `-- @allow NAME` accepts a hash difference when the column names and
# row count still agree with the golden (see %ALLOWANCES): SQL leaves that
# ordering unspecified, so a jawnql result may legitimately differ.
#
# Fixture directives (only when a statement is not already open):
#   -- @case NAME, -- @error NAME, -- @feature a,b, -- @allow a,b
#   (@allow names: order_unspecified, order_ties, group_concat_order)
#
# Exit: 0 ok, 1 drift or mismatch, 2 bad arguments or a fixture/schema error.
use strict;
use warnings;
use utf8;

BEGIN { $ENV{'TZ'} = 'UTC' }

use FindBin;
use lib "$FindBin::Bin/../lib";
use Getopt::Long qw(GetOptionsFromArray);
use Cwd qw(abs_path);
use JSON::PP ();
use Digest::SHA qw(sha256_hex);
use DBI;
use IPC::Open2 qw(open2);
use Text::ParseWords qw(shellwords);

my $ROOT = abs_path("$FindBin::Bin/..");
my $SCHEMA_VERSION = 1;

my (%opt, $opt_help);
unless (GetOptionsFromArray(\@ARGV, \%opt,
	'root=s', 'schema=s', 'dialect=s', 'golden=s', 'corpus=s',
	'write-golden', 'check', 'coverage', 'json', 'engine=s', 'jawnql-cmd=s',
	'report:s', 'verbose', 'help|h',
)) {
	print STDERR "jawnql_differential: bad arguments (see --help)\n";
	exit 2;
}
$opt_help = delete $opt{'help'};
if ($opt_help) {
	print <<'USAGE';
usage: perl scripts/jawnql_differential.pl [OPTIONS]

  --check                 compare live SQLite results with the golden fixture
  --write-golden          record the SQLite baseline golden fixture
  --coverage              require every corpus feature to be tagged in the fixture
  --json                  print the computed golden JSON
  --report[=PATH]         write the jawnql-differential-report/1 summary to PATH (stdout without PATH)
  --engine sqlite|jawnql  engine for the dialect suite (default sqlite)
  --jawnql-cmd CMD        external jawnql engine adapter for --engine jawnql
  --root DIR              checkout root (default this checkout)
  --schema PATH           schema file (default database/schema.sql)
  --dialect PATH          dialect fixture (default t/fixtures/jawnql-dialect.sql)
  --golden PATH           golden file (default t/fixtures/jawnql-differential.json)
  --corpus PATH           corpus fixture (default t/fixtures/jawnql-sql-corpus.json)
  --verbose               print each case
  --help                  this text
USAGE
	exit 0;
}

my $root = abs_path($opt{'root'} // $ROOT);
my $schema_rel  = $opt{'schema'}  // 'database/schema.sql';
my $dialect_rel = $opt{'dialect'} // 't/fixtures/jawnql-dialect.sql';
my $golden_rel  = $opt{'golden'}  // 't/fixtures/jawnql-differential.json';
my $corpus_rel  = $opt{'corpus'}  // 't/fixtures/jawnql-sql-corpus.json';
my $engine      = $opt{'engine'}  // 'sqlite';
my $jawnql_cmd  = $opt{'jawnql-cmd'};
my $verbose     = $opt{'verbose'} ? 1 : 0;

if ($engine !~ /^(?:sqlite|jawnql)\z/) {
	print STDERR "jawnql_differential: --engine wants sqlite or jawnql\n";
	exit 2;
}
if ($engine eq 'jawnql' && !(defined $jawnql_cmd && length $jawnql_cmd)) {
	print STDERR "jawnql_differential: --engine jawnql needs --jawnql-cmd CMD (engine not built until slice 9)\n";
	exit 2;
}

sub slurp {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or die "jawnql_differential: $path: $!\n";
	my $data = do { local $/; <$fh> };
	close $fh;
	return defined $data ? $data : '';
}

# --- fixture parsing ---------------------------------------------------------

# Allowances a case declares with "-- @allow NAME": SQL leaves the answer
# unspecified here, so a jawnql result may differ from SQLite's hash and still
# be a valid answer. compare_jawnql accepts such a difference when the column
# names and the row count agree with the golden, the same acceptance
# scripts/jawnql_scorecard.pl applies to order_unspecified/order_ties; a column
# or row-count difference is still a mismatch.
#   order_unspecified   no ORDER BY, or LIMIT without ORDER BY
#   order_ties          rows tied on the ORDER BY keys
#   group_concat_order  group_concat member order follows the scan/index plan (job 00001198)
my %ALLOWANCES = map { $_ => 1 } qw(order_unspecified order_ties group_concat_order);

# Directives only count when a statement is not already open. The fixture keeps
# every statement on one line except multi-row INSERTs and CASE SELECTs, and a
# trigger stays open until its END;.
sub parse_fixture {
	my ($text) = @_;
	my @items;
	my @features;
	my @allowances;
	my ($mode, $name);
	my $buf = '';
	my $line_no = 0;
	for my $line (split /\n/, $text) {
		$line_no++;
		if ($buf eq '') {
			if ($line =~ /^\s*--\s*\@case\s+(\S+)\s*$/) { $mode = 'case'; $name = $1; next }
			if ($line =~ /^\s*--\s*\@error\s+(\S+)\s*$/) { $mode = 'error'; $name = $1; next }
			if ($line =~ /^\s*--\s*\@feature\s+(.+?)\s*$/) {
				push @features, grep { length } split /[,\s]+/, $1;
				next;
			}
			if ($line =~ /^\s*--\s*\@allow\s+(.+?)\s*$/) {
				my @names = grep { length } split /[,\s]+/, $1;
				my @bad = grep { !$ALLOWANCES{$_} } @names;
				die "jawnql_differential: unknown \@allow name(s) " . join(', ', @bad) . " near line $line_no\n" if @bad;
				push @allowances, @names;
				next;
			}
			next if $line =~ /^\s*--/;   # comment or @note
			next if $line =~ /^\s*$/;
		}
		$buf .= ($buf eq '' ? '' : "\n") . $line;
		my $trim = $line;
		$trim =~ s/\s+$//;
		next unless $trim =~ /;\s*$/;
		if ($buf =~ /^\s*create\s+(?:temp\s+)?trigger\b/i && $buf !~ /\bend\s*;\s*\z/i) {
			next;
		}
		my $sql = $buf;
		$sql =~ s/;\s*\z//;
		$sql =~ s/^\s+|\s+\z//g;
		push @items, {
			'kind'       => $mode // 'setup',
			'name'       => $name,
			'features'   => [@features],
			'allowances' => [@allowances],
			'sql'        => $sql,
			'line'       => $line_no,
		};
		$buf = '';
		@features = ();
		@allowances = ();
		($mode, $name) = (undef, undef);
	}
	die "jawnql_differential: unterminated statement in fixture near line $line_no\n" if $buf =~ /\S/;
	die "jawnql_differential: \@feature, \@allow or \@case without a following statement\n" if $mode || @features || @allowances;
	return \@items;
}

# --- result canonicalisation -------------------------------------------------

sub canon_value {
	my ($type, $v) = @_;
	return undef if !defined $type || $type eq 'null';
	return "$v" if $type eq 'integer';
	return sprintf('%.17g', $v) if $type eq 'real';
	return unpack('H*', "$v") if $type eq 'blob';
	return "$v";
}

sub infer_type {
	my ($v) = @_;
	return 'null' unless defined $v;
	return 'text' if $v =~ /\A[+-]?0\d/;
	return 'integer' if $v =~ /\A[+-]?(?:0|[1-9]\d*)\z/;
	return 'real' if $v =~ /\A[+-]?(?:\d+\.\d*|\.\d+|\d+)(?:[eE][+-]?\d+)?\z/;
	return 'text';
}

sub quote_ident {
	my ($name) = @_;
	$name =~ s/"/""/g;
	return '"' . $name . '"';
}

sub new_dbh {
	my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {
		RaiseError => 0, PrintError => 0, sqlite_unicode => 1, AutoCommit => 1,
	});
	die "jawnql_differential: cannot open in-memory SQLite: " . DBI->errstr . "\n" unless $dbh;
	$dbh->do('PRAGMA foreign_keys = OFF');
	return $dbh;
}

# Run one query and return {columns, rows: [[[type, value], ...], ...]} or
# {error => message}. Types come from SQLite's typeof() through a wrapper
# subquery so text "1" and integer 1 stay distinct; PRAGMA/EXPLAIN results
# cannot be wrapped and fall back to inferring the Perl scalar type.
sub run_query {
	my ($dbh, $sql) = @_;
	my $q = $sql;
	$q =~ s/;\s*\z//;
	$q =~ s/^\s+|\s+\z//g;
	my $sth = $dbh->prepare($q);
	return { 'error' => $dbh->errstr || 'prepare failed' } unless $sth;
	unless ($sth->execute) {
		my $err = $sth->errstr || $dbh->errstr || 'execute failed';
		return { 'error' => $err };
	}
	my @cols = @{ $sth->{NAME} || [] };
	my $n = scalar @cols;
	my @rows;
	my $wrapped;
	if ($n) {
		# SQLite has no FROM-alias column list, so refer to the subquery's
		# own output column names. They are unique in the fixture and probes;
		# duplicate names make the wrapper fail and fall back to inference.
		my @sel;
		for my $i (0 .. $n - 1) {
			my $q = quote_ident($cols[$i]);
			push @sel, "typeof($q) AS __t$i", "$q AS __v$i";
		}
		my $wrap = 'SELECT ' . join(', ', @sel) . ' FROM (' . $q . ') AS __w';
		my $w = $dbh->prepare($wrap);
		if ($w && $w->execute) {
			$wrapped = $w;
			while (my @r = $w->fetchrow_array) {
				my @cells;
				for my $i (0 .. $n - 1) {
					my ($t, $v) = ($r[$i * 2], $r[$i * 2 + 1]);
					push @cells, [$t, canon_value($t, $v)];
				}
				push @rows, \@cells;
			}
			$w->finish;
		}
	}
	if (!$wrapped) {
		# Re-run the raw statement: the failed wrapper prepare/execute may have
		# reset the statement handle's error state. PRAGMA/EXPLAIN cannot sit in
		# a subquery, so infer the type and keep the scalar text untouched.
		my $s2 = $dbh->prepare($q);
		if ($s2 && $s2->execute) {
			while (my $row = $s2->fetchrow_arrayref) {
				my @cells = map {
					my $t = infer_type($_);
					[$t, defined $_ ? "$_" : undef]
				} @$row;
				push @rows, \@cells;
			}
			$s2->finish;
		} elsif ($s2) {
			return { 'error' => $s2->errstr || $dbh->errstr || 'execute failed' };
		}
	}
	$sth->finish;
	return { 'columns' => \@cols, 'rows' => \@rows };
}

sub result_sha {
	my ($res) = @_;
	return sha256_hex(JSON::PP->new->canonical->utf8->encode([$res->{'columns'}, $res->{'rows'}]));
}

# --- schema loading and probes ----------------------------------------------

sub split_sql_script {
	my ($text) = @_;
	my @stmts = grep { /\S/ } split /;\s*(?:\n|\z)/, $text;
	return \@stmts;
}

my @SCHEMA_PROBES = (
	[ 'schema_objects',            q{SELECT type, count(*) AS n FROM sqlite_master GROUP BY type ORDER BY type} ],
	[ 'schema_tables',             q{SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name} ],
	[ 'schema_indexes',            q{SELECT name, tbl_name FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL ORDER BY name} ],
	[ 'schema_views',              q{SELECT name FROM sqlite_master WHERE type = 'view' ORDER BY name} ],
	[ 'schema_triggers',           q{SELECT name FROM sqlite_master WHERE type = 'trigger' ORDER BY name} ],
	[ 'schema_partial_indexes',    q{SELECT name FROM sqlite_master WHERE type = 'index' AND sql LIKE '% WHERE %' ORDER BY name} ],
	[ 'schema_expression_indexes', q{SELECT name FROM sqlite_master WHERE type = 'index' AND (sql LIKE '%cast(%' OR sql LIKE '%substr(%' OR sql LIKE '%lower(%') ORDER BY name} ],
	[ 'schema_fts_tables',         q{SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE '%_fts' ORDER BY name} ],
	[ 'schema_appointments_columns', q{SELECT name FROM pragma_table_info('appointments') ORDER BY cid} ],
	[ 'schema_appointments_indexes', q{SELECT name FROM pragma_index_list('appointments') ORDER BY name} ],
	[ 'schema_appointments_plan',  q{EXPLAIN QUERY PLAN SELECT uuid FROM appointments WHERE cast(timestamp as integer) > 0} ],
	[ 'schema_appointments_count', q{SELECT count(*) AS n FROM appointments} ],
);

# --- running the SQLite baseline ---------------------------------------------

sub run_sqlite {
	my ($schema_path, $dialect_path) = @_;
	my $schema_text = slurp($schema_path);
	my $dialect_text = slurp($dialect_path);
	my $schema_rel = $schema_path;
	my $dialect_rel = $dialect_path;
	$schema_rel  =~ s/^\Q$root\E\/?//;
	$dialect_rel =~ s/^\Q$root\E\/?//;

	my $dbh = new_dbh();
	my $schema_stmts = split_sql_script($schema_text);
	my ($ok, $bad) = (0, 0);
	my @bad_msgs;
	for my $stmt (@$schema_stmts) {
		$stmt =~ s/^\s+|\s+\z//g;
		next unless length $stmt;
		if (eval { $dbh->do($stmt); 1 }) { $ok++ }
		else {
			$bad++;
			push @bad_msgs, substr($stmt, 0, 100) . ' => ' . ($@ || $dbh->errstr || 'failed');
		}
	}
	die "jawnql_differential: schema load failed ($bad statements):\n  " . join("\n  ", @bad_msgs[0 .. ($#bad_msgs > 4 ? 4 : $#bad_msgs)]) . "\n"
		if $bad;

	my %probes;
	for my $p (@SCHEMA_PROBES) {
		my ($name, $sql) = @$p;
		my $res = run_query($dbh, $sql);
		die "jawnql_differential: schema probe $name failed: $res->{'error'}\n" if $res->{'error'};
		$probes{$name} = {
			'columns'   => $res->{'columns'},
			'row_count' => scalar @{ $res->{'rows'} },
			'rows'      => $res->{'rows'},
			'sha256'    => result_sha($res),
		};
	}
	$dbh->disconnect;

	# Dialect suite in a fresh in-memory database.
	my $dd = new_dbh();
	my $items = parse_fixture($dialect_text);
	my (%cases, %errors, %coverage);
	for my $it (@$items) {
		for my $f (@{ $it->{'features'} }) {
			push @{ $coverage{$f} }, ($it->{'name'} // ('setup@' . $it->{'line'}));
		}
		if ($it->{'kind'} eq 'setup') {
			my $okdo = eval { $dd->do($it->{'sql'}); 1 };
			die "jawnql_differential: setup failed at line $it->{'line'}: " . ($@ || $dd->errstr) . "\n  $it->{'sql'}\n"
				unless $okdo;
			next;
		}
		my $res = run_query($dd, $it->{'sql'});
		if ($it->{'kind'} eq 'case') {
			die "jawnql_differential: case $it->{'name'} failed: $res->{'error'}\n  $it->{'sql'}\n"
				if $res->{'error'};
			$cases{$it->{'name'}} = {
				'columns'   => $res->{'columns'},
				'row_count' => scalar @{ $res->{'rows'} },
				'rows'      => $res->{'rows'},
				'sha256'    => result_sha($res),
				'features'  => $it->{'features'},
				(@{ $it->{'allowances'} } ? ('allowances' => $it->{'allowances'}) : ()),
			};
			print "  case $it->{'name'}: " . scalar(@{ $res->{'rows'} }) . " rows\n" if $verbose;
		} else {
			die "jawnql_differential: error case $it->{'name'} unexpectedly succeeded\n" unless $res->{'error'};
			$errors{$it->{'name'}} = {
				'error'    => 1,
				'message'  => $res->{'error'},
				'features' => $it->{'features'},
			};
			print "  error $it->{'name'}: $res->{'error'}\n" if $verbose;
		}
	}
	$dd->disconnect();

	my $ver_db = new_dbh();
	my ($sqlite_version) = $ver_db->selectrow_array('SELECT sqlite_version()');
	$ver_db->disconnect;

	my %coverage_sorted;
	for my $f (sort keys %coverage) {
		my %seen;
		$coverage_sorted{$f} = [ sort grep { !$seen{$_}++ } @{ $coverage{$f} } ];
	}

	return {
		'schema'         => $SCHEMA_VERSION,
		'generator'      => 'scripts/jawnql_differential.pl',
		'sqlite_version' => $sqlite_version,
		'schema_file'    => $schema_rel,
		'schema_sha256'  => sha256_hex($schema_text),
		'schema_statements_ok' => $ok,
		'dialect_file'   => $dialect_rel,
		'dialect_sha256' => sha256_hex($dialect_text),
		'schema_probes'  => \%probes,
		'dialect'        => { 'cases' => \%cases, 'errors' => \%errors },
		'coverage'       => \%coverage_sorted,
	};
}

# --- jawnql engine adapter ---------------------------------------------------

sub emit_report {
	my ($report, $where) = @_;
	return unless defined $where;
	my $json = JSON::PP->new->utf8->canonical->pretty->encode($report);
	if (length $where) {
		open(my $fh, '>:raw', $where) or die "jawnql_differential: report $where: $!\n";
		print {$fh} $json;
		close $fh;
		return;
	}
	print $json;
}

sub sqlite_report {
	my ($current, $stored) = @_;
	my ($total, $passed) = (0, 0);
	my %detail;
	my $cases = $current->{'dialect'}{'cases'} || {};
	my $stored_cases = ref $stored eq 'HASH' && ref $stored->{'dialect'}{'cases'} eq 'HASH'
		? $stored->{'dialect'}{'cases'} : {};
	my $dialect_changed = !ref $stored eq 'HASH'
		|| (($stored->{'dialect_sha256'} // '') ne ($current->{'dialect_sha256'} // ''));
	for my $name (sort keys %$cases) {
		$total++;
		my $want = $stored_cases->{$name};
		if (ref $want eq 'HASH' && ($want->{'sha256'} // '') eq ($cases->{$name}{'sha256'} // '')) {
			$passed++;
			$detail{$name} = 'pass';
		} else {
			$detail{$name} = !ref $want eq 'HASH' ? 'no golden case' : 'result drift';
		}
	}
	my $errs = $current->{'dialect'}{'errors'} || {};
	my $stored_errs = ref $stored eq 'HASH' && ref $stored->{'dialect'}{'errors'} eq 'HASH'
		? $stored->{'dialect'}{'errors'} : {};
	for my $name (sort keys %$errs) {
		$total++;
		if (ref $stored_errs->{$name} eq 'HASH') {
			$passed++;
			$detail{"error:$name"} = 'pass';
		} else {
			$detail{"error:$name"} = 'no golden error case';
		}
	}
	my $probes = $current->{'schema_probes'} || {};
	my $stored_probes = ref $stored eq 'HASH' && ref $stored->{'schema_probes'} eq 'HASH'
		? $stored->{'schema_probes'} : {};
	my ($probes_total, $probes_passed) = (0, 0);
	for my $name (sort keys %$probes) {
		$probes_total++;
		my $want = $stored_probes->{$name};
		$probes_passed++ if ref $want eq 'HASH' && ($want->{'sha256'} // '') eq ($probes->{$name}{'sha256'} // '');
	}
	my $schema_matches = ref $stored eq 'HASH'
		&& ($stored->{'schema_sha256'} // '') eq ($current->{'schema_sha256'} // '');
	my $failed = $total - $passed;
	my $status = ($failed == 0 && $schema_matches && !$dialect_changed) ? 'pass' : 'fail';
	return {
		'schema'               => 'jawnql-differential-report/1',
		'engine'               => 'sqlite',
		'status'               => $status,
		'golden'               => (ref $stored eq 'HASH' ? JSON::PP::true : JSON::PP::false),
		'total'                => $total,
		'passed'               => $passed,
		'failed'               => $failed,
		'schema_matches'       => ($schema_matches ? JSON::PP::true : JSON::PP::false),
		'dialect_matches'      => ($dialect_changed ? JSON::PP::false : JSON::PP::true),
		'schema_probes_total'  => $probes_total,
		'schema_probes_passed' => $probes_passed,
		'cases'                => \%detail,
	};
}

sub run_jawnql {
	my ($cmd, $sql) = @_;
	my @args = shellwords($cmd);
	die "jawnql_differential: empty --jawnql-cmd\n" unless @args;
	my ($out, $in);
	my $pid = eval { open2($out, $in, @args) };
	die "jawnql_differential: cannot start $cmd: $@\n" unless $pid;
	print {$in} JSON::PP->new->utf8->canonical->encode({ 'sql' => $sql }) . "\n";
	close $in;
	my $line = <$out>;
	close $out;
	waitpid($pid, 0);
	return { 'error' => 'adapter produced no output (exit ' . ($? >> 8) . ')' } unless defined $line && length $line;
	my $res = eval { JSON::PP->new->utf8->decode($line) };
	return { 'error' => "adapter output is not JSON: $@" } unless ref $res eq 'HASH';
	if ($res->{'error'}) {
		return { 'error' => "$res->{'error'}" };
	}
	$res->{'columns'} = [] unless ref $res->{'columns'} eq 'ARRAY';
	$res->{'rows'} = [] unless ref $res->{'rows'} eq 'ARRAY';
	return $res;
}

sub accepted_allowance {
	my ($want, $got) = @_;
	my $allow = $want->{'allowances'};
	return undef unless ref $allow eq 'ARRAY' && @$allow;
	return undef unless scalar(@{ $got->{'rows'} || [] }) == (0 + ($want->{'row_count'} // -1));
	my $cols = $got->{'columns'} || [];
	my $want_cols = $want->{'columns'} || [];
	return undef unless scalar(@$cols) == scalar(@$want_cols);
	for my $i (0 .. $#$cols) {
		return undef unless "$cols->[$i]" eq "$want_cols->[$i]";
	}
	return $allow->[0];
}

sub compare_jawnql {
	my ($golden_path, $dialect_path, $cmd) = @_;
	my $golden = eval { JSON::PP->new->utf8->decode(slurp($golden_path)) };
	die "jawnql_differential: no readable golden $golden_path (run --write-golden first)\n"
		unless ref $golden eq 'HASH' && ref $golden->{'dialect'}{'cases'} eq 'HASH';
	my $items = parse_fixture(slurp($dialect_path));
	my (%seen_case, %seen_error, %detail, @mismatches, @setup_failures, @accepted);
	my ($total, $passed) = (0, 0);
	my $gcase = $golden->{'dialect'}{'cases'};
	my $gerr = $golden->{'dialect'}{'errors'} || {};
	for my $it (@$items) {
		my $res = run_jawnql($cmd, $it->{'sql'});
		if ($it->{'kind'} eq 'setup') {
			if ($res->{'error'}) {
				push @setup_failures, "setup\@$it->{'line'}: $res->{'error'}";
				$total++;
			}
			next;
		}
		my $name = $it->{'name'};
		$total++;
		if ($it->{'kind'} eq 'case') {
			$seen_case{$name} = 1;
			my $want = $gcase->{$name};
			unless ($want) {
				push @mismatches, "$name: no golden entry";
				$detail{$name} = 'no golden entry';
				next;
			}
			if ($res->{'error'}) {
				push @mismatches, "$name: jawnql errored: $res->{'error'}";
				$detail{$name} = 'errored';
				next;
			}
			my $got_sha = result_sha($res);
			if ($got_sha ne $want->{'sha256'}) {
				my $allow = accepted_allowance($want, $res);
				if (defined $allow) {
					$passed++;
					$detail{$name} = "accepted $allow";
					push @accepted, "$name($allow)";
					print "  case $name: accepted $allow\n" if $verbose;
					next;
				}
				push @mismatches, "$name: result hash differs (sqlite " . substr($want->{'sha256'}, 0, 12)
					. ", jawnql " . substr($got_sha, 0, 12) . ')';
				$detail{$name} = 'result differs';
			} else {
				$passed++;
				$detail{$name} = 'pass';
			}
			print "  case $name: " . ($detail{$name} eq 'pass' ? 'match' : $detail{$name}) . "\n" if $verbose;
		} else {
			$seen_error{$name} = 1;
			my $want = $gerr->{$name};
			unless ($want) {
				push @mismatches, "$name: no golden error entry";
				$detail{"error:$name"} = 'no golden entry';
				next;
			}
			if (!$res->{'error'}) {
				push @mismatches, "$name: expected an error like SQLite";
				$detail{"error:$name"} = 'expected error';
				next;
			}
			$passed++;
			$detail{"error:$name"} = 'pass';
			print "  error $name: match\n" if $verbose;
		}
	}
	for my $name (sort keys %$gcase) {
		next if $seen_case{$name};
		$total++;
		push @mismatches, "$name: missing from jawnql run";
		$detail{$name} = 'missing';
	}
	for my $name (sort keys %$gerr) {
		next if $seen_error{$name};
		$total++;
		push @mismatches, "$name: missing error parity from jawnql run";
		$detail{"error:$name"} = 'missing';
	}
	my $failed = $total - $passed;
	my $report = {
		'schema'         => 'jawnql-differential-report/1',
		'engine'         => 'jawnql',
		'status'         => $failed ? 'fail' : 'pass',
		'golden'         => $golden_path,
		'dialect'        => $dialect_path,
		'total'          => $total,
		'passed'         => $passed,
		'failed'         => $failed,
		'mismatches'     => \@mismatches,
		'setup_failures' => \@setup_failures,
		'accepted'       => \@accepted,
		'cases'          => \%detail,
	};
	if (@setup_failures) {
		print STDERR "jawnql_differential: jawnql setup failures:\n  " . join("\n  ", @setup_failures) . "\n";
	}
	if (@mismatches) {
		print STDERR "jawnql_differential: " . scalar(@mismatches) . " mismatches against SQLite golden:\n  "
			. join("\n  ", @mismatches[0 .. ($#mismatches > 19 ? 19 : $#mismatches)]) . "\n";
		return (1, $report);
	}
	print "jawnql_differential: jawnql matches SQLite golden on " . scalar(keys %{ $golden->{'dialect'}{'cases'} })
		. ' cases and ' . scalar(keys %{ $golden->{'dialect'}{'errors'} || {} }) . " error cases"
		. (@accepted ? ' (' . scalar(@accepted) . ' accepted by allowance: ' . join(', ', @accepted) . ')' : '') . "\n";
	return (0, $report);
}

# --- coverage ----------------------------------------------------------------

sub check_coverage {
	my ($corpus_path, $golden) = @_;
	unless (-e $corpus_path) {
		print STDERR "jawnql_differential: corpus fixture missing: $corpus_path\n";
		return (0, ['(no corpus fixture)'], []);
	}
	my $corpus = eval { JSON::PP->new->utf8->decode(slurp($corpus_path)) };
	unless (ref $corpus eq 'HASH' && ref $corpus->{'features'} eq 'ARRAY') {
		print STDERR "jawnql_differential: corpus fixture is not readable JSON\n";
		return (0, ['(bad corpus fixture)'], []);
	}
	my %cov = %{ $golden->{'coverage'} || {} };
	my @missing = grep { !$cov{$_} } @{ $corpus->{'features'} };
	my %known = map { $_ => 1 } @{ $corpus->{'features'} };
	my @extra = grep { !$known{$_} } keys %cov;
	return (scalar(@missing) == 0, \@missing, \@extra);
}

# --- main --------------------------------------------------------------------

sub rooted {
	my ($p) = @_;
	return $p =~ m{^/} ? $p : "$root/$p";
}

my $schema_path  = rooted($schema_rel);
my $dialect_path = rooted($dialect_rel);
my $golden_path  = rooted($golden_rel);
my $corpus_path  = rooted($corpus_rel);

if ($engine eq 'jawnql') {
	my ($rc, $report) = compare_jawnql($golden_path, $dialect_path, $jawnql_cmd);
	emit_report($report, $opt{'report'}) if defined $opt{'report'};
	exit $rc;
}

my $golden = run_sqlite($schema_path, $dialect_path);
my ($cov_ok, $missing, $extra) = check_coverage($corpus_path, $golden);

if (defined $opt{'report'}) {
	my $stored = -e $golden_path ? eval { JSON::PP->new->utf8->decode(slurp($golden_path)) } : undef;
	emit_report(sqlite_report($golden, $stored), $opt{'report'});
	if (!length($opt{'report'})) { exit 0 }
}

if ($opt{'coverage'}) {
	if ($cov_ok) {
		print "jawnql_differential: coverage ok - all " . scalar(keys %{ $golden->{'coverage'} })
			. " tagged features cover the corpus\n";
	} else {
		print STDERR "jawnql_differential: corpus features with no fixture case:\n  "
			. join("\n  ", @$missing) . "\n";
	}
	exit($cov_ok ? 0 : 1);
}

my $json = JSON::PP->new->utf8->canonical->pretty->encode($golden);

if ($opt{'json'}) {
	print $json;
	exit 0;
}

if ($opt{'write-golden'}) {
	open(my $fh, '>:raw', $golden_path) or die "jawnql_differential: $golden_path: $!\n";
	print {$fh} $json;
	close $fh;
	print "jawnql_differential: wrote $golden_rel ("
		. scalar(keys %{ $golden->{'dialect'}{'cases'} }) . ' cases, '
		. scalar(keys %{ $golden->{'dialect'}{'errors'} }) . ' error cases, '
		. scalar(keys %{ $golden->{'schema_probes'} }) . " schema probes)\n";
	exit 0;
}

if ($opt{'check'}) {
	my $why = '';
	my $have;
	if (!-e $golden_path) {
		$why = "missing golden $golden_rel";
	} else {
		$have = eval { JSON::PP->new->utf8->decode(slurp($golden_path)) };
		if (ref $have ne 'HASH') {
			$why = 'golden is not readable JSON';
		} elsif (($have->{'schema_sha256'} // '') ne $golden->{'schema_sha256'}) {
			$why = 'database/schema.sql changed since the golden was recorded';
		} elsif (($have->{'dialect_sha256'} // '') ne $golden->{'dialect_sha256'}) {
			$why = 'the dialect fixture changed since the golden was recorded';
		} else {
			my @drift;
			for my $name (sort keys %{ $golden->{'schema_probes'} }) {
				my $want = $have->{'schema_probes'}{$name};
				my $got = $golden->{'schema_probes'}{$name};
				if (ref $want ne 'HASH') { push @drift, "schema_probes/$name missing"; next }
				push @drift, "schema_probes/$name hash drifted"
					if ($want->{'sha256'} // '') ne $got->{'sha256'};
			}
			for my $name (sort keys %{ $golden->{'dialect'}{'cases'} }) {
				my $want = $have->{'dialect'}{'cases'}{$name};
				my $got = $golden->{'dialect'}{'cases'}{$name};
				if (ref $want ne 'HASH') { push @drift, "dialect/$name missing"; next }
				push @drift, "dialect/$name result drifted"
					if ($want->{'sha256'} // '') ne $got->{'sha256'};
				push @drift, "dialect/$name allowances drifted"
					if join(',', @{ $want->{'allowances'} || [] }) ne join(',', @{ $got->{'allowances'} || [] });
			}
			for my $name (sort keys %{ $golden->{'dialect'}{'errors'} }) {
				my $want = $have->{'dialect'}{'errors'}{$name};
				push @drift, "dialect/error/$name missing" unless ref $want eq 'HASH';
			}
			if (@drift) {
				$why = scalar(@drift) . " drifted result(s): " . join(', ', @drift[0 .. ($#drift > 9 ? 9 : $#drift)]);
			}
		}
	}
	if (!$why && !$cov_ok) {
		$why = 'corpus features not covered by the fixture: ' . join(', ', @$missing);
	}
	if ($why) {
		print STDERR "jawnql_differential: FAIL - $why\n";
		print STDERR "run: perl scripts/jawnql_differential.pl --write-golden\n";
		exit 1;
	}
	print "jawnql_differential: ok - SQLite baseline matches $golden_rel ("
		. scalar(keys %{ $golden->{'dialect'}{'cases'} }) . ' cases, '
		. scalar(keys %{ $golden->{'dialect'}{'errors'} }) . ' error cases, '
		. scalar(keys %{ $golden->{'schema_probes'} }) . " schema probes)\n";
	exit 0;
}

# default summary
print "jawnql_differential: SQLite " . ($golden->{'sqlite_version'} // '?') . "\n";
print "  schema: " . $golden->{'schema_statements_ok'} . " statements loaded; "
	. scalar(keys %{ $golden->{'schema_probes'} }) . " probes\n";
print "  dialect: " . scalar(keys %{ $golden->{'dialect'}{'cases'} }) . " cases, "
	. scalar(keys %{ $golden->{'dialect'}{'errors'} }) . " error cases\n";
print "  coverage: " . ($cov_ok ? 'ok' : 'missing ' . join(', ', @$missing)) . "\n";
print "  untagged fixture features: " . join(', ', @$extra) . "\n" if @$extra;
exit($cov_ok ? 0 : 1);
