#!/usr/bin/perl
# db_maintenance.pl - the stopped-tree database maintenance pass.
#
#   perl scripts/db_maintenance.pl --dry-run
#   perl scripts/db_maintenance.pl --apply
#   perl scripts/db_maintenance.pl --db PATH --apply
#
# The timer (scripts/systemd/jawnos-db-maintenance.timer, daily 04:00) runs the
# apply form. It does nothing while the house is up: the master publishes
# ~/.president/control, and a VACUUM needs the file to itself. A skipped run
# prints "skipped: tree running" and exits 0, so a busy house is never a failed
# timer. --force does not override this check.
#
# The pass is exactly three actions:
#   1. settings_prune.pl --apply --no-vacuum   (payload keys, orphans, card streams)
#   2. notifications_retention.pl --apply --blank --keep-days 30
#      (legacy blank rows and timestamped rows older than 30 days)
#   3. power_log_retention.pl --apply
#      (power_log rollup and the 7d/30d/90d/1y tier deletes)
#   4. one VACUUM through DBD::SQLite, whose build carries FTS5
#
# The sub-scripts own their own safety (dry run by default, a verified backup
# before a retention delete). This script adds the stop gate and the single
# VACUUM they are explicitly told not to run. The system sqlite3 CLI may lack
# FTS5 and cannot open this database, so the VACUUM never goes through it.
#
# Rows and bytes are reported before and after; a dry run reports the plan and
# writes nothing.

use strict;
use warnings;
use FindBin;
use Getopt::Long qw(GetOptionsFromArray);
use DBI;

chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";

sub usage {
	print <<'TEXT';
db_maintenance.pl - the stopped-tree database maintenance pass, dry run by default.

  --apply       prune settings, retain notifications, then VACUUM on DBI
  --dry-run     report what would be pruned and retained (default)
  --db PATH     maintain this database (default database/jawnos.db)
  --force       run the VACUUM even when nothing was reclaimed
  --json        print one JSON object
  --help        this text

A run is skipped while ~/.president/control exists: the tree is up and holds
the database. The skip exits 0; --force does not override it.
TEXT
}

# The master publishes ~/.president/control while the tree is up. A stale path
# after a crash makes this skip too, which is the safe direction. Test for
# existence, not the socket type: the live tree has a socket, a test fixture a
# plain file, and either one means "do not touch the file".
sub tree_running {
	my $home = $ENV{'HOME'} // '';
	return 0 unless length $home;
	return -e "$home/.president/control" ? 1 : 0;
}

sub file_bytes {
	my ($path) = @_;
	my @st = stat($path);
	return $st[7] || 0;
}

sub free_bytes {
	my ($dbh) = @_;
	my $free = $dbh->selectrow_array('PRAGMA freelist_count') || 0;
	my $page = $dbh->selectrow_array('PRAGMA page_size') || 0;
	return $free * $page;
}

sub table_rows {
	my ($dbh, $table) = @_;
	my $n = eval { $dbh->selectrow_array("select count(*) from $table") };
	return defined $n ? $n + 0 : 0;
}

sub snapshot_handle {
	my ($dbh, $db) = @_;
	return {
		settings_rows      => &table_rows($dbh, 'settings'),
		notifications_rows => &table_rows($dbh, 'notifications'),
		power_sample_rows  => &table_rows($dbh, 'power_sample'),
		power_bucket_rows  => &table_rows($dbh, 'power_bucket'),
		file_bytes         => &file_bytes($db),
		free_bytes         => &free_bytes($dbh),
	};
}

# A fresh connection for both the before/after read and the VACUUM. Nothing
# else may hold the file while VACUUM runs.
sub db_connect {
	my ($db) = @_;
	return DBI->connect("dbi:SQLite:dbname=$db", '', '', {
		RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_busy_timeout => 30000,
	});
}

sub read_snapshot {
	my ($db) = @_;
	my $dbh = eval { &db_connect($db) };
	return undef unless $dbh;
	eval { $dbh->do('PRAGMA busy_timeout = 30000') };
	my $snap = &snapshot_handle($dbh, $db);
	eval { $dbh->disconnect };
	return $snap;
}

# One VACUUM on its own connection. This is the point of the script: DBD::SQLite
# is built with FTS5, the system sqlite3 CLI may not be, and this database has
# FTS5 objects. Returns a state string, never a bare boolean.
sub run_vacuum {
	my ($db) = @_;
	my $dbh = eval { &db_connect($db) };
	return 'failed: cannot open the database' unless $dbh;
	my $ok = eval { $dbh->do('VACUUM'); 1 };
	my $error = $@;
	eval { $dbh->disconnect };
	return $ok ? 'done' : "failed: $error";
}

# Run one sub-script, capture its report, and return (exit code, text).
sub run_step {
	my (@args) = @_;
	open(my $fh, '-|', $^X, @args)
		or return (255, "could not start @args: $!\n");
	my @lines = <$fh>;
	close $fh;
	return ($? >> 8, join('', @lines));
}

sub human_bytes {
	my ($bytes) = @_;
	$bytes = 0 unless defined $bytes && $bytes =~ /^\d+$/;
	my @units = qw/B KB MB GB TB/;
	my $i = 0;
	my $n = $bytes + 0;
	while ($n >= 1024 && $i < $#units) { $n /= 1024; $i++ }
	return $i ? sprintf('%.2f %s', $n, $units[$i]) : "$n $units[0]";
}

sub indent {
	my ($text, $prefix) = @_;
	my $out = '';
	foreach my $line (split /\n/, $text // '') {
		$out .= $prefix . $line . "\n" if length $line;
	}
	return $out;
}

sub main {
	my (@argv) = @_;
	my %opt = (apply => 0, force => 0, json => 0, db => 'database/jawnos.db');
	unless (GetOptionsFromArray(\@argv, \%opt, 'apply', 'dry-run', 'force', 'json', 'db=s', 'help')) {
		print STDERR "db_maintenance: bad arguments\n";
		return 2;
	}
	if ($opt{'help'}) {
		&usage();
		return 0;
	}
	my $apply = $opt{'apply'} ? 1 : 0;

	# The stop gate comes before any open or write, and --force cannot bypass it.
	if (&tree_running()) {
		print "skipped: tree running\n";
		return 0;
	}

	my $db = $opt{'db'};
	unless (defined $db && length $db && -e $db) {
		print STDERR 'db_maintenance: no database at ' . (defined $db ? $db : '(none)') . "\n";
		return 1;
	}

	my $before = &read_snapshot($db);
	unless ($before) {
		print STDERR "db_maintenance: cannot open $db\n";
		return 1;
	}

	my @prune  = ('scripts/settings_prune.pl', '--db', $db);
	my @retain = ('scripts/notifications_retention.pl', '--db', $db, '--blank', '--keep-days', 30);
	my @power  = ('scripts/power_log_retention.pl', '--db', $db);
	if ($apply) {
		push @prune,  '--apply', '--no-vacuum';
		push @retain, '--apply';
		push @power,  '--apply';
	}
	my ($prune_rc, $prune_out)   = &run_step(@prune);
	my ($retain_rc, $retain_out) = &run_step(@retain);
	my ($power_rc, $power_out)   = &run_step(@power);

	my $after = &read_snapshot($db) || $before;

	my $vacuum;
	if (!$apply) {
		$vacuum = 'dry-run';
	}
	else {
		my $reclaimed = $after->{'settings_rows'} != $before->{'settings_rows'}
			|| $after->{'notifications_rows'} != $before->{'notifications_rows'}
			|| $after->{'free_bytes'} > 0;
		$vacuum = ($reclaimed || $opt{'force'}) ? &run_vacuum($db) : 'skipped-nothing-to-reclaim';
	}
	my $final = &read_snapshot($db) || $after;

	my $rc = ($prune_rc == 0 && $retain_rc == 0 && $power_rc == 0 && $vacuum !~ /^failed/) ? 0 : 1;

	if ($opt{'json'}) {
		require Mojo::JSON;
		print Mojo::JSON::encode_json({
			db => $db, apply => $apply,
			before => $before, after => $after, final => $final,
			settings_prune_rc => $prune_rc,
			notifications_retention_rc => $retain_rc,
			power_log_retention_rc => $power_rc,
			vacuum => $vacuum,
			ok => $rc == 0 ? 1 : 0,
		}), "\n";
		return $rc;
	}

	printf("db_maintenance: %s (%s)\n", $db, $apply ? 'apply' : 'dry run');
	printf("  settings:      %d -> %d row(s)\n",
		$before->{'settings_rows'}, $after->{'settings_rows'});
	printf("  notifications: %d -> %d row(s)\n",
		$before->{'notifications_rows'}, $after->{'notifications_rows'});
	printf("  file:          %s -> %s; free pages %s -> %s\n",
		&human_bytes($before->{'file_bytes'}), &human_bytes($final->{'file_bytes'}),
		&human_bytes($before->{'free_bytes'}), &human_bytes($final->{'free_bytes'}));
	printf("  power log:     raw %d -> %d, buckets %d -> %d\n",
		$before->{'power_sample_rows'}, $after->{'power_sample_rows'},
		$before->{'power_bucket_rows'}, $after->{'power_bucket_rows'});
	printf("  vacuum:        %s (DBI/DBD::SQLite)\n", $vacuum);
	print "  settings_prune:\n", &indent($prune_out, '    | ') if length $prune_out;
	print "  notifications_retention:\n", &indent($retain_out, '    | ') if length $retain_out;
	print "  power_log_retention:\n", &indent($power_out, '    | ') if length $power_out;
	return $rc;
}

exit(main(@ARGV)) unless caller;
1;
