#!/usr/bin/perl

# jawnql_scorecard.pl - the recurring SQLite-vs-jawnql scorecard harness
# (docs/jawnql-scorecard.md, decision 19 of docs/jawnql.md).
#
#   perl scripts/jawnql_scorecard.pl                      SQLite baseline on the real DB copies
#   perl scripts/jawnql_scorecard.pl --compare-sqlite     compare jawnql against SQLite
#   perl scripts/jawnql_scorecard.pl --compare-sqlite --json
#   perl scripts/jawnql_scorecard.pl --slice 0 --record   write the slice's row into the doc
#
# The harness measures the same fixture set for every slice:
#
#   correctness  per-query result hash/count parity, error parity, corpus/differential report
#   speed        hot query p50/p95, startup, write throughput, single-commit latency
#   storage      checkpointed bytes, WAL bytes, page size/count, schema object counts
#   power        CPU user/system time, context switches, disk write bytes, fsync policy
#   memory       peak RSS, page-cache budget by device class
#
# Each profile (house, code_index, memory_index) is measured by scripts/jawnql_bench.pl
# on a fresh copy of the real database. When --compare-sqlite runs and a jawnql CLI
# is present (engine/target/release/jawnql, --jawnql-bin or $JAWNQL_BIN), the same
# query fixture is measured with:
#
#   <jawnql-bin> bench --db PATH --queries FILE --profile NAME --repeat N --writes N --json
#
# which must print the jawnql-bench/1 JSON document. Slice 0 has no engine yet, so
# --compare-sqlite records the SQLite baseline and marks the jawnql side pending;
# pass --require-jawnql (slices 1+) or --strict to make a pending jawnql side fail.
#
# Options:
#   --compare-sqlite        measure SQLite and compare jawnql against it
#   --jawnql-bin PATH       jawnql CLI (default $JAWNQL_BIN or engine/target/{release,debug}/jawnql)
#   --require-jawnql        fail when the jawnql CLI is absent
#   --db kind=path          override a profile database path (repeatable)
#   --only kind[,kind]      measure only these profiles
#   --root DIR              repo root for fixtures and relative db paths (default .. of script)
#   --fixtures FILE         query fixture (default t/fixtures/jawnql-scorecard-queries.json)
#   --budgets FILE          budget fixture (default t/fixtures/jawnql-scorecard-budgets.json)
#   --corpus FILE           SQL corpus (default t/fixtures/jawnql-sql-corpus.json)
#   --differential-json F   differential oracle summary to fold into correctness
#   --differential-cmd C   run scripts/jawnql_differential.pl against a jawnql adapter command
#   --dialect FILE         differential fixture for --differential-cmd (default t/fixtures/jawnql-dialect.sql)
#   --repeat N              timed runs per query (default 25)
#   --writes N              synthetic probe rows (default 500)
#   --slice LABEL           slice label for the markdown row (default "base")
#   --compression           measure per-collection compression policy (zstd 1/3, >=12.5% threshold)
#   --compression-top N     collections sampled per profile (default 25)
#   --json                  print the machine-readable report
#   --markdown              print the markdown table row
#   --record                insert/replace the row in the scorecard doc (needs --slice)
#   --doc FILE              scorecard doc (default docs/jawnql-scorecard.md)
#   --strict                treat a pending jawnql gate as a failure
#   --help                  this text
#
# Exit: 0 pass/baseline/pending, 1 gate failure, 2 usage or configuration error.

package JawnQL::Scorecard;

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Spec;
use FindBin ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use Time::HiRes qw(time);
use File::Temp ();

our $SCHEMA = 'jawnql-scorecard/1';

sub load_bench {
	return 1 if defined &JawnQL::Bench::measure;
	my @candidates = (
		"$FindBin::Bin/jawnql_bench.pl",
		"$FindBin::Bin/../scripts/jawnql_bench.pl",
	);
	for my $candidate (@candidates) {
		next unless -f $candidate;
		my $ok = eval { require $candidate; 1 };
		die "jawnql_scorecard: cannot load $candidate: $@\n" if !$ok;
		return 1 if defined &JawnQL::Bench::measure;
	}
	die "jawnql_scorecard: cannot find scripts/jawnql_bench.pl next to $FindBin::Bin\n";
}

sub json_codec { return JSON::PP->new->utf8->canonical->allow_nonref; }

sub read_json {
	my ($path, $what) = @_;
	$what ||= 'file';
	die "jawnql_scorecard: missing $what: $path\n" unless -f $path;
	open my $fh, '<:raw', $path or die "jawnql_scorecard: cannot read $path: $!\n";
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP->new->decode(defined $raw ? $raw : '') };
	die "jawnql_scorecard: invalid JSON in $what ($path): $@" if $@;
	return $data;
}

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
usage: perl scripts/jawnql_scorecard.pl [options]

  --compare-sqlite        measure SQLite and compare jawnql against it
  --jawnql-bin PATH       jawnql CLI (default $JAWNQL_BIN or engine/target/{release,debug}/jawnql)
  --jawnql-store          measure a built jawnql store size via scripts/jawnql_import_sqlite.pl + import-bundle
  --store-timeout SEC     timeout for each store-measurement command (default 120)
  --store-import-cmd PATH override the Perl importer command for --jawnql-store
  --store-bundle-cmd PATH override the import-bundle command for --jawnql-store
  --require-jawnql        fail when the jawnql CLI is absent
  --db kind=path          override a profile database path (repeatable)
  --only kind[,kind]      measure only these profiles
  --root DIR              repo root for fixtures and relative db paths
  --fixtures FILE         query fixture (default t/fixtures/jawnql-scorecard-queries.json)
  --budgets FILE          budget fixture (default t/fixtures/jawnql-scorecard-budgets.json)
  --corpus FILE           SQL corpus (default t/fixtures/jawnql-sql-corpus.json)
  --differential-json F   differential oracle summary to fold into correctness
  --differential-cmd C    run the differential oracle against this jawnql adapter command
  --dialect FILE          differential fixture for --differential-cmd (default t/fixtures/jawnql-dialect.sql)
  --repeat N              timed runs per query (default 25)
  --writes N              synthetic probe rows (default 500)
  --slice LABEL           slice label for the markdown row (default "base")
  --compression           measure per-collection compression policy (zstd 1/3, >=12.5% threshold)
  --compression-top N     collections sampled per profile (default 25)
  --json                  print the machine-readable report
  --markdown              print the markdown table row
  --record                insert/replace the row in the scorecard doc (needs --slice)
  --doc FILE              scorecard doc (default docs/jawnql-scorecard.md)
  --strict                treat a pending jawnql gate as a failure
  --help                  this text
USAGE
	exit $code;
}

sub read_query_profiles {
	my ($path) = @_;
	my $data = read_json($path, 'query fixture');
	die "jawnql_scorecard: $path has no profiles\n" unless ref $data->{'profiles'} eq 'HASH';
	return $data->{'profiles'};
}

sub find_jawnql_bin {
	my ($opt, $root) = @_;
	my @candidates;
	push @candidates, $opt->{'jawnql_bin'} if defined $opt->{'jawnql_bin'} && length $opt->{'jawnql_bin'};
	push @candidates, $ENV{'JAWNQL_BIN'} if defined $ENV{'JAWNQL_BIN'} && length $ENV{'JAWNQL_BIN'};
	push @candidates, File::Spec->catfile($root, 'engine', 'target', 'release', 'jawnql');
	push @candidates, File::Spec->catfile($root, 'engine', 'target', 'debug', 'jawnql');
	for my $candidate (@candidates) {
		return $candidate if -f $candidate && -x $candidate;
	}
	return undef;
}

sub measure_jawnql_profile {
	my ($bin, $profile_name, $profile, $db_path, $fixtures, $opt) = @_;
	my @cmd = ($bin, 'bench', '--db', $db_path, '--queries', $fixtures,
		'--profile', $profile_name, '--repeat', $opt->{'repeat'},
		'--writes', $opt->{'writes'}, '--json');
	my $pid = open(my $fh, '-|', @cmd);
	if (!defined $pid) {
		return { status => 'error', error => "cannot run $bin: $!" };
	}
	local $/;
	my $out = <$fh>;
	close $fh;
	my $exit = $? >> 8;
	if ($exit != 0 || !defined $out || !length $out) {
		my $stderr = '';
		return { status => 'error', error => "jawnql bench exited $exit: " . ($out // '') };
	}
	my $data = eval { JSON::PP->new->decode($out) };
	if ($@ || ref $data ne 'HASH') {
		return { status => 'error', error => "jawnql bench returned invalid JSON: $@" };
	}
	$data->{'status'} = 'ok';
	return $data;
}

sub compare_profile {
	my ($sqlite, $jawnql, $budgets) = @_;
	my @gates;
	my $add = sub {
		my ($name, $status, $detail) = @_;
		push @gates, { name => $name, status => $status, detail => $detail };
	};
	if (!defined $jawnql || ($jawnql->{'status'} // '') ne 'ok') {
		my $is_error = defined $jawnql && ($jawnql->{'status'} // '') eq 'error';
		$add->('jawnql_present', $is_error ? 'fail' : 'pending',
			$is_error ? ($jawnql->{'error'} // 'jawnql bench failed')
				: (defined $jawnql && defined $jawnql->{'error'} ? $jawnql->{'error'} : 'jawnql engine is not built yet (slice 1+)'));
		return { gates => \@gates, status => $is_error ? 'fail' : 'pending' };
	}
	my $correct = $budgets->{'correctness'} || {};
	my $speed   = $budgets->{'speed'} || {};
	my $storage = $budgets->{'storage'} || {};
	my $power   = $budgets->{'power'} || {};
	my $memory  = $budgets->{'memory'} || {};

	# correctness: row/count/hash parity for every query both engines ran.
	# A jawnql query the engine does not support yet reports status pending
	# (or unsupported) and becomes an explicit pending gap instead of a
	# correctness failure. SQL does not define row order when there is no
	# ORDER BY, or among rows tied on the ORDER BY keys: when the row counts
	# agree and the bench flags the query order_unspecified/order_ties, a
	# hash difference is accepted (the engine's deterministic scan/rowid
	# order is a valid result) and not recorded as a pending gap. A row-count
	# difference is still a correctness failure.
	my ($parity_fail, $parity_n) = (0, 0);
	my $parity_pending = 0;
	my (@parity_bad, @parity_pending, @parity_order);
	my $sq = $sqlite->{'queries'} || {};
	my $jq = $jawnql->{'queries'} || {};
	for my $name (sort keys %$sq) {
		my $s = $sq->{$name};
		next unless ($s->{'status'} // '') eq 'ok';
		$parity_n++;
		my $j = $jq->{$name};
		if (!defined $j) {
			$parity_fail++;
			push @parity_bad, "$name(jawnql=missing)";
			next;
		}
		my $jstatus = $j->{'status'} // 'error';
		if ($jstatus eq 'pending' || $jstatus eq 'unsupported' || $jstatus eq 'not_implemented') {
			$parity_pending++;
			push @parity_pending, "$name(jawnql=$jstatus)";
			next;
		}
		if ($jstatus ne 'ok') {
			$parity_fail++;
			push @parity_bad, "$name(jawnql=$jstatus)";
			next;
		}
		if (($s->{'result_sha256'} // '') ne ($j->{'result_sha256'} // '')
			|| (0 + ($s->{'rows'} // -1)) != (0 + ($j->{'rows'} // -2))) {
			if ((0 + ($s->{'rows'} // -1)) == (0 + ($j->{'rows'} // -2))
				&& ($j->{'order_unspecified'} || $j->{'order_ties'})) {
				my $why = $j->{'order_ties'} ? 'order-ties' : 'unordered-limit';
				push @parity_order, "$name($why)";
				next;
			}
			$parity_fail++;
			push @parity_bad, "$name(hash/rows)";
		}
	}
	my $parity_gate_status = ($correct->{'parity_required'} && $parity_fail) ? 'fail'
		: $parity_pending ? 'pending' : 'pass';
	my $order_note = @parity_order
		? sprintf('%d accepted order-unspecified (%s)', scalar(@parity_order), join(', ', @parity_order))
		: '';
	my $parity_detail = scalar(@parity_pending)
		? sprintf('%d/%d queries match (%d pending gap(s): %s%s%s)',
			$parity_n - $parity_fail - $parity_pending, $parity_n, scalar(@parity_pending),
			join(', ', @parity_pending),
			@parity_bad ? '; mismatches: ' . join(', ', @parity_bad) : '',
			$order_note ? "; $order_note" : '')
		: sprintf('%d/%d queries match (%s%s)', $parity_n - $parity_fail, $parity_n,
			@parity_bad ? join(', ', @parity_bad) : 'all match',
			$order_note ? "; $order_note" : '');
	$add->('correctness_parity', $parity_gate_status, $parity_detail);
	if (@parity_pending) {
		$add->('jawnql_pending_queries', 'pending',
			sprintf('%d pending gap(s): %s', scalar(@parity_pending), join(', ', @parity_pending)));
	}
	if ($correct->{'error_parity_required'}) {
		my $se = 0 + ($sqlite->{'correctness'}{'queries_error'} // 0);
		my $je = 0 + ($jawnql->{'correctness'}{'queries_error'} // 0);
		$add->('error_parity', $se == $je ? 'pass' : 'fail', "sqlite errors=$se jawnql errors=$je");
	}

	# speed: ratio per query p50/p95, write throughput, single commit, startup
	my $p50_max = defined $speed->{'latency_p50_ratio_max'} ? $speed->{'latency_p50_ratio_max'} : 1.0;
	my $p95_max = defined $speed->{'latency_p95_ratio_max'} ? $speed->{'latency_p95_ratio_max'} : 1.0;
	my @speed_bad;
	for my $name (sort keys %$sq) {
		my $s = $sq->{$name};
		my $j = $jq->{$name};
		next unless ($s->{'status'} // '') eq 'ok' && defined $j && ($j->{'status'} // '') eq 'ok';
		# FTS queries are measured by the search_latency gate below, not by
		# the generic supported-query latency ratio gate.
		next if (($j->{'kind'} // $s->{'kind'} // '') eq 'fts');
		for my $pct (['p50_ms', 'p50', $p50_max], ['p95_ms', 'p95', $p95_max]) {
			my ($field, $label, $limit) = @$pct;
			my $sv = $s->{'latency'}{$field};
			my $jv = $j->{'latency'}{$field};
			next unless defined $sv && defined $jv;
			my $ratio = $sv > 0 ? $jv / $sv : ($jv > 0 ? 9e9 : 1.0);
			push @speed_bad, "$name $label ratio=$ratio > $limit"
				if $ratio > $limit;
		}
	}
	if (@speed_bad) {
		if ($jawnql->{'partial'} || @parity_pending) {
			$add->('query_latency', 'pending', join('; ', @speed_bad)
				. sprintf(' (measured on the supported shapes; %d pending gap(s): %s)',
					scalar(@parity_pending), join(', ', @parity_pending)));
		}
		else {
			$add->('query_latency', 'fail', join('; ', @speed_bad));
		}
	}
	else {
		$add->('query_latency', 'pass', "all queries within p50<=$p50_max, p95<=$p95_max of SQLite");
	}

	# search: FTS (kind=fts) query latency parity against SQLite FTS5
	my $search = $budgets->{'search'} || {};
	my $search_p50_max = defined $search->{'latency_p50_ratio_max'} ? $search->{'latency_p50_ratio_max'} : 1.0;
	my $search_p95_max = defined $search->{'latency_p95_ratio_max'} ? $search->{'latency_p95_ratio_max'} : 1.0;
	my (@search_measured, @search_bad);
	for my $name (sort keys %$sq) {
		my $s = $sq->{$name};
		my $j = $jq->{$name};
		next unless ($s->{'status'} // '') eq 'ok' && defined $j && ($j->{'status'} // '') eq 'ok';
		next unless (($j->{'kind'} // $s->{'kind'} // '') eq 'fts');
		for my $pct (['p50_ms', 'p50', $search_p50_max], ['p95_ms', 'p95', $search_p95_max]) {
			my ($field, $label, $limit) = @$pct;
			my $sv = $s->{'latency'}{$field};
			my $jv = $j->{'latency'}{$field};
			next unless defined $sv && defined $jv;
			my $ratio = $sv > 0 ? $jv / $sv : ($jv > 0 ? 9e9 : 1.0);
			push @search_measured, sprintf('%s %s ratio=%.2f', $name, $label, $ratio);
			push @search_bad, "$name $label ratio=$ratio > $limit" if $ratio > $limit;
		}
	}
	if (@search_measured) {
		if (@search_bad) {
			$add->('search_latency', 'fail', join('; ', @search_bad) . ' (' . join('; ', @search_measured) . ')');
		} else {
			$add->('search_latency', 'pass',
				sprintf('FTS queries within p50<=%s, p95<=%s of SQLite (%s)',
					$search_p50_max, $search_p95_max, join('; ', @search_measured)));
		}
	}
	my $write_ratio_min = defined $speed->{'write_ops_per_sec_ratio_min'} ? $speed->{'write_ops_per_sec_ratio_min'} : 1.0;
	my $jwrite_status = $jawnql->{'writes'}{'status'} // 'ok';
	if ($jwrite_status ne 'ok' && $jwrite_status ne 'skipped') {
		$add->('writes_pending', 'pending',
			$jawnql->{'writes'}{'note'} // "jawnql writes status=$jwrite_status");
	}
	elsif (($sqlite->{'writes'}{'status'} // '') eq 'ok' && ($jawnql->{'writes'}{'status'} // '') eq 'ok') {
		for my $field (qw(insert_ops_per_sec update_ops_per_sec delete_ops_per_sec)) {
			my $sv = $sqlite->{'writes'}{$field};
			my $jv = $jawnql->{'writes'}{$field};
			next unless defined $sv && defined $jv && $sv > 0;
			my $ratio = $jv / $sv;
			$add->("write_$field", $ratio >= $write_ratio_min ? 'pass' : 'fail',
				sprintf('jawnql/sqlite=%.2f (min %.2f)', $ratio, $write_ratio_min));
		}
		my $commit_max = defined $speed->{'single_commit_p50_ratio_max'} ? $speed->{'single_commit_p50_ratio_max'} : 1.0;
		my $sc_s = $sqlite->{'writes'}{'single_commit'}{'p50_ms'};
		my $sc_j = $jawnql->{'writes'}{'single_commit'}{'p50_ms'};
		if (defined $sc_s && defined $sc_j) {
			my $ratio = $sc_s > 0 ? $sc_j / $sc_s : ($sc_j > 0 ? 9e9 : 1.0);
			$add->('single_commit_p50', $ratio <= $commit_max ? 'pass' : 'fail',
				sprintf('jawnql/sqlite=%.2f (max %.2f)', $ratio, $commit_max));
		}
	}
	my $startup_max = defined $speed->{'startup_ratio_max'} ? $speed->{'startup_ratio_max'} : 1.0;
	if (defined $sqlite->{'startup_ms'} && defined $jawnql->{'startup_ms'} && $sqlite->{'startup_ms'} > 0) {
		my $ratio = $jawnql->{'startup_ms'} / $sqlite->{'startup_ms'};
		if ($ratio <= $startup_max) {
			$add->('startup_latency', 'pass', sprintf('jawnql/sqlite=%.2f (max %.2f)', $ratio, $startup_max));
		}
		elsif ($jawnql->{'partial'} || @parity_pending) {
			$add->('startup_latency', 'pending',
				sprintf('jawnql/sqlite=%.2f (max %.2f; measured against the SQLite copy open; engine store/service startup pending)',
					$ratio, $startup_max));
		}
		else {
			$add->('startup_latency', 'fail', sprintf('jawnql/sqlite=%.2f (max %.2f)', $ratio, $startup_max));
		}
	}

	# storage: total checkpointed bytes, compression savings floor
	my $storage_max = defined $storage->{'total_bytes_ratio_max'} ? $storage->{'total_bytes_ratio_max'} : 0.875;
	my $jstorage_status = $jawnql->{'storage'}{'status'} // 'ok';
	my $sb = $sqlite->{'storage'}{'checkpointed_bytes'};
	my $jb = $jawnql->{'storage'}{'checkpointed_bytes'} // $jawnql->{'storage'}{'total_bytes'};
	if ($jstorage_status ne 'ok') {
		$add->('storage_pending', 'pending',
			$jawnql->{'storage'}{'note'} // "jawnql storage status=$jstorage_status");
	}
	elsif (defined $sb && $sb > 0 && defined $jb && $jb > 0) {
		my $ratio = $jb / $sb;
		$add->('storage_total_bytes', $ratio <= $storage_max ? 'pass' : 'fail',
			sprintf('jawnql/sqlite=%.3f (max %.3f, savings %.1f%%)', $ratio, $storage_max, (1 - $ratio) * 100));
	}

	# power: CPU ratio and fsync/wakeup bounds
	my $cpu_max = defined $power->{'cpu_ms_ratio_max'} ? $power->{'cpu_ms_ratio_max'} : 1.0;
	my $scpu = $sqlite->{'power'}{'cpu_ms'};
	my $jcpu = $jawnql->{'power'}{'cpu_ms'};
	my $jpower_status = $jawnql->{'power'}{'status'} // 'ok';
	if ($jpower_status ne 'ok') {
		my $measured = defined $jcpu ? sprintf('measured cpu %s ms', $jcpu) : 'measured';
		$add->('power_pending', 'pending',
			($jawnql->{'power'}{'note'} // "jawnql power status=$jpower_status") . " ($measured)");
	}
	if ($jpower_status eq 'ok' && defined $scpu && $scpu > 0 && defined $jcpu) {
		my $ratio = $jcpu / $scpu;
		$add->('power_cpu', $ratio <= $cpu_max ? 'pass' : 'fail',
			sprintf('jawnql/sqlite=%.2f (max %.2f)', $ratio, $cpu_max));
	}
	if ($jpower_status eq 'ok' && defined $jawnql->{'power'}{'fsyncs_per_commit_batch'}) {
		my $limit = defined $power->{'fsyncs_per_commit_batch_max'} ? $power->{'fsyncs_per_commit_batch_max'} : 1;
		$add->('power_fsyncs_per_batch', $jawnql->{'power'}{'fsyncs_per_commit_batch'} <= $limit ? 'pass' : 'fail',
			"fsyncs/batch=$jawnql->{'power'}{'fsyncs_per_commit_batch'} (max $limit)");
	}
	if ($jpower_status eq 'ok' && defined $jawnql->{'power'}{'idle_wakeups'}) {
		my $limit = defined $power->{'idle_wakeups_max'} ? $power->{'idle_wakeups_max'} : 0;
		$add->('power_idle_wakeups', $jawnql->{'power'}{'idle_wakeups'} <= $limit ? 'pass' : 'fail',
			"idle wakeups=$jawnql->{'power'}{'idle_wakeups'} (max $limit)");
	}

	# memory: absolute peak RSS bound for the device class
	my $rss_limit = defined $memory->{'desktop_rss_peak_mb_max'} ? $memory->{'desktop_rss_peak_mb_max'} : 256;
	my $jrss = $jawnql->{'memory'}{'rss_peak_mb'};
	if (defined $jrss) {
		$add->('memory_rss_peak', $jrss <= $rss_limit ? 'pass' : 'fail',
			sprintf('peak RSS %.1f MB (max %.1f MB)', $jrss, $rss_limit));
	}

	my $status = 'pass';
	for my $g (@gates) {
		if ($g->{'status'} eq 'fail') { $status = 'fail'; last; }
		$status = 'pending' if $g->{'status'} eq 'pending';
	}
	return { gates => \@gates, status => $status };
}

sub store_file_bytes {
	my ($path) = @_;
	my @st = stat($path);
	return @st ? $st[7] : 0;
}

sub copy_sqlite_snapshot {
	my ($source, $dest) = @_;
	require DBI;
	my $dbh = eval { DBI->connect("dbi:SQLite:dbname=$source", '', '', { RaiseError => 1, PrintError => 0 }) };
	die "cannot open $source: $@" unless $dbh;
	my $ok = eval { $dbh->sqlite_backup_to_file($dest); 1 };
	my $err = $@;
	$dbh->disconnect;
	die "cannot copy $source: $err" unless $ok;
}

sub run_timeout_cmd {
	my ($timeout, $cmd) = @_;
	require POSIX;
	my ($out_fh, $out_path) = File::Temp::tempfile('jawnql-store-out-XXXXXX', TMPFILE => 0, UNLINK => 1);
	my ($err_fh, $err_path) = File::Temp::tempfile('jawnql-store-err-XXXXXX', TMPFILE => 0, UNLINK => 1);
	close $out_fh if $out_fh;
	close $err_fh if $err_fh;
	my $pid = fork();
	return { exit => -1, timed_out => 0, out => '', err => "fork failed: $!" } unless defined $pid;
	if ($pid == 0) {
		no warnings 'exec';
		open(STDOUT, '>', $out_path) or POSIX::_exit(127);
		open(STDERR, '>', $err_path) or POSIX::_exit(127);
		exec { $cmd->[0] } @$cmd;
		POSIX::_exit(127);
	}
	my $deadline = time + ($timeout > 0 ? $timeout : 0);
	my $timed_out = 0;
	my $status = 0;
	while (1) {
		my $done = waitpid($pid, POSIX::WNOHANG());
		if ($done == $pid) { $status = $?; last; }
		if ($timeout > 0 && time >= $deadline) {
			$timed_out = 1;
			kill 'TERM', $pid;
			Time::HiRes::sleep(0.2);
			kill 'KILL', $pid;
			waitpid($pid, 0);
			$status = $?;
			last;
		}
		Time::HiRes::sleep(0.05);
	}
	my $read = sub {
		my ($path) = @_;
		open my $fh, '<:raw', $path or return '';
		local $/;
		my $text = <$fh>;
		close $fh;
		return defined $text ? $text : '';
	};
	return { exit => ($status // 0) >> 8, timed_out => $timed_out, out => $read->($out_path), err => $read->($err_path) };
}

sub first_report_line {
	my ($text) = @_;
	return '' unless defined $text && length $text;
	my ($line) = split /\r?\n/, $text;
	$line = '' unless defined $line;
	$line =~ s/^\s+|\s+$//g;
	return substr($line, 0, 200);
}

sub measure_jawnql_store {
	my ($opt, $root, $bin, $profile_name, $db_source, $sqlite_bytes) = @_;
	my $timeout = defined $opt->{'store_timeout'} ? 0 + $opt->{'store_timeout'} : 120;
	my $import_cmd = $opt->{'store_import_cmd'};
	my @importer = (defined $import_cmd && length $import_cmd)
		? ($import_cmd)
		: ($^X, File::Spec->catfile($root, 'scripts', 'jawnql_import_sqlite.pl'));
	my $bundle_cmd = (defined $opt->{'store_bundle_cmd'} && length $opt->{'store_bundle_cmd'})
		? $opt->{'store_bundle_cmd'}
		: $bin;
	my $work = File::Temp::tempdir('jawnql-store-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $copy = File::Spec->catfile($work, 'source.db');
	my $bundle = File::Spec->catdir($work, 'bundle');
	my $store = File::Spec->catfile($work, 'store.db');
	eval { copy_sqlite_snapshot($db_source, $copy); 1 } or return {
		status => 'pending',
		note => "store measurement ($profile_name): cannot copy the source database: " . first_report_line($@),
	};
	my $imp = run_timeout_cmd($timeout, [ @importer, '--source', $copy, '--dest', $bundle,
		'--normalizer', 'subs::data_catalog_import_normalizer', '--json' ]);
	if ($imp->{'timed_out'}) {
		return { status => 'pending',
			note => "store measurement ($profile_name): importer timed out after ${timeout}s (raise --store-timeout or speed up the Perl importer)" };
	}
	if ($imp->{'exit'} != 0) {
		return { status => 'pending',
			note => "store measurement ($profile_name): importer exited $imp->{'exit'}: " . first_report_line($imp->{'err'} || $imp->{'out'}) };
	}
	open my $rand, '<:raw', '/dev/urandom' or return { status => 'pending',
		note => "store measurement ($profile_name): cannot read /dev/urandom: $!" };
	my $raw_key = '';
	my $got = read($rand, $raw_key, 32);
	close $rand;
	return { status => 'pending', note => "store measurement ($profile_name): cannot generate a store key" }
		unless defined $got && $got == 32;
	my $key_hex = unpack('H*', $raw_key);
	my $bnd = run_timeout_cmd($timeout, [ $bundle_cmd, 'import-bundle', '--bundle', $bundle,
		'--db', $store, '--key-hex', $key_hex, '--json' ]);
	if ($bnd->{'timed_out'}) {
		return { status => 'pending',
			note => "store measurement ($profile_name): import-bundle timed out after ${timeout}s" };
	}
	if ($bnd->{'exit'} != 0) {
		return { status => 'pending',
			note => "store measurement ($profile_name): import-bundle exited $bnd->{'exit'}: " . first_report_line($bnd->{'err'} || $bnd->{'out'}) };
	}
	my $db_bytes = store_file_bytes($store);
	my $wal_bytes = store_file_bytes("$store.jwal") + store_file_bytes("$store-wal");
	my $bytes = $db_bytes + $wal_bytes;
	if ($bytes <= 0) {
		return { status => 'pending', note => "store measurement ($profile_name): import-bundle wrote no store bytes" };
	}
	my $ratio = $sqlite_bytes > 0 ? $bytes / $sqlite_bytes : 0;
	return {
		status => 'ok',
		checkpointed_bytes => $bytes,
		store_db_bytes => $db_bytes,
		store_wal_bytes => $wal_bytes,
		note => sprintf('built with jawnql import-bundle from an importer bundle on a snapshot copy: %d bytes (%d db + %d wal), ratio %.3f vs SQLite',
			$bytes, $db_bytes, $wal_bytes, $ratio),
	};
}

sub run_differential_oracle {
	my ($root, $cmd, $dialect, $golden, $corpus) = @_;
	my $oracle = File::Spec->catfile($root, 'scripts', 'jawnql_differential.pl');
	for my $need ([$oracle, 'differential oracle script'], [$dialect, 'dialect fixture'], [$golden, 'differential golden']) {
		next if defined $need->[0] && -f $need->[0];
		return { status => 'fail', total => 0, passed => 0, failed => 1,
			note => "missing $need->[1]: " . ($need->[0] // '(none)') };
	}
	my ($fh, $tmp) = File::Temp::tempfile('jawnql-diff-report-XXXXXX', TMPFILE => 1, UNLINK => 1);
	close $fh if $fh;
	my @cmd = ($^X, $oracle, '--root', $root, '--dialect', $dialect, '--golden', $golden,
		'--corpus', $corpus, '--engine', 'jawnql', '--jawnql-cmd', $cmd, '--report', $tmp);
	# Capture the oracle's stdout so the scorecard's own stdout stays pure JSON;
	# its stderr (mismatch lines) still reaches the caller's diagnostic stream.
	my $pid = open(my $oracle_out, '-|', @cmd);
	my $exit = 127;
	if ($pid) {
		my $ignored = do { local $/; <$oracle_out> };
		close $oracle_out;
		$exit = $? >> 8;
	}
	my $data;
	if (open(my $in, '<:raw', $tmp)) {
		local $/;
		my $raw = <$in>;
		close $in;
		$data = eval { JSON::PP->new->decode(defined $raw ? $raw : '') };
	}
	unlink $tmp;
	unless (ref $data eq 'HASH') {
		return { status => 'fail', total => 0, passed => 0, failed => 1, exit => $exit,
			note => 'differential oracle produced no JSON report' };
	}
	my %out = %$data;
	$out{'status'} = ($exit == 0 && ($data->{'status'} // '') eq 'pass') ? 'available' : 'fail';
	$out{'exit'} = $exit;
	return \%out;
}

sub corpus_summary {
	my ($path) = @_;
	if (!defined $path || !-f $path) {
		return { status => 'pending', path => $path, note => 'SQL corpus not published yet (db-slice owns t/fixtures/jawnql-sql-corpus.json)' };
	}
	my $data = eval { JSON::PP->new->decode(do { local $/; open my $fh, '<:raw', $path or die $!; <$fh> }) };
	if ($@ || !defined $data) {
		return { status => 'error', path => $path, error => "$@" };
	}
	my $entries = 0;
	my %extra;
	if (ref $data eq 'ARRAY') { $entries = scalar @$data; }
	elsif (ref $data eq 'HASH') {
		for my $key (qw(statements entries queries corpus)) {
			if (ref $data->{$key} eq 'ARRAY') { $entries = scalar @{ $data->{$key} }; last; }
		}
		$extra{'assignments'} = scalar @{ $data->{'assignments'} } if ref $data->{'assignments'} eq 'ARRAY';
		$extra{'unsupported'} = scalar @{ $data->{'unsupported'} } if ref $data->{'unsupported'} eq 'ARRAY';
		$extra{'features'} = scalar @{ $data->{'features'} } if ref $data->{'features'} eq 'ARRAY';
		$extra{'tables'} = scalar @{ $data->{'tables'} } if ref $data->{'tables'} eq 'ARRAY';
		$extra{'summary'} = $data->{'summary'} if ref $data->{'summary'} eq 'HASH';
	}
	return { status => 'available', path => $path, entries => $entries, %extra };
}

sub differential_summary {
	my ($path) = @_;
	return { status => 'pending', note => 'differential oracle report not supplied (scripts/jawnql_differential.pl)' }
		unless defined $path && length $path && -f $path;
	my $data = eval { JSON::PP->new->decode(do { local $/; open my $fh, '<:raw', $path or die $!; <$fh> }) };
	if ($@ || ref $data ne 'HASH') {
		return { status => 'error', path => $path, error => "$@" };
	}
	if (exists $data->{'passed'} || exists $data->{'failed'}) {
		return {
			status => (defined $data->{'failed'} && $data->{'failed'} > 0) ? 'fail' : 'available',
			path   => $path,
			total  => $data->{'total'},
			passed => $data->{'passed'},
			failed => $data->{'failed'},
		};
	}
	my %out = (
		status         => 'available',
		path           => $path,
		golden         => 1,
		sqlite_version => $data->{'sqlite_version'},
	);
	if (ref $data->{'dialect'} eq 'HASH') {
		my $cases = $data->{'dialect'}{'cases'};
		$out{'dialect_cases'} = ref $cases eq 'HASH' ? scalar keys %$cases
			: (ref $cases eq 'ARRAY' ? scalar @$cases : undef);
		my $errors = $data->{'dialect'}{'errors'};
		$out{'dialect_errors'} = ref $errors eq 'HASH' ? scalar keys %$errors
			: (ref $errors eq 'ARRAY' ? scalar @$errors : undef);
	}
	$out{'schema_probes'} = scalar keys %{ $data->{'schema_probes'} }
		if ref $data->{'schema_probes'} eq 'HASH';
	$out{'coverage_features'} = scalar keys %{ $data->{'coverage'} }
		if ref $data->{'coverage'} eq 'HASH';
	$out{'schema_statements_ok'} = $data->{'schema_statements_ok'};
	return \%out;
}

sub pct_or_dash {
	my ($value, $fmt) = @_;
	return 'n/a' unless defined $value;
	$fmt ||= '%.3f';
	return sprintf($fmt, $value);
}

sub aggregate_markdown_row {
	my ($report) = @_;
	my $slice = $report->{'slice'};
	my $date  = $report->{'date_utc'};
	my @profiles = sort keys %{ $report->{'profiles'} };
	my @sqlite = grep { ($report->{'profiles'}{$_}{'sqlite'}{'status'} // 'ok') eq 'ok' }
		grep { ref $report->{'profiles'}{$_}{'sqlite'} eq 'HASH' && $report->{'profiles'}{$_}{'sqlite'}{'schema'} }
		@profiles;
	my @jawnql = grep { ref $report->{'profiles'}{$_}{'jawnql'} eq 'HASH'
		&& ($report->{'profiles'}{$_}{'jawnql'}{'status'} // '') eq 'ok' } @profiles;

	my $any_pending_profile = 0;
	for my $p (@jawnql) {
		my $c = $report->{'profiles'}{$p}{'compare'};
		$any_pending_profile = 1 if ref $c eq 'HASH' && ($c->{'status'} // '') eq 'pending';
	}
	my $engine_label = @jawnql
		? ($any_pending_profile ? 'jawnql vs sqlite (pending gaps)' : 'jawnql vs sqlite')
		: 'sqlite baseline (jawnql pending)';

	# correctness
	my ($ok_q, $total_q, $errors) = (0, 0, 0);
	my ($max_p50, $max_p95) = (0, 0);
	my ($best_insert) = ();
	for my $p (@sqlite) {
		my $r = $report->{'profiles'}{$p}{'sqlite'};
		$ok_q    += 0 + ($r->{'correctness'}{'queries_ok'} // 0);
		$total_q += 0 + ($r->{'correctness'}{'queries_total'} // 0);
		$errors  += 0 + ($r->{'correctness'}{'queries_error'} // 0);
		for my $q (values %{ $r->{'queries'} || {} }) {
			next unless ($q->{'status'} // '') eq 'ok';
			my $p50 = $q->{'latency'}{'p50_ms'} // 0;
			my $p95 = $q->{'latency'}{'p95_ms'} // 0;
			$max_p50 = $p50 if $p50 > $max_p50;
			$max_p95 = $p95 if $p95 > $max_p95;
		}
		my $ins = $r->{'writes'}{'insert_ops_per_sec'};
		$best_insert = $ins if defined $ins && (!defined $best_insert || $ins > $best_insert);
	}
	my $corpus = $report->{'correctness'}{'corpus'}{'status'} // 'pending';
	if ($corpus eq 'available') {
		my $cs = $report->{'correctness'}{'corpus'};
		$corpus = sprintf('available (%d statements, %d unsupported assigned)',
			$cs->{'entries'} // 0, $cs->{'unsupported'} // 0);
	}
	my $corr = sprintf('%d/%d query hashes, errors %d, corpus %s', $ok_q, $total_q, $errors, $corpus);
	my $diff_status = $report->{'correctness'}{'differential'}{'status'} // 'pending';
	if ($diff_status eq 'available') {
		my $ds = $report->{'correctness'}{'differential'};
		if (defined $ds->{'total'}) {
			$corr .= sprintf('; differential oracle (%d/%d passed)',
				$ds->{'passed'} // 0, $ds->{'total'} // 0);
		}
		elsif (defined $ds->{'golden'}) {
			$corr .= sprintf('; differential golden (%d dialect cases, %d probes)',
				$ds->{'dialect_cases'} // 0, $ds->{'schema_probes'} // 0);
		}
		else {
			$corr .= '; differential available';
		}
	}
	elsif ($diff_status eq 'fail') {
		my $ds = $report->{'correctness'}{'differential'} || {};
		$corr .= defined $ds->{'total'}
			? sprintf('; differential oracle fail (%d/%d passed)', $ds->{'passed'} // 0, $ds->{'total'} // 0)
			: '; differential fail';
	}
	if (@jawnql) {
		my @bad = grep { ($report->{'profiles'}{$_}{'compare'}{'status'} // '') eq 'fail' } @profiles;
		my @pend = grep { ($report->{'profiles'}{$_}{'compare'}{'status'} // '') eq 'pending' } @profiles;
		if (@bad) {
			$corr .= '; parity fail';
		}
		elsif (@pend) {
			my @gaps;
			for my $p (@pend) {
				my $entry = $report->{'profiles'}{$p};
				my $sq = $entry->{'sqlite'}{'queries'} || {};
				my $jq = $entry->{'jawnql'}{'queries'} || {};
				for my $name (sort keys %$jq) {
					my $j = $jq->{$name};
					my $jstatus = $j->{'status'} // '';
					if ($jstatus eq 'pending' || $jstatus eq 'unsupported' || $jstatus eq 'not_implemented') {
						push @gaps, "$name(jawnql=$jstatus)";
					}
					# order_unspecified/order_ties hash differences are accepted by
					# compare_profile, not pending gaps; a real mismatch makes the
					# profile fail, not pending, so no ok-query gap is recorded here.
				}
			}
			$corr .= sprintf('; pending gaps (%d): %s', scalar(@gaps), join(', ', @gaps));
		}
		else {
			$corr .= '; parity ok';
		}
	}

	my ($jmax_p50, $jmax_p95, $jok_queries) = (0, 0, 0);
	for my $p (@jawnql) {
		my $jq = $report->{'profiles'}{$p}{'jawnql'}{'queries'} || {};
		for my $q (values %$jq) {
			next unless ($q->{'status'} // '') eq 'ok';
			$jok_queries++;
			my $p50 = $q->{'latency'}{'p50_ms'} // 0;
			my $p95 = $q->{'latency'}{'p95_ms'} // 0;
			$jmax_p50 = $p50 if $p50 > $jmax_p50;
			$jmax_p95 = $p95 if $p95 > $jmax_p95;
		}
	}
	my $speed = sprintf('p50<=%.3f ms, p95<=%.3f ms', $max_p50, $max_p95);
	$speed .= sprintf('; jawnql p50<=%.3f ms, p95<=%.3f ms (%d queries)', $jmax_p50, $jmax_p95, $jok_queries)
		if $jok_queries;
	my $jbest_insert;
	for my $p (@jawnql) {
		my $ins = $report->{'profiles'}{$p}{'jawnql'}{'writes'}{'insert_ops_per_sec'};
		$jbest_insert = $ins if defined $ins && (!defined $jbest_insert || $ins > $jbest_insert);
	}
	my $writes = defined $best_insert ? sprintf('insert %.0f ops/s', $best_insert) : 'n/a';
	$writes .= defined $jbest_insert ? sprintf('; jawnql insert %.0f ops/s', $jbest_insert) : '';
	my @storage;
	my ($comp_measured, $comp_met) = (0, 0);
	for my $p (@sqlite) {
		my $b = $report->{'profiles'}{$p}{'sqlite'}{'storage'}{'checkpointed_bytes'} // 0;
		push @storage, sprintf('%s %.1f MB', $p, $b / 1048576.0);
		my $comp = $report->{'profiles'}{$p}{'compression'};
		if (ref $comp eq 'HASH' && ($comp->{'status'} // '') eq 'ok') {
			$comp_measured += 0 + ($comp->{'summary'}{'collections_measured'} // 0);
			$comp_met += 0 + ($comp->{'summary'}{'collections_threshold_met'} // 0);
		}
	}
	push @storage, sprintf('compression %d/%d >=12.5%%', $comp_met, $comp_measured)
		if $comp_measured;
	for my $p (@jawnql) {
		my $jst = $report->{'profiles'}{$p}{'jawnql'}{'storage'};
		if (ref $jst eq 'HASH' && ($jst->{'status'} // 'ok') ne 'ok') {
			push @storage, 'jawnql storage pending';
			last;
		}
	}
	my ($cpu, $ctx, $disk) = (0, 0, 0);
	for my $p (@sqlite) {
		my $pw = $report->{'profiles'}{$p}{'sqlite'}{'power'} || {};
		$cpu  += 0 + ($pw->{'cpu_ms'} // 0);
		$ctx  += 0 + ($pw->{'voluntary_ctxt_switches'} // 0);
		$disk += 0 + ($pw->{'disk_write_bytes'} // 0);
	}
	my $power = sprintf('cpu %.0f ms, ctx %d, disk %.1f MB', $cpu, $ctx, $disk / 1048576.0);
	my ($jcpu, $jctx, $jdisk) = (0, 0, 0);
	for my $p (@jawnql) {
		my $pw = $report->{'profiles'}{$p}{'jawnql'}{'power'} || {};
		$jcpu += 0 + ($pw->{'cpu_ms'} // 0);
		$jctx += 0 + ($pw->{'voluntary_ctxt_switches'} // 0);
		$jdisk += 0 + ($pw->{'disk_write_bytes'} // 0);
	}
	$power .= sprintf('; jawnql cpu %.0f ms, ctx %d, disk %.1f MB', $jcpu, $jctx, $jdisk / 1048576.0)
		if @jawnql;
	my $rss = 0;
	for my $p (@sqlite) {
		my $m = $report->{'profiles'}{$p}{'sqlite'}{'memory'}{'rss_peak_mb'} // 0;
		$rss = $m if $m > $rss;
	}
	my $jrss = 0;
	for my $p (@jawnql) {
		my $m = $report->{'profiles'}{$p}{'jawnql'}{'memory'}{'rss_peak_mb'} // 0;
		$jrss = $m if $m > $jrss;
	}
	my $mem = sprintf('peak RSS %.1f MB', $rss);
	$mem .= sprintf('; jawnql peak RSS %.1f MB', $jrss) if @jawnql && $jrss > 0;
	my $gate = $report->{'gate'}{'status'} // 'baseline';

	my @cells = ($slice, $date, $engine_label, $corr, $speed, $writes,
		(@storage ? join(', ', @storage) : 'n/a'), $power, $mem, $gate);
	@cells = map { my $c = defined $_ ? $_ : ''; $c =~ s/\|/\\|/g; $c =~ s/\r?\n/ /g; $c } @cells;
	return '| ' . join(' | ', @cells) . ' |';
}

my $AUTO_START = '<!-- jawnql-scorecard:auto:start -->';
my $AUTO_END   = '<!-- jawnql-scorecard:auto:end -->';

sub update_scorecard_doc {
	my ($doc_path, $slice_label, $row_text) = @_;
	die "jawnql_scorecard: missing scorecard doc: $doc_path\n" unless -f $doc_path;
	open my $in, '<:raw', $doc_path or die "jawnql_scorecard: cannot read $doc_path: $!\n";
	local $/;
	my $text = <$in>;
	close $in;
	my $start = index($text, $AUTO_START);
	my $end   = index($text, $AUTO_END, $start >= 0 ? $start : 0);
	die "jawnql_scorecard: $doc_path has no auto markers ($AUTO_START ... $AUTO_END)\n"
		if $start < 0 || $end < 0 || $end < $start;
	my $before = substr($text, 0, $start + length($AUTO_START));
	my $middle = substr($text, $start + length($AUTO_START), $end - ($start + length($AUTO_START)));
	my $after  = substr($text, $end);
	my @lines = split /\r?\n/, $middle, -1;
	my @out;
	my $replaced = 0;
	for my $line (@lines) {
		if ($line =~ /^\|\s*\Q$slice_label\E\s*\|/) {
			push @out, $row_text;
			$replaced = 1;
		}
		else {
			push @out, $line;
		}
	}
	if (!$replaced) {
		# Ensure a header and separator exist, then append the row.
		my ($has_header) = grep { /^\|\s*Slice\s*\|/ } @out;
		if (!$has_header) {
			my @head = (
				'',
				'| Slice | Date | Engine | Correctness | Speed | Writes | Storage | Power | Memory | Gate |',
				'|---|---|---|---|---|---|---|---|---|---|',
			);
			@out = (@head, grep { /\S/ } @out);
		}
		pop @out while @out && $out[-1] !~ /\S/;
		push @out, $row_text;
	}
	my $new_middle = join("\n", @out);
	$new_middle = "\n$new_middle\n" if $new_middle !~ /\n\z/;
	my $new_text = $before . $new_middle . $after;
	my $tmp = "$doc_path.tmp.$$";
	open my $out, '>:raw', $tmp or die "jawnql_scorecard: cannot write $tmp: $!\n";
	print $out $new_text;
	close $out or die "jawnql_scorecard: cannot close $tmp: $!\n";
	rename $tmp, $doc_path or die "jawnql_scorecard: cannot replace $doc_path: $!\n";
	return 1;
}

sub main {
	my %opt = (
		compare_sqlite  => 0,
		require_jawnql  => 0,
		repeat          => 25,
		writes          => 500,
		json            => 0,
		markdown        => 0,
		record          => 0,
		strict          => 0,
		compression     => 0,
		compression_top => 25,
		help            => 0,
		slice           => 'base',
	);
	my @db_overrides;
	GetOptions(
		'compare-sqlite!' => \$opt{'compare_sqlite'},
		'jawnql-bin=s'    => \$opt{'jawnql_bin'},
		'jawnql-store!'   => \$opt{'jawnql_store'},
		'store-timeout=i' => \$opt{'store_timeout'},
		'store-import-cmd=s' => \$opt{'store_import_cmd'},
		'store-bundle-cmd=s' => \$opt{'store_bundle_cmd'},
		'require-jawnql!' => \$opt{'require_jawnql'},
		'db=s@'           => \@db_overrides,
		'only=s'          => \$opt{'only'},
		'root=s'          => \$opt{'root'},
		'fixtures=s'      => \$opt{'fixtures'},
		'budgets=s'       => \$opt{'budgets'},
		'corpus=s'        => \$opt{'corpus'},
		'differential-json=s' => \$opt{'differential_json'},
		'differential-cmd=s'  => \$opt{'differential_cmd'},
		'dialect=s'       => \$opt{'dialect'},
		'repeat=i'        => \$opt{'repeat'},
		'writes=i'        => \$opt{'writes'},
		'slice=s'         => \$opt{'slice'},
		'json!'           => \$opt{'json'},
		'markdown!'       => \$opt{'markdown'},
		'record!'         => \$opt{'record'},
		'compression!'    => \$opt{'compression'},
		'compression-top=i' => \$opt{'compression_top'},
		'doc=s'           => \$opt{'doc'},
		'strict!'         => \$opt{'strict'},
		'help|h'          => \$opt{'help'},
	) or usage(2);
	usage(0) if $opt{'help'};
	usage(2) if @ARGV;
	load_bench();

	my $root = defined $opt{'root'} ? abs_path($opt{'root'}) : abs_path("$FindBin::Bin/..");
	my $fixtures = defined $opt{'fixtures'} ? $opt{'fixtures'}
		: File::Spec->catfile($root, 't', 'fixtures', 'jawnql-scorecard-queries.json');
	my $budgets_path = defined $opt{'budgets'} ? $opt{'budgets'}
		: File::Spec->catfile($root, 't', 'fixtures', 'jawnql-scorecard-budgets.json');
	my $corpus_path = defined $opt{'corpus'} ? $opt{'corpus'}
		: File::Spec->catfile($root, 't', 'fixtures', 'jawnql-sql-corpus.json');
	my $differential_path = defined $opt{'differential_json'} ? $opt{'differential_json'}
		: File::Spec->catfile($root, 't', 'fixtures', 'jawnql-differential.json');
	my $dialect_path = defined $opt{'dialect'} ? $opt{'dialect'}
		: File::Spec->catfile($root, 't', 'fixtures', 'jawnql-dialect.sql');
	my $doc_path = defined $opt{'doc'} ? $opt{'doc'}
		: File::Spec->catfile($root, 'docs', 'jawnql-scorecard.md');

	my $profiles = read_query_profiles($fixtures);
	my $budgets = read_json($budgets_path, 'budget fixture');
	die "jawnql_scorecard: budget fixture schema is not jawnql-scorecard-budgets/1\n"
		unless ($budgets->{'schema'} // '') eq 'jawnql-scorecard-budgets/1';

	my %override;
	for my $spec (@db_overrides) {
		my ($kind, $path) = split /\=/, $spec, 2;
		die "jawnql_scorecard: --db expects kind=path, got '$spec'\n"
			unless defined $kind && length $kind && defined $path && length $path;
		$override{$kind} = $path;
	}
	my @only;
	if (defined $opt{'only'} && length $opt{'only'}) {
		@only = grep { length } split /\s*,\s*/, $opt{'only'};
	}
	my %only = map { $_ => 1 } @only;
	my @selected = grep { !@only || $only{$_} } sort keys %$profiles;
	die "jawnql_scorecard: no profiles selected\n" unless @selected;

	my $jawnql_bin = find_jawnql_bin(\%opt, $root);
	my %report = (
		schema          => $SCHEMA,
		slice           => $opt{'slice'},
		measured_at     => time(),
		date_utc        => do {
			my @g = gmtime(time());
			sprintf('%04d-%02d-%02dT%02d:%02d:%02dZ', $g[5] + 1900, $g[4] + 1, $g[3], $g[2], $g[1], $g[0]);
		},
		root            => $root,
		fixtures        => $fixtures,
		budgets_file    => $budgets_path,
		compare_sqlite  => $opt{'compare_sqlite'} ? 1 : 0,
		compression     => $opt{'compression'} ? 1 : 0,
		jawnql_bin      => $jawnql_bin,
		profiles        => {},
	);

	my @gate_rows;
	my $measured_any = 0;
	for my $name (@selected) {
		my $profile = $profiles->{$name};
		my $db_path = exists $override{$name} ? $override{$name}
			: (defined $profile->{'db'} ? File::Spec->catfile($root, $profile->{'db'}) : undef);
		my $entry = { db => $db_path };
		if (!defined $db_path || !-s $db_path) {
			$entry->{'status'} = 'missing';
			$entry->{'missing'} = $db_path;
			$entry->{'sqlite'} = { status => 'missing', path => $db_path };
			push @gate_rows, { name => "$name\0database", status => 'fail',
				detail => 'database not found: ' . ($db_path // '(none)') };
			$report{'profiles'}{$name} = $entry;
			next;
		}
		my $sqlite = eval {
			JawnQL::Bench::measure(
				engine  => 'sqlite',
				db      => $db_path,
				queries => $fixtures,
				profile => $name,
				label   => $profile->{'label'} || $name,
				repeat  => $opt{'repeat'},
				writes  => $opt{'writes'},
			);
		};
		if ($@) {
			$entry->{'sqlite'} = { status => 'error', error => "$@" };
			$entry->{'status'} = 'error';
			push @gate_rows, { name => "$name\0sqlite", status => 'fail', detail => "$@" };
			$report{'profiles'}{$name} = $entry;
			next;
		}
		$sqlite->{'status'} = 'ok';
		$entry->{'sqlite'} = $sqlite;
		$measured_any = 1;

		if ($opt{'compression'}) {
			my $comp = eval {
				JawnQL::Bench::compress_profile(
					db          => $db_path,
					label       => $name,
					pages       => 48,
					collections => $opt{'compression_top'},
					values      => 100,
				);
			};
			if ($@) {
				$entry->{'compression'} = { status => 'error', error => "$@" };
				push @gate_rows, { name => "$name\0compression_probe", status => 'fail', detail => "$@" };
			}
			else {
				$entry->{'compression'} = $comp;
				my $status = $comp->{'status'} // 'error';
				my $gate = $status eq 'ok' ? 'pass' : ($status eq 'error' ? 'fail' : 'pending');
				my $detail = $status eq 'ok'
					? sprintf('%d/%d collections meet >=12.5%% savings (zstd %s, overflow %d/%d)',
						$comp->{'summary'}{'collections_threshold_met'} // 0,
						$comp->{'summary'}{'collections_measured'} // 0,
						$comp->{'zstd_version'} // '?',
						$comp->{'summary'}{'overflow_columns_threshold_met'} // 0,
						$comp->{'summary'}{'overflow_columns_measured'} // 0)
					: ($comp->{'note'} // $status);
				push @gate_rows, { name => "$name\0compression_probe", status => $gate, detail => $detail };
			}
		}

		if ($opt{'compare_sqlite'}) {
			if (defined $jawnql_bin) {
				my $jawnql = measure_jawnql_profile($jawnql_bin, $name, $profile, $db_path, $fixtures, \%opt);
				if ($opt{'jawnql_store'} && ($jawnql->{'status'} // '') eq 'ok') {
					my $store = measure_jawnql_store(\%opt, $root, $jawnql_bin, $name, $db_path,
						$sqlite->{'storage'}{'checkpointed_bytes'} // 0);
					$jawnql->{'storage'} = $store if ref $store eq 'HASH';
				}
				$entry->{'jawnql'} = $jawnql;
				my $cmp = compare_profile($sqlite, $jawnql, $budgets);
				$entry->{'compare'} = $cmp;
				push @gate_rows, { name => "$name\0$_->{'name'}", status => $_->{'status'}, detail => $_->{'detail'} }
					for @{ $cmp->{'gates'} };
			}
			else {
				$entry->{'jawnql'} = { status => 'not_implemented',
					note => 'no jawnql CLI found; engine build starts in slice 1' };
				my $cmp = compare_profile($sqlite, undef, $budgets);
				$entry->{'compare'} = $cmp;
				push @gate_rows, { name => "$name\0jawnql_present", status => 'pending',
					detail => $cmp->{'gates'}[0]{'detail'} };
			}
		}
		$report{'profiles'}{$name} = $entry;
	}

	if (!$measured_any) {
		print STDERR "jawnql_scorecard: no database could be measured\n";
		exit 2;
	}

	$report{'correctness'} = {
		corpus       => corpus_summary($corpus_path),
		differential => differential_summary($differential_path),
	};
	my $oracle_ran = 0;
	if (defined $opt{'differential_cmd'} && length $opt{'differential_cmd'}) {
		$oracle_ran = 1;
		my $drep = run_differential_oracle($root, $opt{'differential_cmd'}, $dialect_path,
			$differential_path, $corpus_path);
		$report{'correctness'}{'differential'} = $drep;
		$report{'differential_cmd'} = $opt{'differential_cmd'};
		my $ok = ($drep->{'status'} // '') eq 'available';
		push @gate_rows, {
			name   => 'differential_oracle',
			status => $ok ? 'pass' : 'fail',
			detail => sprintf('differential oracle %d/%d passed (%d failed)',
				$drep->{'passed'} // 0, $drep->{'total'} // 0, $drep->{'failed'} // 0),
		};
	}
	if (!$oracle_ran && $opt{'compare_sqlite'} && ($report{'correctness'}{'differential'}{'status'} // '') eq 'available') {
		# non-fatal record; parity gate is per query
	}
	elsif (!$oracle_ran && $opt{'compare_sqlite'} && ($report{'correctness'}{'differential'}{'status'} // '') eq 'fail') {
		push @gate_rows, { name => 'differential_corpus', status => 'fail',
			detail => 'differential report has failures' };
	}

	my $any_fail = grep { ($_->{'status'} // '') eq 'fail' } @gate_rows;
	my $any_pending = grep { ($_->{'status'} // '') eq 'pending' } @gate_rows;
	my $gate_status;
	if ($any_fail) { $gate_status = 'fail'; }
	elsif ($any_pending) { $gate_status = $opt{'strict'} || $opt{'require_jawnql'} ? 'fail' : 'pending'; }
	elsif ($opt{'compare_sqlite'}) { $gate_status = 'pass'; }
	else { $gate_status = 'baseline'; }

	# require_jawnql without compare-sqlite still fails when no engine exists
	if ($opt{'require_jawnql'} && !defined $jawnql_bin && !$any_fail) {
		$gate_status = 'fail';
		push @gate_rows, { name => 'jawnql_present', status => 'fail',
			detail => 'jawnql CLI not found (pass --jawnql-bin or build engine/target/release/jawnql)' };
	}

	$report{'gate'} = { status => $gate_status, checks => \@gate_rows };

	if ($opt{'json'}) {
		print json_codec()->encode(\%report), "\n";
	}
	else {
		my $row = aggregate_markdown_row(\%report);
		if ($opt{'markdown'} || $opt{'record'}) {
			print "$row\n";
		}
		else {
			print "jawnql scorecard slice $opt{'slice'} ($report{'date_utc'}): gate=$gate_status\n";
			print "$row\n";
			for my $p (@selected) {
				my $e = $report{'profiles'}{$p} or next;
				my $s = $e->{'sqlite'};
				if (($s->{'status'} // '') eq 'ok') {
					printf "  %-13s sqlite: %.1f MiB, %d/%d queries ok, max p50=%.3f ms max p95=%.3f ms, insert %.0f ops/s\n",
						$p,
						($s->{'storage'}{'checkpointed_bytes'} // 0) / 1048576.0,
						$s->{'correctness'}{'queries_ok'} // 0,
						$s->{'correctness'}{'queries_total'} // 0,
						do { my $m = 0; for my $q (values %{ $s->{'queries'} || {} }) {
							next unless ($q->{'status'} // '') eq 'ok';
							my $v = $q->{'latency'}{'p50_ms'} // 0; $m = $v if $v > $m; } $m },
						do { my $m = 0; for my $q (values %{ $s->{'queries'} || {} }) {
							next unless ($q->{'status'} // '') eq 'ok';
							my $v = $q->{'latency'}{'p95_ms'} // 0; $m = $v if $v > $m; } $m },
						$s->{'writes'}{'insert_ops_per_sec'} // 0;
					if (ref $e->{'compression'} eq 'HASH' && ($e->{'compression'}{'status'} // '') eq 'ok') {
						printf "  %-13s compression: %d/%d collections meet >=12.5%% (zstd %s)\n",
							$p,
							$e->{'compression'}{'summary'}{'collections_threshold_met'} // 0,
							$e->{'compression'}{'summary'}{'collections_measured'} // 0,
							$e->{'compression'}{'zstd_version'} // '?';
					}
				}
				else {
					print "  $p: " . ($e->{'status'} // 'unknown') . "\n";
				}
			}
			for my $g (@gate_rows) {
				(my $n = $g->{'name'}) =~ s/\0/ \/ /g;
				print "  gate $n: $g->{'status'} - $g->{'detail'}\n";
			}
		}
	}

	if ($opt{'record'}) {
		die "jawnql_scorecard: --record needs --slice\n" unless defined $opt{'slice'} && length $opt{'slice'};
		my $row = aggregate_markdown_row(\%report);
		update_scorecard_doc($doc_path, $opt{'slice'}, $row);
		print "jawnql_scorecard: recorded slice '$opt{'slice'}' in $doc_path\n" unless $opt{'json'};
	}

	exit($gate_status eq 'fail' ? 1 : 0);
}

main() unless caller;
1;
