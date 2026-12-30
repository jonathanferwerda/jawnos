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
our $COMPRESS_SCHEMA = 'jawnql-compress-profile/1';
our $COLD_SCHEMA    = 'jawnql-cold-profile/1';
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

sub find_exe {
	my ($name) = @_;
	return undef unless defined $ENV{'PATH'} && length $ENV{'PATH'};
	for my $dir (split /:/, $ENV{'PATH'}) {
		next unless length $dir;
		my $candidate = File::Spec->catfile($dir, $name);
		return $candidate if -f $candidate && -x $candidate;
	}
	return undef;
}

sub zstd_version {
	my ($zstd) = @_;
	return undef unless defined $zstd;
	my $pid = open my $fh, '-|', $zstd, '--version';
	return undef unless defined $pid;
	local $/;
	my $out = <$fh>;
	close $fh;
	return undef if (($? >> 8) != 0) || !defined $out;
	my ($version) = $out =~ /v(\d+\.\d+\.\d+)/;
	return $version;
}

sub compress_block {
	my ($bytes, $level, $zstd, $workdir, $tag) = @_;
	return undef if !defined $zstd || !defined $bytes || !length $bytes;
	my $input = File::Spec->catfile($workdir, 'jawnql-cz-' . safe_label($tag) . "-$$.in");
	open my $fh, '>:raw', $input or die "jawnql_bench: cannot write $input: $!\n";
	print $fh $bytes;
	close $fh or die "jawnql_bench: cannot close $input: $!\n";
	my $t0 = time();
	my $pid = open my $pipe, '-|', $zstd, '-q', '-c', "-$level", $input;
	if (!defined $pid) {
		unlink $input;
		die "jawnql_bench: cannot run $zstd: $!\n";
	}
	local $/;
	my $compressed = <$pipe>;
	close $pipe;
	my $exit = $? >> 8;
	my $ms = (time() - $t0) * 1000.0;
	unlink $input;
	die "jawnql_bench: zstd -$level exited $exit\n" if $exit != 0;
	$compressed = '' unless defined $compressed;
	my $raw = length $bytes;
	my $stored = length $compressed;
	return {
		raw_bytes        => $raw,
		compressed_bytes => $stored,
		ratio            => $raw > 0 ? $stored / $raw : undef,
		savings          => $raw > 0 ? 1 - ($stored / $raw) : undef,
		ms               => $ms,
		mb_per_s         => $ms > 0 ? ($raw / 1048576.0) / ($ms / 1000.0) : undef,
	};
}

sub read_page_bytes {
	my ($path, $page_size, $pagenos) = @_;
	open my $fh, '<:raw', $path or die "jawnql_bench: cannot read $path: $!\n";
	my $bytes = '';
	for my $page (@$pagenos) {
		next unless defined $page && $page > 0;
		seek($fh, ($page - 1) * $page_size, 0);
		my $chunk;
		my $n = read($fh, $chunk, $page_size);
		$bytes .= $chunk if defined $n && $n > 0;
	}
	close $fh;
	return $bytes;
}

sub sample_list {
	my ($list, $limit) = @_;
	my @items = @$list;
	return [] unless @items;
	return \@items if !defined $limit || $limit <= 0 || @items <= $limit;
	my $n = scalar @items;
	my @out;
	for my $i (0 .. $limit - 1) {
		push @out, $items[int($i * $n / $limit)];
	}
	return \@out;
}

my %COLD_COLLECTION = map { $_ => 1 } qw(
	continent mcp_calls where_calls window_events power_sample power_bucket
	webui_latency agent_step clothesline_hangs clothesline_opens usage_sessions
	warehouse appointments_daily ai_spend
);
my %HOT_COLLECTION = map { $_ => 1 } qw(
	appointments appts settings websockets cache meta devices options tickets
);

sub collection_policy_class {
	my ($name) = @_;
	my $text = defined $name ? $name : '';
	if ($text =~ /(?:_fts(?:_data|_idx|_content|_docsize|_config)?\z|_fts_)/i) {
		return ('fts', 'postings (slice 5)');
	}
	my $target = $text;
	if ($text =~ /\A(?:idx\d*_|sqlite_autoindex_)([A-Za-z0-9_]+)/) {
		$target = $1;
	}
	for my $cold (sort keys %COLD_COLLECTION) {
		return ('cold', 'cold') if $target =~ /\A\Q$cold\E/;
	}
	for my $hot (sort keys %HOT_COLLECTION) {
		return ('hot', 'hot') if $target =~ /\A\Q$hot\E/;
	}
	return ('warm', 'warm');
}

sub compress_recommendation {
	my ($class, $ratio1, $ratio3) = @_;
	return 'none (postings policy, slice 5)' if $class eq 'fts';
	my @ratios = grep { defined } ($ratio1, $ratio3);
	return 'none' unless @ratios;
	my ($best) = sort { $a <=> $b } @ratios;
	return 'none' if (1 - $best) < 0.125 - 1e-9;
	return 'zstd:3' if $class eq 'cold';
	return 'zstd:1';
}

sub annotate_compress {
	my ($class, $block1, $block3) = @_;
	my $r1 = defined $block1 && defined $block1->{'ratio'} ? $block1->{'ratio'} : undef;
	my $r3 = defined $block3 && defined $block3->{'ratio'} ? $block3->{'ratio'} : undef;
	my $met = defined $r1 && $r1 <= 0.875 - 1e-9 || defined $r3 && $r3 <= 0.875 - 1e-9;
	return {
		zstd1              => $block1,
		zstd3              => $block3,
		lz4                => undef,
		lz4_note           => 'lz4 codec not installed on the measuring host',
		threshold_permille => 125,
		min_savings        => 0.125,
		threshold_met      => $met ? JSON::PP::true : JSON::PP::false,
		recommended_codec  => compress_recommendation($class, $r1, $r3),
	};
}

sub compress_profile {
	my (%args) = @_;
	my $source = $args{'db'};
	die "jawnql_bench: --db is required\n" unless defined $source && length $source;
	$source = abs_path($source) if -e $source;
	die "jawnql_bench: database not found: $source\n" unless -s $source;

	my $zstd = find_exe('zstd');
	my $page_limit = defined $args{'pages'} ? 0 + $args{'pages'} : 48;
	my $db_pages = defined $args{'db_pages'} ? 0 + $args{'db_pages'} : 128;
	my $value_limit = defined $args{'values'} ? 0 + $args{'values'} : 100;
	my $value_bytes_cap = defined $args{'value_bytes_cap'} ? 0 + $args{'value_bytes_cap'} : 262144;
	my $collection_limit = defined $args{'collections'} ? 0 + $args{'collections'} : 25;
	my $label = defined $args{'label'} && length $args{'label'} ? $args{'label'} : basename($source);

	my $result = {
		schema             => $COMPRESS_SCHEMA,
		label              => $label,
		source_db          => $source,
		status             => 'ok',
		threshold_permille => 125,
		min_savings        => 0.125,
		levels             => [1, 3],
		collections        => {},
		overflow_columns   => [],
		lz4                => undef,
		lz4_note           => 'lz4 codec not installed; measure lz4 before enabling it for hot pages',
	};
	if (!defined $zstd) {
		$result->{'status'} = 'zstd_missing';
		$result->{'note'} = 'zstd CLI not found; compression ratios were not measured';
		return $result;
	}
	$result->{'zstd_version'} = zstd_version($zstd);

	my $workdir = $args{'workdir'};
	if (defined $workdir && length $workdir) {
		make_path($workdir) unless -d $workdir;
	}
	else {
		$workdir = tempdir('jawnql-compress-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	}
	my $copy = File::Spec->catfile($workdir, 'compress-' . safe_label($label) . '-' . $$ . '.db');
	copy_database($source, $copy);

	my $dbh = connect_db($copy);
	my $page_size = pragma_value($dbh, 'page_size');
	my $page_count = pragma_value($dbh, 'page_count');
	$result->{'page_size'} = $page_size;
	$result->{'page_count'} = $page_count;

	if ($page_size && $page_count) {
		my @all_pages = (1 .. $page_count);
		my $sample = sample_list(\@all_pages, $db_pages);
		my $bytes = read_page_bytes($copy, $page_size, $sample);
		my $b1 = compress_block($bytes, 1, $zstd, $workdir, "$label-db-1");
		my $b3 = compress_block($bytes, 3, $zstd, $workdir, "$label-db-3");
		$result->{'database_sample'} = {
			sample_pages => scalar @$sample,
			raw_bytes    => length $bytes,
			zstd1        => $b1,
			zstd3        => $b3,
			recommended_codec => compress_recommendation('warm',
				$b1 && $b1->{'ratio'}, $b3 && $b3->{'ratio'}),
		};
	}

	my $collections = eval {
		$dbh->selectall_arrayref(
			'SELECT name, count(*) AS pages, sum(pgsize) AS bytes FROM dbstat GROUP BY name ORDER BY bytes DESC',
			{ Slice => {} });
	};
	if (!$collections || ref $collections ne 'ARRAY') {
		$result->{'status'} = 'dbstat_unavailable';
		$result->{'note'} = 'SQLite dbstat is not available; per-collection ratios were not measured';
		eval { $dbh->disconnect };
		unlink $copy, "$copy-wal", "$copy-shm" unless $args{'keep'};
		return $result;
	}
	my @top = grep { ($_->{'bytes'} || 0) >= 8192 } @$collections;
	@top = @top[0 .. ($collection_limit - 1)] if @top > $collection_limit;
	for my $coll (@top) {
		my $name = $coll->{'name'};
		next unless defined $name && length $name;
		my ($class, $ownership) = collection_policy_class($name);
		my $pg_sth = $dbh->prepare('SELECT pageno FROM dbstat WHERE name = ? ORDER BY pageno');
		$pg_sth->execute($name);
		my @pagenos = map { $_->[0] } @{ $pg_sth->fetchall_arrayref };
		$pg_sth->finish;
		my $sample = sample_list(\@pagenos, $page_limit);
		my $bytes = read_page_bytes($copy, $page_size, $sample);
		next unless length $bytes;
		my $b1 = compress_block($bytes, 1, $zstd, $workdir, "$label-$name-1");
		my $b3 = compress_block($bytes, 3, $zstd, $workdir, "$label-$name-3");
		my $info = annotate_compress($class, $b1, $b3);
		$info->{'pages'}        = 0 + ($coll->{'pages'} || 0);
		$info->{'bytes'}        = 0 + ($coll->{'bytes'} || 0);
		$info->{'sample_pages'} = scalar @$sample;
		$info->{'sample_bytes'} = length $bytes;
		$info->{'class'}        = $class;
		$info->{'ownership'}    = $ownership;
		$result->{'collections'}{$name} = $info;
	}

	my $tables = eval {
		$dbh->selectall_arrayref(
			"SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND sql NOT LIKE 'CREATE VIRTUAL%'",
			{ Slice => {} });
	} || [];
	my $column_budget = 20;
	my @overflow;
	for my $trow (@$tables) {
		last if $column_budget <= 0;
		my $table = $trow->{'name'};
		next unless defined $table && $table =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
		next if $table =~ /_fts_(?:data|idx|content|docsize|config)\z/;
		my $cols = eval { $dbh->selectall_arrayref("PRAGMA table_info(\"$table\")", { Slice => {} }) } || [];
		for my $col (@$cols) {
			last if $column_budget <= 0;
			my $type = uc($col->{'type'} // '');
			next unless $type =~ /\A(?:LONGTEXT|BLOB)\z/;
			my $cname = $col->{'name'};
			next unless defined $cname && $cname =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
			$column_budget--;
			my $sql = sprintf('SELECT "%s" FROM "%s" WHERE "%s" IS NOT NULL AND typeof("%s") IN (\'text\',\'blob\') AND length("%s") >= 256 LIMIT %d',
				$cname, $table, $cname, $cname, $cname, $value_limit);
			my $values = eval { $dbh->selectcol_arrayref($sql) };
			next if !$values || !@$values;
			my $buf = '';
			my $count = 0;
			for my $val (@$values) {
				next unless defined $val && length($val) >= 256;
				last if length($buf) >= $value_bytes_cap;
				$buf .= pack('V', length $val) . $val;
				$count++;
			}
			next unless length $buf;
			my $b1 = compress_block($buf, 1, $zstd, $workdir, "$label-ovf-$table-$cname-1");
			my $b3 = compress_block($buf, 3, $zstd, $workdir, "$label-ovf-$table-$cname-3");
			my $info = annotate_compress('overflow', $b1, $b3);
			$info->{'table'}        = $table;
			$info->{'column'}       = $cname;
			$info->{'values'}       = $count;
			$info->{'sample_bytes'} = length $buf;
			push @overflow, $info;
		}
	}
	$result->{'overflow_columns'} = \@overflow;

	my ($measured, $met, $ov_measured, $ov_met) = (0, 0, 0, 0);
	my %recommendations;
	for my $name (sort keys %{ $result->{'collections'} }) {
		my $c = $result->{'collections'}{$name};
		$measured++;
		$met++ if $c->{'threshold_met'};
		$recommendations{$c->{'recommended_codec'}}++;
	}
	for my $o (@overflow) {
		$ov_measured++;
		$ov_met++ if $o->{'threshold_met'};
		$recommendations{$o->{'recommended_codec'}}++;
	}
	$result->{'summary'} = {
		collections_measured        => $measured,
		collections_threshold_met   => $met,
		overflow_columns_measured   => $ov_measured,
		overflow_columns_threshold_met => $ov_met,
		collection_recommendations  => \%recommendations,
		threshold_permille          => 125,
		min_savings                 => 0.125,
	};

	eval { $dbh->disconnect };
	if (!$args{'keep'}) {
		unlink $copy, "$copy-wal", "$copy-shm";
	}
	return $result;
}

# The cold columnar profile (slice 8b, job 00000884): the append-only
# collections the operator measurement named, measured by the crate's own
# `jawnql-cold` measure example on a read-only copy of the database. Nothing
# is enabled live by this; it records storage ratio, chosen encodings,
# projection scan and zone-map pruning as JSON (`jawnql-cold-profile/1`).
my @COLD_DEFAULT_COLLECTIONS = qw(
	window_events webui_latency power_bucket power_sample continent agent_step mcp_calls where_calls
);

# Column names whose encoding detail is never written out (house identity /
# credential columns stay out of the scorecard; the aggregate bytes include
# every column).
my $COLD_SENSITIVE_COL = qr/(?:credential|secret|token|passw|signatorial|identity|pubkey|privkey|email|phone|mac|device|user|home|password)/i;

sub cold_export_kind {
	my ($declared) = @_;
	my $t = uc(defined $declared ? $declared : '');
	return 0 if $t =~ /INT/;
	return 1 if $t =~ /REAL|FLOA|DOUB|NUM|DEC/;
	return 2;
}

# Write the JQCOLDEXP1 export container that
# engine/crates/jawnql-cold/examples/measure.rs reads: one table at a time,
# its columns (name + kind), then per row a present byte and a tagged value
# (0 Int i64, 1 Float f64, 2 Text UTF-8). Values are classified by their
# stored text (`INTEGER` column or integer text -> Int, real text -> Float,
# anything else -> Text), so numeric telemetry stored as TEXT stays Text as
# it is in SQLite. The file lives only in the throwaway workdir.
sub write_cold_export {
	my ($dbh, $path, $names, $row_cap) = @_;
	require Encode;
	my @tables;
	for my $name (@$names) {
		my $q = '"' . ($name =~ s/"/""/gr) . '"';
		my $count = eval { $dbh->selectrow_array("SELECT COUNT(*) FROM $q") };
		next unless defined $count && $count > 0;
		my $cols = $dbh->selectall_arrayref("PRAGMA table_info($q) ") || [];
		my $sql = "SELECT * FROM $q";
		$sql .= ' LIMIT ' . (0 + $row_cap) if $row_cap && $row_cap > 0;
		my $rows = $dbh->selectall_arrayref($sql) || [];
		push @tables, { name => $name, cols => $cols, rows => $rows };
	}
	open my $fh, '>:raw', $path or die "jawnql_bench: cannot write $path: $!\n";
	print $fh 'JQCOLDEXP1', pack('V', scalar @tables);
	for my $t (@tables) {
		my @cols = @{ $t->{'cols'} };
		my @kinds;
		for my $i (0 .. $#cols) {
			my $declared = cold_export_kind($cols[$i][2]);
			my $kind = $declared;
			if ($declared == 0 || $declared == 1) {
				my ($all_int, $all_num) = (1, 1);
				for my $row (@{ $t->{'rows'} }) {
					my $v = $row->[$i];
					next unless defined $v;
					my $s = $v;
					$all_int = 0 unless $s =~ /\A[-+]?(?:0|[1-9]\d{0,17})\z/;
					$all_num = 0 unless $s =~ /\A[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/;
				}
				$kind = $all_int ? 0 : ($all_num ? 1 : 2);
			}
			push @kinds, $kind;
		}
		my $name_bytes = Encode::encode('UTF-8', $t->{'name'});
		print $fh pack('V', length $name_bytes), $name_bytes;
		print $fh pack('V', scalar @cols);
		for my $i (0 .. $#cols) {
			my $b = Encode::encode('UTF-8', $cols[$i][1]);
			print $fh pack('V', length $b), $b, pack('C', $kinds[$i]);
		}
		print $fh pack('Q<', scalar @{ $t->{'rows'} });
		for my $row (@{ $t->{'rows'} }) {
			for my $i (0 .. $#cols) {
				my $v = $row->[$i];
				if (!defined $v) { print $fh pack('C', 0); next }
				my $kind = $kinds[$i];
				if ($kind == 0) {
					print $fh pack('C', 1), pack('C', 0), pack('q<', 0 + $v);
					next;
				}
				if ($kind == 1) {
					print $fh pack('C', 1), pack('C', 1), pack('d<', 0 + $v);
					next;
				}
				my $s = $v;
				$s = Encode::encode('UTF-8', $s) if utf8::is_utf8($s);
				print $fh pack('C', 1), pack('C', 2), pack('V', length $s), $s;
			}
		}
	}
	close $fh;
	return scalar @tables;
}

sub parse_cold_measure {
	my ($text) = @_;
	my %tables;
	my $cur;
	for my $line (split /\r?\n/, defined $text ? $text : '') {
		if ($line =~ /^=== cold-measure: (.+) ===$/) {
			$cur = $1;
			$tables{$cur} ||= {};
			next;
		}
		next unless defined $cur;
		while ($line =~ /([A-Za-z_][A-Za-z0-9_]*)=(\S+)/g) {
			$tables{$cur}{$1} = $2;
		}
	}
	return \%tables;
}

sub cold_recommendation {
	my ($c) = @_;
	return 'do_not_enable' if ($c->{'rows'} // 0) < 1000;
	return ($c->{'cold_over_plain'} // 1) <= 0.875 ? 'enable_candidate' : 'defer';
}

sub cold_collection_result {
	my ($raw) = @_;
	my %enc;
	if (defined $raw->{'encodings'}) {
		for my $pair (split /,/, $raw->{'encodings'}) {
			my ($col, $enc) = split /:/, $pair, 2;
			next unless defined $col && length $col && defined $enc && length $enc;
			my $key = $col =~ $COLD_SENSITIVE_COL ? '[redacted]' : $col;
			$enc{$key} = $enc;
		}
	}
	my $c = {
		rows                           => 0 + ($raw->{'rows'} // 0),
		cols                           => 0 + ($raw->{'cols'} // 0),
		null_cells                     => 0 + ($raw->{'null_cells'} // 0),
		plain_payload_bytes            => 0 + ($raw->{'plain_payload_bytes'} // 0),
		cold_payload_bytes             => 0 + ($raw->{'cold_payload_bytes'} // 0),
		cold_over_plain                => 0 + ($raw->{'payload_cold_over_plain'} // 1),
		saved_pct                      => 0 + ($raw->{'saved_pct'} // 0),
		segment_serialized_bytes       => 0 + ($raw->{'segment_serialized_bytes'} // 0),
		encodings                      => \%enc,
		scan_full_ms                   => 0 + ($raw->{'scan_full_ms'} // 0),
		scan_full_rows                 => 0 + ($raw->{'scan_full_rows'} // 0),
		scan_full_segments             => 0 + ($raw->{'scan_full_segments'} // 0),
		scan_projected_ms              => 0 + ($raw->{'scan_projected_ms'} // 0),
		scan_projected_rows            => 0 + ($raw->{'scan_projected_rows'} // 0),
		scan_projected_segments        => 0 + ($raw->{'scan_projected_segments'} // 0),
		scan_pruned_ms                 => 0 + ($raw->{'scan_pruned_ms'} // 0),
		pruned_via                     => $raw->{'pruned_via'} // 'none',
		pruned_rows                    => 0 + ($raw->{'pruned_rows'} // 0),
		pruned_segments                => 0 + ($raw->{'pruned_segments'} // 0),
	};
	$c->{'recommendation'} = cold_recommendation($c);
	return $c;
}

sub cold_profile {
	my (%args) = @_;
	my $source = $args{'db'};
	die "jawnql_bench: --db is required\n" unless defined $source && length $source;
	$source = abs_path($source) if -e $source;
	die "jawnql_bench: database not found: $source\n" unless -s $source;
	my $label = defined $args{'label'} && length $args{'label'} ? $args{'label'} : basename($source);
	my $row_cap = defined $args{'rows'} ? 0 + $args{'rows'} : 0;
	my @wanted = ref $args{'collections'} eq 'ARRAY' && @{ $args{'collections'} }
		? @{ $args{'collections'} } : @COLD_DEFAULT_COLLECTIONS;
	my $result = {
		schema             => $COLD_SCHEMA,
		label              => $label,
		source_db          => $source,
		status             => 'ok',
		threshold_permille => 125,
		min_savings        => 0.125,
		row_cap            => $row_cap,
		collections        => {},
		note               => 'debug/unoptimized measure example; absolute ms are conservative, projection savings and segments decoded are the robust signal; nothing is enabled live',
	};
	my $cargo = $args{'cargo'};
	if (!defined $cargo || !length $cargo) {
		$cargo = $ENV{'CARGO'};
		$cargo = find_exe('cargo') if !defined $cargo || !length $cargo;
		if ((!defined $cargo || !length $cargo) && defined $ENV{'HOME'}
			&& -x File::Spec->catfile($ENV{'HOME'}, '.cargo', 'bin', 'cargo')) {
			$cargo = File::Spec->catfile($ENV{'HOME'}, '.cargo', 'bin', 'cargo');
		}
	}
	if (!defined $cargo || !length $cargo) {
		$result->{'status'} = 'cargo_missing';
		$result->{'note'} = 'no cargo toolchain; the cold measure example was not run';
		return $result;
	}
	my $workdir = $args{'workdir'};
	if (defined $workdir && length $workdir) { make_path($workdir) unless -d $workdir }
	else { $workdir = tempdir('jawnql-cold-XXXXXX', TMPDIR => 1, CLEANUP => 1) }
	my $copy = File::Spec->catfile($workdir, 'cold-' . safe_label($label) . '-' . $$ . '.db');
	copy_database($source, $copy);
	my $dbh = connect_db($copy);
	my %exists = map { $_ => 1 } @{ $dbh->selectcol_arrayref("SELECT name FROM sqlite_master WHERE type='table'") || [] };
	my @use = grep { $exists{$_} } @wanted;
	my @missing = grep { !$exists{$_} } @wanted;
	$result->{'missing_collections'} = \@missing;
	if (!@use) {
		$result->{'status'} = 'no_collections';
		$result->{'note'} = 'none of the requested collections exist in this database';
		eval { $dbh->disconnect };
		unlink $copy unless $args{'keep'};
		return $result;
	}
	my $export = File::Spec->catfile($workdir, 'cold-' . safe_label($label) . '-' . $$ . '.exp');
	write_cold_export($dbh, $export, \@use, $row_cap);
	eval { $dbh->disconnect };
	my $root = repo_root();
	my $manifest = File::Spec->catfile($root, 'engine', 'Cargo.toml');
	my @cmd = ($cargo, 'run', '--offline', '--quiet', '--manifest-path', $manifest,
		'-p', 'jawnql-cold', '--example', 'measure', '--', $export);
	my $out = '';
	my $pid = open my $fh, '-|', @cmd;
	if (!defined $pid) {
		$result->{'status'} = 'measure_failed';
		$result->{'note'} = "cannot run cargo: $!";
		unlink $export unless $args{'keep'};
		unlink $copy unless $args{'keep'};
		return $result;
	}
	{ local $/; $out = <$fh>; }
	close $fh;
	my $exit = $? >> 8;
	unlink $export unless $args{'keep'};
	unlink $copy, "$copy-wal", "$copy-shm" unless $args{'keep'};
	my $parsed = parse_cold_measure($out);
	if ($exit != 0 && !%$parsed) {
		$result->{'status'} = 'measure_failed';
		$result->{'error'} = substr(defined $out ? $out : '', 0, 400);
		return $result;
	}
	for my $name (@use) {
		next unless exists $parsed->{$name};
		$result->{'collections'}{$name} = cold_collection_result($parsed->{$name});
	}
	my @measured = values %{ $result->{'collections'} };
	my $over_threshold = scalar(grep { ($_->{'cold_over_plain'} // 1) <= 0.875 } @measured);
	my $candidates = scalar(grep { ($_->{'recommendation'} // '') eq 'enable_candidate' } @measured);
	$result->{'summary'} = {
		collections_measured  => scalar @measured,
		collections_threshold_met => $over_threshold,
		enable_candidates     => $candidates,
	};
	return $result;
}

sub summary_cold_human {
	my ($r) = @_;
	my @lines;
	push @lines, sprintf('cold columnar profile [%s] %s', $r->{'label'}, $r->{'source_db'});
	if (($r->{'status'} // '') ne 'ok') {
		push @lines, 'status: ' . $r->{'status'} . (defined $r->{'note'} ? ' - ' . $r->{'note'} : '');
		return join("\n", @lines) . "\n";
	}
	for my $name (sort keys %{ $r->{'collections'} }) {
		my $c = $r->{'collections'}{$name};
		push @lines, sprintf('  %-16s rows=%-8s cold/plain=%.4f saved=%.1f%% scan full=%.2fms proj=%.2fms pruned=%.4fms (%d segs) -> %s',
			$name, $c->{'rows'}, $c->{'cold_over_plain'}, $c->{'saved_pct'},
			$c->{'scan_full_ms'}, $c->{'scan_projected_ms'}, $c->{'scan_pruned_ms'},
			$c->{'pruned_segments'}, $c->{'recommendation'});
	}
	my $s = $r->{'summary'} || {};
	push @lines, sprintf('collections: %d measured, %d meet >=12.5%% savings, %d enable candidates',
		$s->{'collections_measured'} // 0, $s->{'collections_threshold_met'} // 0,
		$s->{'enable_candidates'} // 0);
	return join("\n", @lines) . "\n";
}

sub summary_compress_human {
	my ($r) = @_;
	my @lines;
	push @lines, sprintf('compression policy [%s] %s', $r->{'label'}, $r->{'source_db'});
	if (($r->{'status'} // '') ne 'ok') {
		push @lines, 'status: ' . $r->{'status'} . (defined $r->{'note'} ? ' - ' . $r->{'note'} : '');
		return join("\n", @lines) . "\n";
	}
	push @lines, sprintf('zstd %s, threshold %d permille (%.1f%% savings), levels %s',
		$r->{'zstd_version'} // '?', $r->{'threshold_permille'},
		100 * ($r->{'min_savings'} // 0), join(',', @{ $r->{'levels'} || [] }));
	if (my $db = $r->{'database_sample'}) {
		push @lines, sprintf('database sample: %d pages, %d bytes, zstd1=%.3f, zstd3=%.3f -> %s',
			$db->{'sample_pages'}, $db->{'raw_bytes'},
			$db->{'zstd1'}{'ratio'} // 0, $db->{'zstd3'}{'ratio'} // 0,
			$db->{'recommended_codec'});
	}
	for my $name (sort keys %{ $r->{'collections'} }) {
		my $c = $r->{'collections'}{$name};
		push @lines, sprintf('  %-28s %-6s pages=%-6s bytes=%-9s zstd1=%.3f zstd3=%.3f savings=%.1f%% -> %s',
			$name, $c->{'class'}, $c->{'pages'}, $c->{'bytes'},
			$c->{'zstd1'}{'ratio'} // 0, $c->{'zstd3'}{'ratio'} // 0,
			100 * ($c->{'zstd1'}{'savings'} // 0), $c->{'recommended_codec'});
	}
	my $s = $r->{'summary'} || {};
	push @lines, sprintf('overflow columns: %d measured, %d meet >=12.5%%; collections: %d/%d meet',
		$s->{'overflow_columns_measured'} // 0, $s->{'overflow_columns_threshold_met'} // 0,
		$s->{'collections_threshold_met'} // 0, $s->{'collections_measured'} // 0);
	return join("\n", @lines) . "\n";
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
  --compress-profile run the per-collection compression policy probe
  --compress-pages N pages sampled per collection (default 48)
  --compress-db-pages N pages sampled across the database (default 128)
  --compress-values N values sampled per overflow column (default 100)
  --compress-collections N collections measured (default 25)
  --cold-profile         measure cold columnar segments on the append-only collections
  --cold-collections A,B collections to measure (default window_events,webui_latency,power_bucket,power_sample,continent,agent_step,mcp_calls,where_calls)
  --cold-rows N          export at most N rows per collection (0 = all rows)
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
		compress_profile => 0,
		cold_profile => 0,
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
		'compress-profile!' => \$opt{'compress_profile'},
		'compress-pages=i'  => \$opt{'compress_pages'},
		'compress-db-pages=i' => \$opt{'compress_db_pages'},
		'compress-values=i' => \$opt{'compress_values'},
		'compress-collections=i' => \$opt{'compress_collections'},
		'cold-profile!' => \$opt{'cold_profile'},
		'cold-collections=s' => \$opt{'cold_collections'},
		'cold-rows=i' => \$opt{'cold_rows'},
		'help|h'      => \$opt{'help'},
	) or usage(2);
	usage(0) if $opt{'help'};
	usage(2) unless defined $opt{'db'} && length $opt{'db'};
	usage(2) if @ARGV;

	if ($opt{'cold_profile'}) {
		my @colls = (defined $opt{'cold_collections'} && length $opt{'cold_collections'})
			? grep { length $_ } split /,/, $opt{'cold_collections'} : ();
		my $cold = eval {
			cold_profile(
				db          => $opt{'db'},
				label       => $opt{'label'},
				collections => \@colls,
				rows        => $opt{'cold_rows'},
				workdir     => $opt{'workdir'},
				keep        => $opt{'keep'},
			);
		};
		if ($@) {
			print STDERR $@;
			exit 2;
		}
		if ($opt{'json'}) {
			print json_codec()->encode($cold), "\n";
		}
		else {
			print summary_cold_human($cold);
		}
		exit 0;
	}

	if ($opt{'compress_profile'}) {
		my $comp = eval {
			compress_profile(
				db          => $opt{'db'},
				label       => $opt{'label'},
				pages       => $opt{'compress_pages'},
				db_pages    => $opt{'compress_db_pages'},
				values      => $opt{'compress_values'},
				collections => $opt{'compress_collections'},
				workdir     => $opt{'workdir'},
				keep        => $opt{'keep'},
			);
		};
		if ($@) {
			print STDERR $@;
			exit 2;
		}
		if ($opt{'json'}) {
			print json_codec()->encode($comp), "\n";
		}
		else {
			print summary_compress_human($comp);
		}
		exit 0;
	}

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
