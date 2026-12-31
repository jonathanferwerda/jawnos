#!/usr/bin/perl
# jawnql_dualread_adapter.pl - the live jawnql adapter for the slice 10 shadow
# dual-read (job 00000890; docs/jawnql.md "Shadow dual-read ...").
#
# Reads one JSON line {"sql":"..."} on stdin and writes one JSON line on stdout,
# the wire scripts/jawnql_dualread.pl and scripts/jawnql_differential.pl speak:
#   {"columns":[...],"rows":[[[type,value],...],...]}   engine returned rows
#   {"error":"..."}                                     query/engine error
#   {"pending":1,"code":"...","blocker":"..."}          live leg blocked
#
# Where the landed engine supports the read path this adapter uses it:
#   jawnql bench --db COPY --queries FIXTURE --profile single --repeat 1 \
#         --writes 0 --json
# runs the SQL through jawnql-sql-parser -> jawnql-planner lowering ->
# jawnql-exec over the SQLite copy's typed rows (engine/crates/jawnql-bench
# src/bench.rs). That CLI exposes per-query status, row count and result digest
# only (no typed rows), and the row-returning dispatch is pending: jawnql-bench
# emits digests, jawnql-service IrQuery/DurableHandler::ir_query returns
# SVC_UNSUPPORTED, no jawnql-cli query command exists and the JawnOS::DB backend
# seam is unwired. So:
#   * an engine "ok" query with `--rows` support and exported `result_rows` is
#     answered with the typed cell rows (columns derived from the SELECT list),
#     so dualread compares real rows;
#   * otherwise an engine "ok" query is answered pending ROW_EXPORT_PENDING with
#     its row count/digest and engine version;
#   * an engine "pending" query is answered pending with its UNSUPPORTED_* code
#     and reason (the per-query blocker);
#   * an engine "error" query is answered {"error":...};
#   * no engine binary, no bench subcommand, or no --jawnql-db copy is answered
#     pending ENGINE_UNAVAILABLE / ENGINE_QUERY_PATH_PENDING / NO_JAWNQL_COPY.
# The adapter never writes the copy: jawnql bench reads a SQLite copy and the
# single-query fixture is a temp file removed on exit.
#
#   perl scripts/jawnql_dualread_adapter.pl --jawnql-db COPY [--jawnql-bin PATH]
#   echo '{"sql":"SELECT count(*) FROM settings"}' | perl scripts/jawnql_dualread_adapter.pl --jawnql-db COPY
#   perl scripts/jawnql_dualread.pl --live --jawnql-db COPY --json --report R
use strict;
use warnings;
use utf8;

binmode STDIN,  ':encoding(UTF-8)';
binmode STDOUT, ':encoding(UTF-8)';
binmode STDERR, ':encoding(UTF-8)';

use File::Basename qw(dirname);
use File::Spec;
use File::Temp qw(tempfile);
use Getopt::Long qw(GetOptionsFromArray);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);

my $ROOT = File::Spec->rel2abs(
	File::Spec->catdir(dirname(File::Spec->rel2abs(__FILE__)), '..')
);
my $json = JSON::PP->new->canonical->allow_nonref;

my %opt;
my $ok = GetOptionsFromArray(\@ARGV, \%opt,
	'jawnql-db=s', 'db=s', 'jawnql-bin=s', 'help|h');

sub usage {
	print <<'USAGE';
usage: perl scripts/jawnql_dualread_adapter.pl [OPTIONS]

  --jawnql-db PATH   SQLite copy (or jawnql store path) for the engine read path
  --db PATH          alias for --jawnql-db
  --jawnql-bin PATH  jawnql engine binary (default JAWNQL_BIN / staged perl/jawnql/jawnql)
  -h, --help         this text

Reads one {"sql":"..."} JSON line on stdin and writes one JSON line: typed
rows, an error, or a structured pending blocker for the live dual-read leg.
USAGE
}

unless ($ok) {
	print STDERR "jawnql_dualread_adapter: bad arguments (see --help)\n";
	exit 2;
}
if ($opt{help}) {
	usage();
	exit 0;
}

my $db_path = $opt{'jawnql-db'} // $opt{'db'};

sub run_capture {
	my (@cmd) = @_;
	my ($in, $out, $err);
	$err = gensym;
	my $pid = eval { open3($in, $out, $err, @cmd) };
	return (undef, "cannot start @cmd: $@", -1) unless $pid;
	close $in if $in;
	my $stdout = do { local $/; <$out> };
	my $stderr = do { local $/; <$err> };
	close $out if $out;
	close $err if $err;
	waitpid $pid, 0;
	my $exit = $? >> 8;
	return ($stdout // '', $stderr // '', $exit);
}

sub resolve_engine_bin {
	my ($given) = @_;
	return $given if defined $given && length $given;
	for my $name (qw(JAWNQL_BIN JAWNQL)) {
		my $v = $ENV{$name};
		return $v if defined $v && length $v;
	}
	my @cand;
	if (defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'}) {
		unshift @cand, "$ENV{'CARGO_TARGET_DIR'}/release/jawnql", "$ENV{'CARGO_TARGET_DIR'}/debug/jawnql";
	}
	push @cand,
		"$ROOT/perl/jawnql/jawnql",
		"$ROOT/engine/target/release/jawnql",
		"$ROOT/engine/target/debug/jawnql";
	for my $c (@cand) {
		return $c if -f $c && -x $c;
	}
	for my $dir (split /:/, ($ENV{'PATH'} // '')) {
		next unless length $dir;
		my $p = "$dir/jawnql";
		return $p if -f $p && -x $p;
	}
	return undef;
}

my $engine_bin = resolve_engine_bin($opt{'jawnql-bin'});
my ($probe_done, $engine_info);

sub engine_info {
	return $engine_info if $probe_done;
	$probe_done = 1;
	my %info = (
		bin        => $engine_bin,
		available  => 0,
		version    => undef,
		query_path => 'none',
		rows_export => 0,
		error      => undef,
	);
	if (!defined $engine_bin || !-f $engine_bin || !-x $engine_bin) {
		$info{error} = defined $engine_bin
			? "jawnql binary not executable: $engine_bin"
			: 'no jawnql binary found (set --jawnql-bin or JAWNQL_BIN, or stage perl/jawnql/jawnql)';
		$engine_info = \%info;
		return $engine_info;
	}
	my ($vout, $verr, $vcode) = run_capture($engine_bin, '--version');
	my $vline = (split /\n/, ($vout // ''))[0] // '';
	$vline =~ s/\s+$//;
	$info{available} = 1;
	$info{version} = ($vline =~ /([0-9][0-9A-Za-z._-]*)\s*$/) ? $1 : $vline;
	my ($bout, $berr, $bcode) = run_capture($engine_bin, 'bench', '--help');
	if ($bcode == 0 && (($bout // '') =~ /--queries/ || ($bout // '') =~ /jawnql bench/)) {
		$info{query_path} = 'bench';
		$info{rows_export} = (($bout // '') =~ /--rows/) ? 1 : 0;
	}
	$engine_info = \%info;
	return $engine_info;
}

sub pending {
	my ($code, $why, $extra) = @_;
	my %resp = (
		pending => 1,
		code    => $code,
		error   => $why,
		blocker => $why,
		engine  => engine_info(),
	);
	%resp = (%resp, %$extra) if ref $extra eq 'HASH';
	return \%resp;
}

# Typed cell rebuilding for exported rows, matching scripts/jawnql_dualread.pl
# and the SQLite DBI scalar stringification.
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

sub _split_top_level {
	my ($text, $sep) = @_;
	my (@parts, $cur, $depth, $quote);
	($cur, $depth, $quote) = ('', 0, 0);
	my $i = 0;
	my $len = length $text;
	while ($i < $len) {
		my $ch = substr($text, $i, 1);
		if ($quote) {
			$cur .= $ch;
			if ($ch eq "'") {
				if (substr($text, $i + 1, 1) eq "'") { $cur .= "'"; $i += 2; next }
				$quote = 0;
			}
			$i++;
			next;
		}
		if ($ch eq "'") { $quote = 1; $cur .= $ch; $i++; next }
		if ($ch eq '(') { $depth++; $cur .= $ch; $i++; next }
		if ($ch eq ')') { $depth-- if $depth > 0; $cur .= $ch; $i++; next }
		if ($depth == 0 && $ch eq $sep) { push @parts, $cur; $cur = ''; $i++; next }
		$cur .= $ch;
		$i++;
	}
	push @parts, $cur;
	return @parts;
}

sub _top_level_from_pos {
	my ($rest) = @_;
	my ($depth, $quote) = (0, 0);
	my $i = 0;
	my $len = length $rest;
	while ($i < $len) {
		my $ch = substr($rest, $i, 1);
		if ($quote) {
			if ($ch eq "'") {
				if (substr($rest, $i + 1, 1) eq "'") { $i += 2; next }
				$quote = 0;
			}
			$i++;
			next;
		}
		if ($ch eq "'") { $quote = 1; $i++; next }
		if ($ch eq '(') { $depth++; $i++; next }
		if ($ch eq ')') { $depth-- if $depth > 0; $i++; next }
		if ($depth == 0 && uc(substr($rest, $i, 4)) eq 'FROM'
			&& ($i == 0 || substr($rest, $i - 1, 1) =~ /\s/)
			&& ($i + 4 >= $len || substr($rest, $i + 4, 1) =~ /\s/)) {
			return $i;
		}
		$i++;
	}
	return undef;
}

# SQLite names an output column by its expression text (or its AS alias); a
# plain column keeps its own name. Returns undef for shapes this does not
# resolve (a * projection, an empty list).
sub select_list_columns {
	my ($sql) = @_;
	return undef unless defined $sql;
	my $flat = $sql;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	return undef unless $flat =~ /^SELECT\s+(.*)$/is;
	my $rest = $1;
	my $pos = _top_level_from_pos($rest);
	return undef unless defined $pos;
	my $list = substr($rest, 0, $pos);
	$list =~ s/\s+$//;
	my @cols;
	for my $expr (_split_top_level($list, ',')) {
		$expr =~ s/^\s+|\s+$//g;
		return undef if $expr eq '' || $expr eq '*';
		if ($expr =~ /^(.*?)\s+AS\s+([A-Za-z_][A-Za-z0-9_]*)$/is) {
			push @cols, $2;
			next;
		}
		if ($expr =~ /^(?:[A-Za-z_][A-Za-z0-9_]*\.)?([A-Za-z_][A-Za-z0-9_]*)$/) {
			push @cols, $1;
			next;
		}
		push @cols, $expr;
	}
	return \@cols;
}

sub run_live_sql {
	my ($sql) = @_;
	my $info = engine_info();
	if (!$info->{available}) {
		return pending('ENGINE_UNAVAILABLE', $info->{error} // 'jawnql engine binary unavailable');
	}
	if (($info->{query_path} // 'none') ne 'bench') {
		return pending('ENGINE_QUERY_PATH_PENDING',
			"jawnql $info->{version} has no SQL query path in this build (bench subcommand absent; row-returning read dispatch pending)");
	}
	if (!defined $db_path || !length $db_path) {
		return pending('NO_JAWNQL_COPY', 'no --jawnql-db copy given for the jawnql engine read path');
	}

	my ($fh, $fixture) = tempfile('jawnql-dualread-adapter-XXXXXX', SUFFIX => '.json', UNLINK => 1);
	my $doc = {
		schema   => 'jawnql-dualread-adapter/1',
		profiles => { single => { queries => [ { name => 'q1', kind => 'query', sql => $sql } ] } },
	};
	print {$fh} $json->encode($doc);
	close $fh;

	my @bench_args = ($engine_bin, 'bench',
		'--db', $db_path, '--queries', $fixture, '--profile', 'single',
		'--repeat', '1', '--writes', '0');
	push @bench_args, '--rows' if $info->{rows_export};
	push @bench_args, '--json';
	my ($out, $err, $exit) = run_capture(@bench_args);
	if ($exit != 0) {
		my $detail = ($err // '') . ($out // '');
		$detail =~ s/\s+/ /g;
		$detail =~ s/^\s+|\s+$//g;
		my $why = 'jawnql bench failed' . (length $detail ? ": $detail" : '');
		return pending('ENGINE_BENCH_FAILED', $why, { exit => $exit });
	}
	my $report = eval { $json->decode($out) };
	if (ref $report ne 'HASH') {
		return pending('ENGINE_BENCH_INVALID', 'jawnql bench returned invalid JSON');
	}
	my $q = (ref $report->{'queries'} eq 'HASH') ? $report->{'queries'}{'q1'} : undef;
	if (ref $q ne 'HASH') {
		return pending('ENGINE_NO_RESULT', 'jawnql bench reported no query result');
	}
	my %env = (
		engine_path    => $report->{'engine_path'},
		engine_version => $report->{'engine_version'},
	);
	my $status = $q->{'status'} // 'unknown';
	if ($status eq 'ok') {
		my $rows = $q->{'rows'};
		my $sha  = $q->{'result_sha256'};
		# --rows: the engine exported the executed rows (plain JSON values);
		# rebuild the typed cell wire so dualread compares real rows.
		if (ref $q->{'result_rows'} eq 'ARRAY') {
			my $cols = select_list_columns($sql);
			if ($cols) {
				my @typed = map { [ map { canon_cell($_) } @$_ ] } @{ $q->{'result_rows'} };
				return { columns => $cols, rows => \@typed, %env };
			}
		}
		my $why = 'jawnql engine bench ran the query through parser->planner->exec over the SQLite copy'
			. (defined $rows ? " (rows=$rows" : ' (')
			. (defined $sha ? ", result_sha256=$sha)" : ')')
			. ' but the row-returning read dispatch is pending: jawnql bench emits only row count/digest, jawnql-service IrQuery returns SVC_UNSUPPORTED and the JawnOS::DB backend seam is unwired';
		return pending('ROW_EXPORT_PENDING', $why, {
			%env,
			(defined $rows ? (rows => $rows) : ()),
			(defined $sha ? (result_sha256 => $sha) : ()),
		});
	}
	if ($status eq 'pending') {
		my $code = $q->{'pending_code'} // 'UNSUPPORTED_QUERY_IR';
		my $why  = $q->{'pending_reason'} // "jawnql engine query shape pending ($code)";
		return pending($code, $why, \%env);
	}
	if ($status eq 'error') {
		my $code = $q->{'error_code'};
		my $msg  = $q->{'error'} // 'jawnql engine query error';
		$msg = "$code: $msg" if defined $code && length $code && $msg !~ /\Q$code\E/;
		return { error => $msg, engine => $info, %env };
	}
	if ($status eq 'skipped_missing_table') {
		my $why = 'jawnql engine skipped the query: missing table ' . ($q->{'missing_table'} // 'unknown');
		return pending('MISSING_TABLE', $why, \%env);
	}
	return pending('ENGINE_UNKNOWN_STATUS', "jawnql engine reported unknown status '$status'", \%env);
}

my $line = <STDIN>;
unless (defined $line && $line =~ /\S/) {
	print $json->encode({ error => 'adapter received no JSON request line' }), "\n";
	exit 0;
}
my $req = eval { $json->decode($line) };
unless (ref $req eq 'HASH' && defined $req->{'sql'} && length $req->{'sql'}) {
	print $json->encode({ error => 'adapter expected {"sql":"..."}' }), "\n";
	exit 0;
}

my $resp = eval { run_live_sql($req->{'sql'}) };
if ($@) {
	my $err = "$@";
	$err =~ s/\s+$//;
	$resp = { error => "adapter error: $err" };
}
print $json->encode($resp), "\n";
exit 0;
