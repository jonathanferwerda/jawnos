#!/usr/bin/perl
# notifications_retention.pl - reclaim the notifications backlog, nothing else.
#
#   perl scripts/notifications_retention.pl                 (dry run, the default)
#   perl scripts/notifications_retention.pl --apply         (delete what the default selects)
#   perl scripts/notifications_retention.pl --apply --blank
#   perl scripts/notifications_retention.pl --apply --keep-days 30
#   perl scripts/notifications_retention.pl --apply --all --yes
#   perl scripts/notifications_retention.pl --apply --vacuum   (tree must be stopped)
#
# The table grew to 49,860 rows (12.9 MB) on the laptop in 2026-12: 49,787 carry
# an unusable timestamp (the legacy 19-character negative values; `datetime()`
# reads them as NULL) and only 73 are the Nov-Dec notices a person would open.
# Every live reader sorts or filters by the numeric timestamp:
#
#   * Manager/Part21::notification_grabber draws the 100 newest by
#     `timestamp DESC`; the unusable rows sort last and are not in the list.
#   * Manager/Part19::notification_payable_autobook and the Payables/staged
#     lists take `cast(timestamp as integer) desc limit 400/50`; a blank row
#     casts to <= 0 and falls outside every window that reaches a current one.
#   * Domain/Vacation.pm and Domain/VacationDigest.pm count rows inside a
#     millisecond window, so a blank row can never match.
#   * Domain/Sync.pm carries notifications between machines but Domain/Backup.pm
#     keeps them out of a snapshot; a tombstone, not the row, is what tells a
#     peer a notice was removed.
#   * Domain/Notify.pm keys an update or a dedupe on `uuid`, never on the
#     timestamp, so no live notice depends on a blank row's stamp.
#
# A blank row is therefore only reachable by scrolling the Notifications list
# far past every real notice. It is legacy housekeeping, not a view's data.
#
# A selector names exactly what runs; the defaults apply only when no selector
# is named. `--blank` alone never also runs the age filter, and `--keep-days`
# alone never also selects the blank rows; `--no-blank` alone keeps the default
# age window with the blank rows left alone:
#
#   --blank          rows with no usable timestamp (also the default)
#   --keep-days N    timestamped rows older than N days (default 30; 0 turns
#                    the age filter off, which is what makes an empty filter
#                    possible)
#   --all            every row, recent ones too; requires --yes as well
#
# Safety, the same shape as scripts/settings_prune.pl and settings_audit.pl:
#
#   * a dry run unless --apply; nothing is written without it;
#   * --apply refuses an empty filter (name --blank, --keep-days N or --all);
#   * a verified backup (VACUUM INTO, integrity_check, at least the pre-delete rows)
#     before the first delete; a failed backup refuses the run;
#   * --vacuum is the only VACUUM, and it refuses while the tree's control
#     socket is live: the live tree holds the database, so stop ./jawn first;
#   * the delete touches `notifications` only. Rows and payload bytes are
#     reported before and after (the file itself only shrinks after a VACUUM;
#     the free pages are reported as reclaimable).
use strict;
use warnings;
use FindBin;
use DBI;
require Mojo::JSON;

chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";

my $DEFAULT_KEEP_DAYS = 30;
my $DAY_MS = 86_400_000;

# A usable timestamp is a positive integer of milliseconds since the epoch.
# NULL, empty/whitespace text, a non-number and the legacy negative values all
# fail this test; SQLite reads them as a blank instant, which is why the audit
# counted them as blank.
sub blank_timestamp_sql {
	return "(timestamp is null or trim(timestamp) = '' or cast(timestamp as integer) <= 0)";
}

# Timestamped rows that are older than the cutoff. The first clause keeps a
# blank row out of the age count and the age delete.
sub old_timestamp_sql {
	my ($cutoff) = @_;
	$cutoff = 0 unless defined $cutoff && $cutoff =~ /^\d+$/;
	return "(cast(timestamp as integer) > 0 and cast(timestamp as integer) < $cutoff)";
}

# The bytes a row actually carries. Page overhead is not in here; the file and
# freelist figures carry that.
sub payload_bytes_sql {
	return "length(coalesce(timestamp,'')) + length(coalesce(message,''))"
		. " + length(coalesce(title,'')) + length(coalesce(tag,''))"
		. " + length(coalesce(\"key\",'')) + length(coalesce(image,''))"
		. " + length(coalesce(uuid,'')) + length(coalesce(server_time,''))"
		. " + length(coalesce(ost,'')) + length(coalesce(role,''))"
		. " + length(coalesce(app,''))";
}

# The one WHERE clause both the report and the delete use, so they cannot
# disagree. undef means the selector names nothing and --apply must refuse.
sub selection_sql {
	my ($sel) = @_;
	return '1 = 1' if $sel->{'all'};
	my @parts;
	push @parts, &blank_timestamp_sql() if $sel->{'blank'};
	push @parts, &old_timestamp_sql($sel->{'cutoff'}) if $sel->{'age'};
	return undef unless @parts;
	return '(' . join(' or ', @parts) . ')';
}

sub _notify_now_ms {
	require Time::HiRes;
	return int(Time::HiRes::time() * 1000);
}

sub human_bytes {
	my ($bytes) = @_;
	$bytes = 0 unless defined $bytes && $bytes =~ /^\d+$/;
	my @units = qw/B KB MB GB TB/;
	my $i = 0;
	my $n = $bytes + 0;
	while ($n >= 1024 && $i < $#units) { $n /= 1024; $i++; }
	return $i == 0 ? "$n B" : sprintf('%.2f %s', $n, $units[$i]);
}

sub table_snapshot {
	my ($dbh, $where) = @_;
	my $w = (defined $where && length $where) ? " where $where" : '';
	my $row = $dbh->selectrow_hashref(
		'select count(*) as n, coalesce(sum(' . &payload_bytes_sql() . '),0) as bytes'
		. " from notifications$w"
	) || {};
	return {
		rows => ($row->{'n'} || 0) + 0,
		payload_bytes => ($row->{'bytes'} || 0) + 0,
	};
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

# A verified snapshot of the whole database beside itself. VACUUM INTO is a
# consistent read of committed state even while the tree is writing. The copy
# must pass integrity_check and hold at least the pre-delete row count; only
# then may the delete run. A failure unlinks the copy and names the reason.
sub make_verified_backup {
	my ($dbh, $db_path, $backup, $expect_rows) = @_;
	$backup = $db_path . '.retention-' . &_notify_now_ms() . '.db'
		unless defined $backup && length $backup;
	return (undef, "backup path already exists: $backup") if -e $backup;
	my $ok = eval { $dbh->do('VACUUM INTO ' . $dbh->quote($backup)); 1 };
	unless ($ok) {
		unlink $backup if -e $backup;
		return (undef, 'could not take a backup: ' . ($@ || 'unknown error'));
	}
	chmod 0600, $backup;
	my $copy = eval {
		DBI->connect("dbi:SQLite:dbname=$backup", '', '', {
			RaiseError => 1, PrintError => 0, sqlite_busy_timeout => 30000,
		});
	};
	unless ($copy) {
		unlink $backup if -e $backup;
		return (undef, 'the backup did not open: ' . ($@ || 'unknown error'));
	}
	my $integrity = eval { $copy->selectrow_array('PRAGMA integrity_check') };
	my $rows = eval { $copy->selectrow_array('select count(*) from notifications') };
	eval { $copy->disconnect };
	unless (defined $integrity && $integrity eq 'ok') {
		unlink $backup if -e $backup;
		return (undef, 'the backup failed integrity_check');
	}
	unless (defined $rows && $rows >= $expect_rows) {
		my $got = defined $rows ? $rows : 'no';
		unlink $backup if -e $backup;
		return (undef, "the backup holds $got notification row(s), expected at least $expect_rows");
	}
	return ($backup, undef);
}

# The tree's master publishes a control socket in ~/.president while it runs.
# A stale socket after a crash makes this refuse, which is the safe direction:
# the person can remove it or stop the tree explicitly.
sub tree_running {
	my $home = $ENV{'HOME'} // '';
	return 0 unless length $home;
	return -S "$home/.president/control" ? 1 : 0;
}

# VACUUM through the sqlite3 binary, the route settings_prune.pl found actually
# shrinks the file on this stack. The caller disconnects first; a process with
# its own handle open makes the exclusive lock wait.
sub run_vacuum {
	my ($db_path) = @_;
	my $tool = `command -v sqlite3 2>/dev/null`;
	chomp $tool;
	if (length $tool) {
		return system($tool, $db_path, 'VACUUM') == 0 ? 1 : 0;
	}
	my $dbh = eval {
		DBI->connect("dbi:SQLite:dbname=$db_path", '', '', {
			RaiseError => 1, PrintError => 0, sqlite_busy_timeout => 30000,
		});
	};
	return 0 unless $dbh;
	my $ok = eval { $dbh->do('VACUUM'); 1 } ? 1 : 0;
	eval { $dbh->disconnect };
	return $ok;
}

sub usage {
	print <<'TEXT';
notifications_retention.pl - reclaim the notifications backlog, dry run by default.

  --apply           delete the selected rows (required for any write)
  --blank           select rows with no usable timestamp (default when unnamed)
  --no-blank        leave the unusable-timestamp rows alone
  --keep-days N     select timestamped rows older than N days (default 30;
                    0 turns the age filter off)
  --all             select every row, recent ones too (also requires --yes)
  --yes             confirm a full --all delete
  --vacuum          VACUUM after the delete; the tree must be stopped first
  --backup PATH     write the verified backup here (default beside the database)
  --db PATH         read this database (default database/jawnos.db)
  --json            print one JSON object
TEXT
}

sub main {
	my (@argv) = @_;
	my %opt = (
		db => 'database/jawnos.db',
		keep_days => $DEFAULT_KEEP_DAYS,
		blank => 1,
		apply => 0,
		all => 0,
		vacuum => 0,
		json => 0,
		blank_given => 0,
		keep_given => 0,
		backup => undef,
	);
	for (my $i = 0; $i < @argv; $i++) {
		my $a = $argv[$i];
		if ($a eq '--db') { $opt{'db'} = $argv[$i + 1]; $i++; }
		elsif ($a eq '--backup') { $opt{'backup'} = $argv[$i + 1]; $i++; }
		elsif ($a eq '--keep-days') {
			$opt{'keep_days'} = $argv[$i + 1];
			$opt{'keep_given'} = 1;
			$i++;
		}
		elsif ($a eq '--blank') { $opt{'blank'} = 1; $opt{'blank_given'} = 1; }
		elsif ($a eq '--no-blank') { $opt{'blank'} = 0; $opt{'blank_given'} = 1; }
		elsif ($a eq '--all') { $opt{'all'} = 1; }
		elsif ($a eq '--yes') { $opt{'yes'} = 1; }
		elsif ($a eq '--apply') { $opt{'apply'} = 1; }
		elsif ($a eq '--vacuum') { $opt{'vacuum'} = 1; }
		elsif ($a eq '--json') { $opt{'json'} = 1; }
		elsif ($a eq '--help' || $a eq '-h') { &usage(); return 0; }
		else {
			print STDERR "notifications_retention: unknown argument $a\n";
			return 2;
		}
	}
	if ($opt{'keep_days'} !~ /^\d+$/) {
		print STDERR "notifications_retention: --keep-days takes a whole number of days\n";
		return 2;
	}
	$opt{'keep_days'} = int($opt{'keep_days'});
	if ($opt{'vacuum'} && !$opt{'apply'}) {
		print "vacuum needs --apply; nothing written\n";
		return 1;
	}

	# Explicit selectors pick exactly what they name; the defaults (blank plus
	# the 30-day age window) are used only when no selector is named.
	my %sel = (all => 0, blank => 0, age => 0, cutoff => 0);
	$sel{'all'} = 1 if $opt{'all'};
	unless ($sel{'all'}) {
		if ($opt{'blank_given'} && $opt{'keep_given'}) {
			$sel{'blank'} = $opt{'blank'} ? 1 : 0;
			$sel{'age'} = 1 if $opt{'keep_days'} > 0;
		}
		elsif ($opt{'keep_given'}) {
			# --keep-days alone selects the age window, not the blank rows.
			$sel{'age'} = 1 if $opt{'keep_days'} > 0;
		}
		elsif ($opt{'blank_given'}) {
			if ($opt{'blank'}) {
				# --blank alone selects the blank rows, not the age window.
				$sel{'blank'} = 1;
			}
			else {
				# --no-blank alone is the default age window, minus blank.
				$sel{'age'} = 1 if $opt{'keep_days'} > 0;
			}
		}
		else {
			$sel{'blank'} = $opt{'blank'} ? 1 : 0;
			$sel{'age'} = 1 if $opt{'keep_days'} > 0;
		}
	}
	$sel{'cutoff'} = &_notify_now_ms() - $opt{'keep_days'} * $DAY_MS if $sel{'age'};

	my $sel_sql = &selection_sql(\%sel);
	my $selectors = $sel{'all'}
		? 'all rows'
		: join(' + ', grep { $_ } (
			$sel{'blank'} ? 'blank timestamps' : '',
			$sel{'age'} ? "older than $opt{'keep_days'} day(s)" : '',
		));

	if (!defined $sel_sql) {
		if ($opt{'apply'}) {
			print "refusing to apply: no filter selected; name --blank, --keep-days N or --all\n";
			return 1;
		}
		print "notifications retention: no filter selected; name --blank, --keep-days N or --all\n";
		return 0;
	}

	unless (-e $opt{'db'}) {
		print STDERR "notifications_retention: no database at $opt{'db'}\n";
		return 1;
	}
	my $dbh = eval {
		DBI->connect("dbi:SQLite:dbname=$opt{'db'}", '', '', {
			RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_busy_timeout => 30000,
		});
	};
	unless ($dbh) {
		print STDERR 'notifications_retention: cannot open ' . $opt{'db'} . ': ' . ($@ || 'unknown error') . "\n";
		return 1;
	}
	$dbh->do('PRAGMA busy_timeout = 30000');

	# The report's blank/old/recent split is always against the requested
	# keep-days window, even when a selector narrows what the run deletes.
	my $report_cutoff = &_notify_now_ms() - $opt{'keep_days'} * $DAY_MS;
	my $before = &table_snapshot($dbh);
	my $blank = &table_snapshot($dbh, &blank_timestamp_sql());
	my $old = &table_snapshot($dbh, &old_timestamp_sql($report_cutoff));
	my $plan = &table_snapshot($dbh, $sel_sql);
	my $recent = &table_snapshot($dbh,
		"(cast(timestamp as integer) > 0 and cast(timestamp as integer) >= $report_cutoff)");
	my $db_before = &file_bytes($opt{'db'});
	my $free_before = &free_bytes($dbh);

	my $report = {
		db => $opt{'db'},
		apply => $opt{'apply'} ? 1 : 0,
		selectors => $selectors,
		keep_days => $opt{'keep_days'},
		blank_rows => $blank->{'rows'},
		old_rows => $old->{'rows'},
		recent_rows => $recent->{'rows'},
		rows_before => $before->{'rows'},
		delete_rows => $plan->{'rows'},
		keep_rows => $before->{'rows'} - $plan->{'rows'},
		payload_bytes_before => $before->{'payload_bytes'},
		delete_payload_bytes => $plan->{'payload_bytes'},
		db_bytes_before => $db_before,
		free_bytes_before => $free_before,
		deleted => 0,
		rows_after => $before->{'rows'},
		payload_bytes_after => $before->{'payload_bytes'},
		db_bytes_after => $db_before,
		free_bytes_after => $free_before,
		backup => undef,
		backup_verified => 0,
		vacuum => 'not-run',
	};

	# A full clear is the one selector whose blast radius needs a second word.
	if ($opt{'apply'} && $sel{'all'} && !$opt{'yes'}) {
		print "refusing to apply --all without --yes: that deletes every notification, including today's\n";
		$dbh->disconnect;
		return 1;
	}

	my $print_report = sub {
		return Mojo::JSON::encode_json($report) . "\n" if $opt{'json'};
		my $mode = $report->{'apply'} ? 'APPLY' : 'dry run';
		my $out = '';
		$out .= sprintf("notifications retention - %s (%s)\n", $report->{'db'}, $mode);
		$out .= sprintf("  %d row(s), %s file; blank %d, old %d, recent %d\n",
			$report->{'rows_before'}, &human_bytes($report->{'db_bytes_before'}),
			$report->{'blank_rows'}, $report->{'old_rows'}, $report->{'recent_rows'});
		$out .= sprintf("  selectors: %s\n", $report->{'selectors'});
		$out .= sprintf("  %s %d row(s), %s of text; keep %d\n",
			$report->{'apply'} ? 'deleted' : 'would delete',
			$report->{'delete_rows'}, &human_bytes($report->{'delete_payload_bytes'}),
			$report->{'keep_rows'});
		if (defined $report->{'backup'}) {
			$out .= sprintf("  backup: %s (%s)\n", $report->{'backup'},
				$report->{'backup_verified'} ? 'verified' : 'NOT verified');
		}
		$out .= sprintf("  file after: %s; %s in free pages (reclaimable by --vacuum)\n",
			&human_bytes($report->{'db_bytes_after'}), &human_bytes($report->{'free_bytes_after'}))
			if $report->{'apply'};
		unless ($report->{'apply'}) {
			$out .= "nothing written; re-run with --apply to delete "
				. $report->{'delete_rows'} . " row(s)\n";
		}
		return $out;
	};

	if (!$opt{'apply'}) {
		print $print_report->();
		$dbh->disconnect;
		return 0;
	}

	if ($plan->{'rows'}) {
		# The backup comes before the first delete and must verify. Refuse
		# rather than delete without one.
		my ($backup, $backup_error) = &make_verified_backup(
			$dbh, $opt{'db'}, $opt{'backup'}, $before->{'rows'});
		unless ($backup) {
			print "refusing to apply: $backup_error\n";
			$dbh->disconnect;
			return 1;
		}
		$report->{'backup'} = $backup;
		$report->{'backup_verified'} = 1;

		my $deleted;
		$dbh->begin_work;
		my $ok = eval {
			$deleted = $dbh->do("delete from notifications where $sel_sql");
			1;
		};
		unless ($ok) {
			my $error = $@ || 'unknown error';
			eval { $dbh->rollback };
			print "refusing to continue: the delete rolled back: $error\n";
			$dbh->disconnect;
			return 1;
		}
		$dbh->commit;

		my $after = &table_snapshot($dbh);
		$report->{'deleted'} = ($deleted || 0) + 0;
		$report->{'rows_after'} = $after->{'rows'};
		$report->{'payload_bytes_after'} = $after->{'payload_bytes'};
		$report->{'db_bytes_after'} = &file_bytes($opt{'db'});
		$report->{'free_bytes_after'} = &free_bytes($dbh);
	}

	if ($opt{'vacuum'}) {
		if (&tree_running()) {
			$report->{'vacuum'} = 'skipped-tree-running';
		}
		else {
			$dbh->disconnect;
			$dbh = undef;
			$report->{'vacuum'} = &run_vacuum($opt{'db'}) ? 'done' : 'failed';
			$report->{'db_bytes_after'} = &file_bytes($opt{'db'});
		}
	}

	print $print_report->();
	if ($opt{'vacuum'} && $report->{'vacuum'} eq 'skipped-tree-running' && !$opt{'json'}) {
		print "vacuum skipped: the tree is running (its control socket is live); stop ./jawn and re-run with --vacuum\n";
	}
	elsif ($opt{'vacuum'} && $report->{'vacuum'} eq 'failed' && !$opt{'json'}) {
		print "vacuum did not run; stop the tree and run: sqlite3 $opt{'db'} 'VACUUM'\n";
	}
	eval { $dbh->disconnect } if $dbh;
	return 0;
}

exit(main(@ARGV)) unless caller;
1;
