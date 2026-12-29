#!/usr/bin/perl

# jawnql_bench.pl - the measurement engine behind the SQLite-vs-jawnql
# scorecard (docs/jawnql-scorecard.md, slice 0 of docs/jawnql.md).
#
# It measures one database file three ways and prints a single JSON document
# (or a short human summary):
#
#   storage   bytes on disk, page size/count, WAL bytes, schema object counts
#   speed     startup time and the fixture query set (docs: t/fixtures/
#             jawnql-scorecard-queries.json): rows, result hash, p50/p95 latency
#   writes    a synthetic insert/update/delete transaction plus single-row
#             commit latency, so the write budget has an engine-comparable number
#   power     CPU user/system time, context switches and disk write bytes from
#             /proc; fsync count is left null with a note unless the host can
#             count it (no strace dependency)
#   memory    peak RSS from /proc/self/status VmHWM
#
# Every measurement runs on a fresh COPY of the database made with SQLite's
# online backup API; the real file (and its -wal/-shm sidecars) is only read.
#
#   perl scripts/jawnql_bench.pl --db PATH [--profile house] [--json]
#   perl scripts/jawnql_bench.pl --db PATH --queries FILE --label NAME
#   perl scripts/jawnql_bench.pl --help
#
# Options:
#   --db PATH          database file to measure (a copy is made; required)
#   --engine sqlite    engine under test (only sqlite exists in slice 0)
#   --profile NAME     profile inside the queries fixture (house, code_index,
#                      memory_index)
#   --queries FILE     query fixture (default t/fixtures/jawnql-scorecard-queries.json)
#   --label NAME       label written into the result (default basename)
#   --repeat N         timed runs per fixture query (default 25)
#   --writes N         synthetic probe rows for the write benchmark (default 500)
#   --workdir DIR      where to put the working copy (default a temp dir)
#   --keep             keep the working copy in --workdir
#   --json             print the machine-readable result only
#   --no-writes        skip the write benchmark
#
# The script is also a Perl module: scripts/jawnql_scorecard.pl requires it and
# calls JawnQL::Bench::measure() for each database profile.

package JawnQL::Bench;

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use Digest::SHA ();
use DBI ();
use File::Basename qw(basename);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use POSIX qw(ceil);
use Time::HiRes qw(time);

our $SCHEMA         = 'jawnql-bench/1';
our $PROBE_TABLE    = 'jawnql_bench_probe';
our $COMMIT_PROBE   = 'jawnql_bench_probe_commit';
our $DEFAULT_REPEAT = 25;
our $DEFAULT_WRITES = 500;

sub json_codec { return JSON::PP->new->utf8->canonical->allow_nonref; }

sub repo_root {
	my $here = defined $FindBin::Bin ? abs_path($FindBin::Bin) : abs_path('.');
	return abs_path("$here/..");
}

sub read_json_file {
	my ($path) = @_;
	die "jawnql_bench: no such file: $path\n" unless -f $path;
	open my $fh, '<:raw', $path or die "jawnql_bench: cannot read $path: $!\n";
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP->new->decode(defined $raw ? $raw : '') };
	die "jawnql_bench: invalid JSON in $path: $@" if $@;
	return $data;
}

sub safe_label {
	my ($text) = @_;
	$text = defined $text && length $text ? $text : 'db';
	$text =~ s/[^A-Za-z0-9_.-]+/_/g;
	return $text;
}

sub ident {
	my ($name) = @_;
	die "jawnql_bench: invalid SQL identifier '$name'\n"
		unless defined $name && $name =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
	return $name;
}

sub file_bytes {
	my ($path) = @_;
	return 0 unless defined $path && -e $path;
	my $size = -s $path;
	return defined $size ? 0 + $size : 0;
}

sub source_sizes {
	my ($path) = @_;
	my $db  = file_bytes($path);
	my $wal = file_bytes("$path-wal");
	my $shm = file_bytes("$path-shm");
	return {
		db_bytes    => $db,
		wal_bytes   => $wal,
		shm_bytes   => $shm,
		total_bytes => $db + $wal + $shm,
	};
}

sub proc_status {
	my %out;
	if (open my $fh, '<', '/proc/self/status') {
		while (my $line = <$fh>) {
			next unless $line =~ /^([A-Za-z0-9_]+):\s*(.*?)\s*$/;
			my ($k, $v) = ($1, $2);
			if ($k =~ /\AVm(RSS|HWM|Peak)\z/) {
				my ($n) = $v =~ /^(\d+)/;
				$out{"$k\_kb"} = 0 + $n if defined $n;
			}
			elsif ($k =~ /_ctxt_switches\z/) {
				my ($n) = $v =~ /^(\d+)/;
				$out{$k} = 0 + $n if defined $n;
			}
			elsif ($k eq 'Threads') {
				my ($n) = $v =~ /^(\d+)/;
				$out{threads} = 0 + $n if defined $n;
			}
		}
		close $fh;
	}
	return \%out;
}

sub proc_io {
	my %out;
	if (open my $fh, '<', '/proc/self/io') {
		while (my $line = <$fh>) {
			next unless $line =~ /^([a-z_]+):\s*(\d+)/;
			$out{$1} = 0 + $2;
		}
		close $fh;
	}
	return \%out;
}

sub cpu_times_ms {
	my @t = times();
	my ($self_user, $self_sys) = (0 + ($t[0] || 0), 0 + ($t[1] || 0));
	return {
		cpu_user_ms => $self_user * 1000.0,
		cpu_sys_ms  => $self_sys * 1000.0,
		cpu_ms      => ($self_user + $self_sys) * 1000.0,
	};
}

sub percentile {
	my ($sorted, $pct) = @_;
	return undef unless ref $sorted eq 'ARRAY' && @$sorted;
	my $n = scalar @$sorted;
	my $idx = ceil(($pct / 100.0) * $n) - 1;
	$idx = 0 if $idx < 0;
	$idx = $n - 1 if $idx > $n - 1;
	return 0 + $sorted->[$idx];
}

sub latency_stats {
	my ($samples) = @_;
	return undef unless ref $samples eq 'ARRAY' && @$samples;
	my @sorted = sort { $a <=> $b } map { 0 + $_ } @$samples;
	my $sum = 0;
	$sum += $_ for @sorted;
	return {
		runs    => scalar @sorted,
		min_ms  => $sorted[0],
		p50_ms  => percentile(\@sorted, 50),
		p95_ms  => percentile(\@sorted, 95),
		p99_ms  => percentile(\@sorted, 99),
		max_ms  => $sorted[-1],
		mean_ms => $sum / scalar @sorted,
	};
}

# Rows are hashed with canonical JSON so two engines can be compared on the
# exact result (values, types, ordering) without printing any row.
sub rows_digest {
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
	return ($row_count, Digest::SHA::sha256_hex($text));
}

sub table_exists {
	my ($dbh, $name) = @_;
	my ($found) = $dbh->selectrow_array(
		"SELECT 1 FROM sqlite_master WHERE type IN ('table','view') AND name = ?",
		undef, $name);
	return $found ? 1 : 0;
}

sub resolve_params {
	my ($dbh, $q) = @_;
	my @params;
	if (ref $q->{'params'} eq 'ARRAY') {
		push @params, @{ $q->{'params'} };
	}
	for my $sample (@{ $q->{'sample'} || [] }) {
		my $table = ident($sample->{'table'});
		my $col   = ident($sample->{'column'});
		my $sql   = "SELECT \"$col\" FROM \"$table\"";
		if (defined $sample->{'where'} && length $sample->{'where'}) {
			$sql .= ' WHERE ' . $sample->{'where'};
		}
		my $order = $sample->{'order'};
		if (!defined $order || !length $order) {
			$order = 'rowid';
		}
		$sql .= " ORDER BY $order";
		my $offset = 0 + ($sample->{'offset'} || 0);
		$sql .= " LIMIT 1 OFFSET $offset";
		my ($value) = $dbh->selectrow_array($sql);
		die "sample query returned no value for $table.$col: $sql\n"
			unless defined $value;
		if (defined $sample->{'format'} && $sample->{'format'} eq 'fts_phrase') {
			$value =~ s/"/""/g;
			$value = '"' . $value . '"';
		}
		push @params, $value;
	}
	return @params;
}

sub connect_db {
	my ($path) = @_;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '',
		{ RaiseError => 1, PrintError => 0, AutoCommit => 1 });
	die "jawnql_bench: cannot open $path: " . ($DBI::errstr || 'unknown error') . "\n"
		unless $dbh;
	return $dbh;
}

# Copy through SQLite's online backup API so a live WAL database is read
# consistently and the source is never written.
sub copy_database {
	my ($source, $dest) = @_;
	die "jawnql_bench: database not found: $source\n" unless -s $source;
	unlink $dest if -e $dest;
	my $src = connect_db($source);
	my $journal = eval { $src->selectrow_array('PRAGMA journal_mode') };
	my $sync    = eval { $src->selectrow_array('PRAGMA synchronous') };
	my $ok = eval { $src->sqlite_backup_to_file($dest); 1 };
	my $err = $@;
	eval { $src->disconnect };
	die "jawnql_bench: online backup of $source failed: $err\n" if !$ok;
	return {
		journal_mode => defined $journal ? lc $journal : undef,
		synchronous  => defined $sync ? 0 + $sync : undef,
	};
}

sub schema_summary {
	my ($dbh) = @_;
	my %count;
	my $sth = $dbh->prepare('SELECT type, count(*) FROM sqlite_master GROUP BY type');
	$sth->execute;
	while (my ($type, $n) = $sth->fetchrow_array) {
		$count{$type} = 0 + $n;
	}
	$sth->finish;
	return {
		tables      => 0 + ($count{table} || 0),
		indexes     => 0 + ($count{index} || 0),
		views       => 0 + ($count{view} || 0),
		triggers    => 0 + ($count{trigger} || 0),
		total       => 0 + ($count{table} || 0) + ($count{index} || 0)
			+ ($count{view} || 0) + ($count{trigger} || 0),
	};
}

sub pragma_value {
	my ($dbh, $name) = @_;
	my $value = eval { $dbh->selectrow_array("PRAGMA $name") };
	return defined $value ? 0 + $value : undef;
}

sub measure_read_queries {
	my ($dbh, $queries, $repeat) = @_;
	$repeat = $DEFAULT_REPEAT unless defined $repeat && $repeat > 0;
	my %results;
	for my $q (@{ $queries || [] }) {
		my $name = $q->{'name'} || ('query_' . (scalar keys %results));
		my $kind = $q->{'kind'} || 'query';
		my $entry = { kind => $kind };
		if (my $needed = $q->{'optional_table'}) {
			if (!table_exists($dbh, $needed)) {
				$entry->{'status'} = 'skipped_missing_table';
				$entry->{'missing_table'} = $needed;
				$results{$name} = $entry;
				next;
			}
		}
		my @params;
		my $params_ok = eval { @params = resolve_params($dbh, $q); 1 };
		if (!$params_ok) {
			$entry->{'status'} = 'error';
			$entry->{'error'} = "$@";
			$results{$name} = $entry;
			next;
		}
		my $sth = eval { $dbh->prepare($q->{'sql'}) };
		if (!$sth) {
			$entry->{'status'} = 'error';
			$entry->{'error'} = "$@";
			$results{$name} = $entry;
			next;
		}
		# Warm-up (not timed) so first-run page/cache noise is outside the sample.
		my $warm = eval {
			$sth->execute(@params);
			$sth->fetchall_arrayref;
			$sth->finish;
			1;
		};
		if (!$warm) {
			$entry->{'status'} = 'error';
			$entry->{'error'} = "$@";
			$results{$name} = $entry;
			next;
		}
		my @timings;
		my ($rows, $digest, $err);
		for my $run (1 .. $repeat) {
			my $t0 = time();
			my $ok = eval {
				$sth->execute(@params);
				my $fetched = $sth->fetchall_arrayref;
				$sth->finish;
				if ($run == 1) {
					($rows, $digest) = rows_digest($fetched);
				}
				1;
			};
			my $dt = (time() - $t0) * 1000.0;
			if (!$ok) {
				$err = "$@";
				last;
			}
			push @timings, $dt;
		}
		if (defined $err) {
			$entry->{'status'} = 'error';
			$entry->{'error'} = $err;
			$results{$name} = $entry;
			next;
		}
		$entry->{'status'}       = 'ok';
		$entry->{'rows'}         = $rows;
		$entry->{'result_sha256'} = $digest;
		$entry->{'runs'}         = scalar @timings;
		$entry->{'latency'}      = latency_stats(\@timings);
		$results{$name} = $entry;
	}
	return \%results;
}

sub measure_writes {
	my ($dbh, $n) = @_;
	$n = $DEFAULT_WRITES unless defined $n && $n > 0;
	my $out = { ops => $n, status => 'ok' };
	eval {
		$dbh->do("DROP TABLE IF EXISTS $PROBE_TABLE");
		$dbh->do("DROP TABLE IF EXISTS $COMMIT_PROBE");
		$dbh->do("CREATE TABLE $PROBE_TABLE (id INTEGER PRIMARY KEY, k TEXT, n INTEGER, payload BLOB)");
		my $payload = 'x' x 64;

		my $t0 = time();
		$dbh->begin_work;
		my $ins = $dbh->prepare("INSERT INTO $PROBE_TABLE (id,k,n,payload) VALUES (?,?,?,?)");
		for my $i (1 .. $n) {
			$ins->execute($i, "k$i", $i, $payload);
		}
		$ins->finish;
		$dbh->commit;
		my $insert_ms = (time() - $t0) * 1000.0;

		$t0 = time();
		$dbh->begin_work;
		my $upd = $dbh->prepare("UPDATE $PROBE_TABLE SET n = n + 1 WHERE id = ?");
		for my $i (1 .. $n) {
			$upd->execute($i);
		}
		$upd->finish;
		$dbh->commit;
		my $update_ms = (time() - $t0) * 1000.0;

		$t0 = time();
		$dbh->begin_work;
		my $del = $dbh->prepare("DELETE FROM $PROBE_TABLE WHERE id = ?");
		for my $i (1 .. $n) {
			$del->execute($i);
		}
		$del->finish;
		$dbh->commit;
		my $delete_ms = (time() - $t0) * 1000.0;

		# Individual transactions: the commit/fsync cost a caller pays per write.
		$dbh->do("CREATE TABLE $COMMIT_PROBE (id INTEGER PRIMARY KEY, v TEXT)");
		my @commit_latencies;
		my $commit_ops = 10;
		for my $i (1 .. $commit_ops) {
			my $tc = time();
			$dbh->do("INSERT INTO $COMMIT_PROBE (v) VALUES (?)", undef, "v$i");
			push @commit_latencies, (time() - $tc) * 1000.0;
		}

		$dbh->do("DROP TABLE IF EXISTS $PROBE_TABLE");
		$dbh->do("DROP TABLE IF EXISTS $COMMIT_PROBE");

		my $ops_per_sec = sub {
			my ($ms) = @_;
			return $ms > 0 ? $n / ($ms / 1000.0) : undef;
		};
		$out->{'insert_ms'}           = $insert_ms;
		$out->{'insert_ops_per_sec'}  = $ops_per_sec->($insert_ms);
		$out->{'update_ms'}           = $update_ms;
		$out->{'update_ops_per_sec'}  = $ops_per_sec->($update_ms);
		$out->{'delete_ms'}           = $delete_ms;
		$out->{'delete_ops_per_sec'}  = $ops_per_sec->($delete_ms);
		$out->{'single_commit_ops'}   = $commit_ops;
		$out->{'single_commit'}       = latency_stats(\@commit_latencies);
		1;
	} or do {
		my $err = $@ || 'write benchmark failed';
		eval { $dbh->rollback };
		eval { $dbh->do("DROP TABLE IF EXISTS $PROBE_TABLE") };
		eval { $dbh->do("DROP TABLE IF EXISTS $COMMIT_PROBE") };
		$out = { ops => $n, status => 'error', error => "$err" };
	};
	return $out;
}

sub load_query_profile {
	my ($file, $profile) = @_;
	my $data = read_json_file($file);
	my $queries;
	if (ref $data->{'profiles'} eq 'HASH') {
		my $name = $profile;
		if (!defined $name || !length $name) {
			my @keys = sort keys %{ $data->{'profiles'} };
			die "jawnql_bench: --profile is required ($file has profiles: " . join(', ', @keys) . ")\n"
				if @keys > 1;
			$name = $keys[0];
		}
		my $p = $data->{'profiles'}{$name};
		die "jawnql_bench: unknown profile '$name' in $file\n" unless ref $p eq 'HASH';
		$queries = $p->{'queries'} || [];
	}
	elsif (ref $data->{'queries'} eq 'ARRAY') {
		$queries = $data->{'queries'};
	}
	else {
		die "jawnql_bench: $file has neither profiles nor queries\n";
	}
	return $queries;
}

sub measure {
	my (%args) = @_;
	my $source = $args{'db'};
	die "jawnql_bench: --db is required\n" unless defined $source && length $source;
	$source = abs_path($source) if -e $source;
	die "jawnql_bench: database not found: $source\n" unless -s $source;

	my $engine = $args{'engine'} || 'sqlite';
	die "jawnql_bench: engine '$engine' is not built yet (slice 1+); use --engine sqlite\n"
		unless $engine eq 'sqlite';

	my $queries_file = $args{'queries'} || File::Spec->catfile(repo_root(), 't', 'fixtures', 'jawnql-scorecard-queries.json');
	my $queries = load_query_profile($queries_file, $args{'profile'});
	my $repeat = defined $args{'repeat'} ? 0 + $args{'repeat'} : $DEFAULT_REPEAT;
	my $writes = defined $args{'writes'} ? 0 + $args{'writes'} : $DEFAULT_WRITES;
	my $label  = defined $args{'label'} && length $args{'label'} ? $args{'label'} : basename($source);

	my $workdir = $args{'workdir'};
	my $cleanup = 0;
	if (defined $workdir && length $workdir) {
		make_path($workdir) unless -d $workdir;
	}
	else {
		$workdir = tempdir('jawnql-bench-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	}
	my $copy = File::Spec->catfile($workdir, 'bench-' . safe_label($label) . '-' . $$ . '.db');

	my $source_sizes = source_sizes($source);
	my $journal_opts = copy_database($source, $copy);
	my $copy_bytes = file_bytes($copy);

	my $status_before = proc_status();
	my $io_before = proc_io();
	my $cpu_before = cpu_times_ms();
	my $wall_start = time();

	my $dbh = connect_db($copy);
	my $startup_t0 = time();
	{
		my $sth = $dbh->prepare('SELECT count(*) FROM sqlite_master');
		$sth->execute;
		$sth->fetchrow_array;
		$sth->finish;
	}
	my $startup_ms = (time() - $startup_t0) * 1000.0;

	# Match the source's journal/sync policy so the write benchmark measures the
	# same durability setting as the live database.
	if (defined $journal_opts->{'journal_mode'}
		&& $journal_opts->{'journal_mode'} =~ /\A(wal|delete|truncate|persist|memory)\z/) {
		eval { $dbh->do('PRAGMA journal_mode = ' . uc $journal_opts->{'journal_mode'}) };
	}
	if (defined $journal_opts->{'synchronous'}) {
		my $sync = 0 + $journal_opts->{'synchronous'};
		$sync = 2 if $sync < 0 || $sync > 3;
		eval { $dbh->do("PRAGMA synchronous = $sync") };
	}

	my $engine_version = eval { $dbh->sqlite_libversion };
	if (!defined $engine_version) {
		$engine_version = eval { $dbh->selectrow_array('SELECT sqlite_version()') };
	}

	my %storage = (
		%$source_sizes,
		checkpointed_bytes => $copy_bytes,
		page_size          => pragma_value($dbh, 'page_size'),
		page_count         => pragma_value($dbh, 'page_count'),
		freelist_count     => pragma_value($dbh, 'freelist_count'),
		journal_mode       => eval { $dbh->selectrow_array('PRAGMA journal_mode') },
		synchronous        => pragma_value($dbh, 'synchronous'),
		encoding           => eval { $dbh->selectrow_array('PRAGMA encoding') },
		user_version       => pragma_value($dbh, 'user_version'),
		schema             => schema_summary($dbh),
	);

	my $query_results = measure_read_queries($dbh, $queries, $repeat);
	my $write_results = $args{'no_writes'} ? { status => 'skipped' } : measure_writes($dbh, $writes);

	my $wal_after_writes = file_bytes("$copy-wal");
	my $db_bytes_after_writes = file_bytes($copy);
	my $dbh_disconnect = eval { $dbh->disconnect; 1 };

	my $wall_ms = (time() - $wall_start) * 1000.0;
	my $cpu_after = cpu_times_ms();
	my $status_after = proc_status();
	my $io_after = proc_io();

	my %power = (
		cpu_user_ms => $cpu_after->{'cpu_user_ms'} - $cpu_before->{'cpu_user_ms'},
		cpu_sys_ms  => $cpu_after->{'cpu_sys_ms'}  - $cpu_before->{'cpu_sys_ms'},
		cpu_ms      => $cpu_after->{'cpu_ms'}      - $cpu_before->{'cpu_ms'},
		wall_ms     => $wall_ms,
		fsyncs      => undef,
		fsync_note  => 'not instrumented without strace; SQLite commits fsync each transaction at the source synchronous level',
		wakeups     => undef,
		wakeup_note => 'no idle loop is started by this harness',
		network_bytes => 0,
	);
	for my $key (qw(voluntary_ctxt_switches nonvoluntary_ctxt_switches)) {
		if (defined $status_after->{$key} && defined $status_before->{$key}) {
			$power{$key} = $status_after->{$key} - $status_before->{$key};
		}
	}
	if (defined $io_after->{'write_bytes'} && defined $io_before->{'write_bytes'}) {
		$power{'disk_write_bytes'} = $io_after->{'write_bytes'} - $io_before->{'write_bytes'};
	}
	if (defined $io_after->{'syscw'} && defined $io_before->{'syscw'}) {
		$power{'disk_write_calls'} = $io_after->{'syscw'} - $io_before->{'syscw'};
	}

	my %memory = (
		rss_end_mb => defined $status_after->{'VmRSS_kb'} ? $status_after->{'VmRSS_kb'} / 1024.0 : undef,
		rss_peak_mb => defined $status_after->{'VmHWM_kb'} ? $status_after->{'VmHWM_kb'} / 1024.0 : undef,
		threads => $status_after->{'threads'},
	);

	my @query_names = sort keys %$query_results;
	my $error_count = scalar grep { ($query_results->{$_}{'status'} || '') eq 'error' } @query_names;
	my $skipped_count = scalar grep { ($query_results->{$_}{'status'} || '') eq 'skipped_missing_table' } @query_names;
	my $ok_count = scalar grep { ($query_results->{$_}{'status'} || '') eq 'ok' } @query_names;
	my @query_hashes = map {
		my $e = $query_results->{$_};
		{ name => $_, rows => $e->{'rows'}, result_sha256 => $e->{'result_sha256'} }
	} grep { ($query_results->{$_}{'status'} || '') eq 'ok' } @query_names;

	my $result = {
		schema         => $SCHEMA,
		engine         => $engine,
		engine_version => $engine_version,
		label          => $label,
		source_db      => $source,
		queries_file   => $queries_file,
		profile        => $args{'profile'},
		repeat         => $repeat,
		writes_ops     => $args{'no_writes'} ? undef : $writes,
		storage        => \%storage,
		startup_ms     => $startup_ms,
		queries        => $query_results,
		writes         => $write_results,
		power          => \%power,
		memory         => \%memory,
		correctness    => {
			queries_total => scalar @query_names,
			queries_ok    => $ok_count,
			queries_skipped => $skipped_count,
			queries_error => $error_count,
			errors        => $error_count,
			query_hashes  => \@query_hashes,
		},
		wal_bytes_after_writes => $wal_after_writes,
		checkpointed_bytes_after_writes => $db_bytes_after_writes,
	};

	if (!$args{'keep'}) {
		unlink $copy;
		unlink "$copy-wal", "$copy-shm";
	}

	return $result;
}

sub summary_human {
	my ($r) = @_;
	my @lines;
	push @lines, sprintf('%s [%s %s] %s', $r->{'label'}, $r->{'engine'},
		$r->{'engine_version'} // '?', $r->{'source_db'});
	my $s = $r->{'storage'};
	push @lines, sprintf('storage: checkpointed %.2f MB, WAL %.2f MB, page_size %s, tables %s indexes %s',
		($s->{'checkpointed_bytes'} || 0) / 1048576.0,
		($s->{'wal_bytes'} || 0) / 1048576.0,
		$s->{'page_size'} // '?', $s->{'schema'}{'tables'} // '?', $s->{'schema'}{'indexes'} // '?');
	push @lines, sprintf('startup: %.3f ms', $r->{'startup_ms'});
	for my $name (sort keys %{ $r->{'queries'} }) {
		my $q = $r->{'queries'}{$name};
		if (($q->{'status'} || '') eq 'ok') {
			push @lines, sprintf('query %-22s %-8s rows=%-5s p50=%.3f ms p95=%.3f ms',
				$name, $q->{'kind'}, $q->{'rows'}, $q->{'latency'}{'p50_ms'}, $q->{'latency'}{'p95_ms'});
		}
		else {
			push @lines, sprintf('query %-22s %s', $name, $q->{'status'} // 'error');
		}
	}
	my $w = $r->{'writes'};
	if (($w->{'status'} || '') eq 'ok') {
		push @lines, sprintf('writes: insert %.1f ops/s, update %.1f ops/s, delete %.1f ops/s, single commit p50 %.3f ms',
			$w->{'insert_ops_per_sec'} // 0, $w->{'update_ops_per_sec'} // 0,
			$w->{'delete_ops_per_sec'} // 0, $w->{'single_commit'}{'p50_ms'} // 0);
	}
	push @lines, sprintf('power: cpu %.1f ms, context switches %s, disk write %.2f MB, fsyncs n/a',
		$r->{'power'}{'cpu_ms'} // 0,
		defined $r->{'power'}{'voluntary_ctxt_switches'} ? $r->{'power'}{'voluntary_ctxt_switches'} : '?',
		($r->{'power'}{'disk_write_bytes'} // 0) / 1048576.0);
	push @lines, sprintf('memory: peak RSS %.1f MB, end RSS %.1f MB',
		$r->{'memory'}{'rss_peak_mb'} // 0, $r->{'memory'}{'rss_end_mb'} // 0);
	return join("\n", @lines) . "\n";
}

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
usage: perl scripts/jawnql_bench.pl --db PATH [options]

  --db PATH          database file to measure (measured on a fresh copy)
  --engine sqlite    engine under test (default sqlite; jawnql arrives in slice 1)
  --profile NAME     profile in the query fixture (house, code_index, memory_index)
  --queries FILE     query fixture (default t/fixtures/jawnql-scorecard-queries.json)
  --label NAME       result label (default the database basename)
  --repeat N         timed runs per query (default 25)
  --writes N         synthetic probe rows (default 500)
  --workdir DIR      directory for the working copy (default a temp dir)
  --keep             keep the working copy
  --no-writes        skip the write benchmark
  --json             print the JSON result only
  --help             this text
USAGE
	exit $code;
}

sub main {
	my %opt = (
		engine    => 'sqlite',
		repeat    => $DEFAULT_REPEAT,
		writes    => $DEFAULT_WRITES,
		json      => 0,
		keep      => 0,
		no_writes => 0,
		help      => 0,
	);
	GetOptions(
		'db=s'        => \$opt{'db'},
		'engine=s'    => \$opt{'engine'},
		'profile=s'   => \$opt{'profile'},
		'queries=s'   => \$opt{'queries'},
		'label=s'     => \$opt{'label'},
		'repeat=i'    => \$opt{'repeat'},
		'writes=i'    => \$opt{'writes'},
		'workdir=s'   => \$opt{'workdir'},
		'keep!'       => \$opt{'keep'},
		'no-writes!'  => \$opt{'no_writes'},
		'json!'       => \$opt{'json'},
		'help|h'      => \$opt{'help'},
	) or usage(2);
	usage(0) if $opt{'help'};
	usage(2) unless defined $opt{'db'} && length $opt{'db'};
	usage(2) if @ARGV;

	my $result = eval { measure(%opt) };
	if ($@) {
		print STDERR $@;
		exit 2;
	}
	if ($opt{'json'}) {
		print json_codec()->encode($result), "\n";
	}
	else {
		print summary_human($result);
	}
	exit 0;
}

main() unless caller;
1;
