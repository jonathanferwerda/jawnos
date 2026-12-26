#!/usr/bin/perl
# power_log_retention.pl - roll up and age out the battery/power log.
#
#   perl scripts/power_log_retention.pl                    (dry run)
#   perl scripts/power_log_retention.pl --apply
#   perl scripts/power_log_retention.pl --db PATH --apply
#
# The live tree runs the same pass hourly from perl/jobs.pl (power log rollup),
# so a phone without the systemd timer still gets it. This script is the
# stopped-tree path db_maintenance.pl calls, and an ops entry for a hand run.
#
# Tiers: raw power_sample 7 days, 15m buckets 30 days, 1h buckets 90 days,
# 6h buckets 1 year. Coarser tiers are built from the finer rows before any
# delete; the delete only removes a tier after the coarser pass ran, and the
# coarsen step never rewrites an older target from a partial set of finer rows.
# Dry run by default; --apply is required to change the database.
use strict;
use warnings;
no warnings 'once';

use FindBin;
use DBI;
use Getopt::Long qw(GetOptionsFromArray);
use Mojo::JSON qw(encode_json decode_json);
use Time::HiRes qw(time);

my $ROOT = "$FindBin::Bin/..";
chdir $ROOT or die "cannot find the jawnos root: $!";
require "$ROOT/lib/JawnOS/Domain/PowerLog.pm";

sub usage {
	print <<'TEXT';
power_log_retention.pl - roll up and prune the battery/power log

  --apply       write the rollups and deletes (default is a dry run)
  --dry-run     report the plan only (default)
  --db PATH     database to use (default database/jawnos.db)
  --json        print one JSON object
  --help        this text

Tiers: raw 7 days, 15m 30 days, 1h 90 days, 6h 1 year (no tier older than a
year). The live tree runs this hourly in perl/jobs.pl; this form is for a
stopped tree and db_maintenance.pl.
TEXT
}

sub connect_db {
	my ($db) = @_;
	return DBI->connect("dbi:SQLite:dbname=$db", '', '', {
		RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_busy_timeout => 30000,
	});
}

sub table_exists {
	my ($dbh, $name) = @_;
	my $count = $dbh->selectrow_array("select count(*) from sqlite_master where type = 'table' and name = ?", undef, $name);
	return $count ? 1 : 0;
}

sub upsert_bucket {
	my ($dbh, $b, $now) = @_;
	$b->{'server_time'} = $now unless defined $b->{'server_time'} && length($b->{'server_time'} // '');
	$b->{'ost'} = $now unless defined $b->{'ost'} && length($b->{'ost'} // '');
	$b->{'uuid'} = &subs::power_log_bucket_uuid($b->{'device'}, $b->{'tier'}, $b->{'bucket_start'})
		unless defined $b->{'uuid'} && length($b->{'uuid'} // '');
	my @cols = @subs::POWER_LOG_BUCKET_COLS;
	my $sql = 'insert or replace into power_bucket (' . join(', ', @cols) . ') values ('
		. join(', ', ('?') x scalar(@cols)) . ')';
	$dbh->do($sql, undef, map { $b->{$_} } @cols);
	return 1;
}

sub read_buckets {
	my ($dbh, $device, $tier) = @_;
	return $dbh->selectall_arrayref(
		'select * from power_bucket where device = ? and tier = ? order by cast(bucket_start as integer) asc',
		{ Slice => {} }, $device, $tier
	);
}

sub run_rollup {
	my ($dbh, $now, $apply) = @_;
	my (%devices, $raw_rows, $built);
	foreach my $q ( 'select distinct device from power_sample', 'select distinct device from power_bucket', 'select distinct device from webui_latency' ) {
		my $rows = $dbh->selectall_arrayref($q, { Slice => {} });
		foreach my $r ( @{$rows} ) {
			$devices{$r->{'device'}} = 1 if defined $r->{'device'} && length $r->{'device'};
		}
	}
	foreach my $device ( sort keys %devices ) {
		my $samples = $dbh->selectall_arrayref(
			'select * from power_sample where device = ? order by cast(at as integer) asc',
			{ Slice => {} }, $device
		);
		$raw_rows += scalar @{$samples};
		my $first = @{$samples} ? &subs::power_log_build_buckets($samples, '15m', now => $now) : [];
		my $latency = $dbh->selectall_arrayref(
			'select * from webui_latency where device = ? order by cast(at as integer) asc',
			{ Slice => {} }, $device
		);
		$first = &subs::power_log_attach_latency($first, $latency, '15m', now => $now) if scalar @{$latency};
		if ($apply) {
			&upsert_bucket($dbh, $_, $now) for @{$first};
		}
		else {
			$built += scalar @{$first};
		}
		if ($apply) {
			my $finer = &read_buckets($dbh, $device, '15m');
			my $coarser = @{$finer} ? &subs::power_log_coarsen_buckets($finer, '1h', now => $now) : [];
			&upsert_bucket($dbh, $_, $now) for @{$coarser};
			$built += scalar @{$coarser};
			$finer = &read_buckets($dbh, $device, '1h');
			$coarser = @{$finer} ? &subs::power_log_coarsen_buckets($finer, '6h', now => $now) : [];
			&upsert_bucket($dbh, $_, $now) for @{$coarser};
			$built += scalar @{$coarser};
		}
		else {
			my $finer = &read_buckets($dbh, $device, '15m');
			$finer = [ @{$finer}, @{$first} ] if @{$first};
			my $coarser = @{$finer} ? &subs::power_log_coarsen_buckets($finer, '1h', now => $now) : [];
			$built += scalar @{$coarser};
			$finer = &read_buckets($dbh, $device, '1h');
			my $coarser6 = @{$finer} ? &subs::power_log_coarsen_buckets($finer, '6h', now => $now) : [];
			$built += scalar @{$coarser6};
		}
	}
	return { devices => scalar(keys %devices), raw_rows => $raw_rows, buckets => $built };
}

sub count_where {
	my ($dbh, $sql, @bind) = @_;
	my $n = eval { $dbh->selectrow_array($sql, undef, @bind) };
	return defined $n ? $n + 0 : 0;
}

sub run_prune {
	my ($dbh, $now, $apply) = @_;
	my %counts;
	my $raw_cut = $now - $subs::POWER_LOG_RAW_RETENTION_MS;
	my @steps = (
		[ power_sample => 'delete from power_sample where cast(at as integer) < ?',
			'select count(*) from power_sample where cast(at as integer) < ?', $raw_cut ],
		[ webui_presence => q{delete from webui_presence where cast(coalesce(nullif(ended_at, ''), started_at) as integer) < ?},
			q{select count(*) from webui_presence where cast(coalesce(nullif(ended_at, ''), started_at) as integer) < ?}, $raw_cut ],
		[ webui_latency => 'delete from webui_latency where cast(at as integer) < ?',
			'select count(*) from webui_latency where cast(at as integer) < ?', $raw_cut ],
	);
	foreach my $t ( @subs::POWER_LOG_TIERS ) {
		my $cut = $now - $t->{'retention_ms'};
		push @steps, [
			'power_bucket_' . $t->{'tier'},
			'delete from power_bucket where tier = ? and cast(bucket_start as integer) < ?',
			'select count(*) from power_bucket where tier = ? and cast(bucket_start as integer) < ?',
			$t->{'tier'}, $cut,
		];
	}
	foreach my $s ( @steps ) {
		my ($key, $del, $count, @bind) = @{$s};
		$counts{$key} = &count_where($dbh, $count, @bind);
		if ($apply) {
			$dbh->do($del, undef, @bind);
		}
	}
	return \%counts;
}

sub main {
	my (@argv) = @_;
	my %opt = (apply => 0, db => 'database/jawnos.db', json => 0);
	unless (GetOptionsFromArray(\@argv, \%opt, 'apply', 'dry-run', 'db=s', 'json', 'help')) {
		print STDERR "power_log_retention: bad arguments\n";
		return 2;
	}
	if ($opt{'help'}) {
		&usage();
		return 0;
	}
	my $apply = $opt{'apply'} ? 1 : 0;
	my $now = int(time() * 1000);
	my $db = $opt{'db'};
	unless (defined $db && length $db && -e $db) {
		print STDERR 'power_log_retention: no database at ' . (defined $db ? $db : '(none)') . "\n";
		return 1;
	}
	my $dbh = eval { &connect_db($db) };
	unless ($dbh) {
		print STDERR "power_log_retention: cannot open $db\n";
		return 1;
	}
	my $ok = 1;
	my $rolled = { devices => 0, raw_rows => 0, buckets => 0 };
	my $counts = {};
	if (!&table_exists($dbh, 'power_sample') && !&table_exists($dbh, 'power_bucket')) {
		$rolled = { devices => 0, raw_rows => 0, buckets => 0, note => 'no power log tables' };
	}
	else {
		if ($apply) { $dbh->begin_work; }
		eval {
			$rolled = &run_rollup($dbh, $now, $apply);
			$counts = &run_prune($dbh, $now, $apply);
			1;
		} or do {
			my $err = $@ || 'unknown error';
			$dbh->rollback if $apply;
			print STDERR "power_log_retention: $err\n";
			eval { $dbh->disconnect };
			return 1;
		};
		if ($apply) { $dbh->commit; }
	}
	my $deleted_key = $apply ? 'deleted' : 'would_delete';
	if ($opt{'json'}) {
		print encode_json({
			ok => $ok, apply => $apply, db => $db, now => $now,
			rollup => $rolled,
			$deleted_key => $counts,
		}), "\n";
	}
	else {
		printf("power_log_retention: %s (%s)\n", $db, $apply ? 'apply' : 'dry run');
		printf("  rollup:  %d device(s), %d raw row(s), %d bucket(s) %s\n",
			$rolled->{'devices'}, $rolled->{'raw_rows'}, $rolled->{'buckets'}, $apply ? 'written' : 'would be built');
		printf("  %s:\n", $apply ? 'deleted' : 'would delete');
		foreach my $k ( sort keys %{$counts} ) {
			printf("    %-22s %d\n", $k, $counts->{$k});
		}
	}
	eval { $dbh->disconnect };
	return $ok ? 0 : 1;
}

exit(main(@ARGV)) unless caller;
1;
