#!/usr/bin/perl
# ledger_retention.pl - age out the two growing telemetry ledgers, nothing else.
#
#   perl scripts/ledger_retention.pl                          (dry run, both defaults)
#   perl scripts/ledger_retention.pl --where-days 90 --window-days 60
#   perl scripts/ledger_retention.pl --apply --where-days 90 --window-days 60
#   perl scripts/ledger_retention.pl --apply --where-days 90    (where_calls only)
#   perl scripts/ledger_retention.pl --apply --window-days 60   (window_events only)
#
# Two telemetry tables grow one row per event and never had a retention rule: the
# locator's ledger (where_calls, one row per lookup) and the desktop's window
# transitions (window_events, one row per open/close/minimize/restore). Neither
# is a record a person edits; both are read only inside a recent window, so an
# old row is dead weight that also syncs to every peer.
#
# NOT touched here: sync_seen. Sync.pm:445 reads one row per peer subcontext, so
# those rows are live peer state, not superseded snapshots. cache_clean.pl owns
# the cache table. This script deletes from where_calls and window_events only.
#
# where_calls: this is the same delete the AI ledger's own prune already runs
# (lib/JawnOS/Domain/Run.pm:1746):
#
#     delete from where_calls where minute is not null and minute != '' and minute < ?
#
# `minute` is a local-time 'YYYY-MM-DD HH:MM' key (where.pl writes it that way;
# Run.pm:1128 renders the same key), so the cutoff is that same strftime string
# and a lexicographic `<` is a chronological comparison. A blank or missing
# minute is never selected.
#
# window_events: `timestamp` is epoch milliseconds. A row whose numeric timestamp
# is older than the cutoff goes, and a row whose `warranty` (also epoch ms) has
# expired goes even when its timestamp is recent. A blank or unusable time casts
# to <= 0 and is never selected.
#
# Safety, the shape scripts/notifications_retention.pl uses:
#
#   * a dry run unless --apply; nothing is written without it;
#   * --apply refuses with no explicit selector: --where-days N or --window-days N
#     selects a table, and only the named tables are touched (a plain dry run
#     previews both defaults);
#   * no verified backup is taken: these are telemetry rows, not records, so the
#     backup is optional here. The risk - a deleted telemetry row is gone - is
#     named in the output;
#   * no VACUUM: the live tree holds the database. Rows and payload bytes are
#     reported before and after, and the free pages are reported as reclaimable.
use strict;
use warnings;
use FindBin;
use DBI;
use POSIX qw(strftime);
use Time::HiRes ();
require Mojo::JSON;

chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";

my $DEFAULT_WHERE_DAYS  = 90;
my $DEFAULT_WINDOW_DAYS = 60;
my $DAY_MS              = 86_400_000;

sub _ledger_now_ms {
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

# The where_calls minute key: local time, minute precision. This mirrors
# Run.pm:1128 (ai_spend_minute_key) rather than loading Domain/Run.pm, which pulls
# in the whole app stack just to format a date.
sub where_minute_key {
	my ($ms) = @_;
	return strftime('%Y-%m-%d %H:%M', localtime(int($ms / 1000)));
}

sub table_exists {
	my ($dbh, $table) = @_;
	my $n = $dbh->selectrow_array(
		"select count(*) from sqlite_master where type = 'table' and name = ?", undef, $table
	);
	return $n ? 1 : 0;
}

# The bytes a row actually carries. Page overhead is not in here; the file and
# freelist figures carry that.
sub payload_bytes_sql {
	my ($table) = @_;
	my %cols = (
		where_calls => [qw/uuid machine minute name context ost server_time/],
		window_events => [qw/uuid window_id browser_tab_id device_id app event
			timestamp server_time hostname user_agent room warranty ost/],
	);
	my @cols = @{ $cols{$table} || [] };
	return join(' + ', map { "length(coalesce($_,''))" } @cols);
}

sub table_snapshot {
	my ($dbh, $table, $where) = @_;
	my $w = (defined $where && length $where) ? " where $where" : '';
	my $row = $dbh->selectrow_hashref(
		'select count(*) as n, coalesce(sum(' . &payload_bytes_sql($table) . '),0) as bytes'
		. " from $table$w"
	) || {};
	return {
		rows => ($row->{'n'} || 0) + 0,
		payload_bytes => ($row->{'bytes'} || 0) + 0,
	};
}

# The one clause both the where_calls report and its delete use, so they cannot
# disagree. This is the query at Run.pm:1746.
sub where_selection_sql {
	my ($dbh, $cutoff) = @_;
	return "minute is not null and minute != '' and minute < " . $dbh->quote($cutoff);
}

# A window row is old when its numeric timestamp is before the cutoff. The cast
# is guarded: a blank or junk value casts to 0 and is left alone.
sub window_age_sql {
	my ($cutoff_ms) = @_;
	$cutoff_ms = 0 unless defined $cutoff_ms && $cutoff_ms =~ /^\d+$/;
	return "(cast(timestamp as integer) > 0 and cast(timestamp as integer) < $cutoff_ms)";
}

# A window row is expired when it carries a usable warranty before now, even if
# its timestamp is recent. A blank warranty casts to 0 and is left alone.
sub window_warranty_sql {
	my ($_ledger_now_ms) = @_;
	$_ledger_now_ms = 0 unless defined $_ledger_now_ms && $_ledger_now_ms =~ /^\d+$/;
	return "(warranty is not null and trim(warranty) != ''"
		. " and cast(warranty as integer) > 0 and cast(warranty as integer) < $_ledger_now_ms)";
}

# The one clause both the window_events report and its delete use.
sub window_selection_sql {
	my ($cutoff_ms, $_ledger_now_ms) = @_;
	return '(' . &window_age_sql($cutoff_ms) . ' or ' . &window_warranty_sql($_ledger_now_ms) . ')';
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

sub usage {
	print <<'TEXT';
ledger_retention.pl - age out the where_calls and window_events telemetry ledgers.

  --apply            delete the selected rows (required for any write)
  --where-days N     select where_calls rows older than N days (default 90)
  --window-days N    select window_events rows older than N days (default 60),
                     plus rows whose warranty has expired
  --db PATH          read this database (default database/jawnos.db)
  --json             print one JSON object
  --help             show this text

A plain dry run previews both defaults. --apply needs at least one explicit
selector (--where-days or --window-days); only the named tables are touched.
No backup is taken (these are telemetry rows) and no VACUUM is run (the live
tree holds the database).
TEXT
}

sub main {
	my (@argv) = @_;
	my %opt = (
		db           => 'database/jawnos.db',
		where_days   => $DEFAULT_WHERE_DAYS,
		window_days  => $DEFAULT_WINDOW_DAYS,
		where_given  => 0,
		window_given => 0,
		apply        => 0,
		json         => 0,
	);
	for (my $i = 0; $i < @argv; $i++) {
		my $a = $argv[$i];
		if ($a eq '--db') { $opt{'db'} = $argv[$i + 1]; $i++; }
		elsif ($a eq '--where-days') {
			$opt{'where_days'} = $argv[$i + 1];
			$opt{'where_given'} = 1;
			$i++;
		}
		elsif ($a eq '--window-days') {
			$opt{'window_days'} = $argv[$i + 1];
			$opt{'window_given'} = 1;
			$i++;
		}
		elsif ($a eq '--apply') { $opt{'apply'} = 1; }
		elsif ($a eq '--json') { $opt{'json'} = 1; }
		elsif ($a eq '--help' || $a eq '-h') { &usage(); return 0; }
		else {
			print STDERR "ledger_retention: unknown argument $a\n";
			return 2;
		}
	}
	for my $name (qw/where_days window_days/) {
		unless ($opt{$name} =~ /^\d+$/ && $opt{$name} >= 1) {
			print STDERR "ledger_retention: --$name takes a positive whole number of days\n";
			return 2;
		}
		$opt{$name} = int($opt{$name});
	}

	# An explicit selector names exactly the tables that run. A plain dry run
	# previews both defaults; --apply may not borrow those defaults as consent.
	my $any_selector = $opt{'where_given'} || $opt{'window_given'};
	if ($opt{'apply'} && !$any_selector) {
		print "refusing to apply: no explicit selector; name --where-days N or --window-days N\n";
		return 1;
	}
	my ($do_where, $do_window) = $any_selector
		? ($opt{'where_given'}, $opt{'window_given'})
		: (1, 1);
	my $selectors = $any_selector
		? join(' + ', grep { $_ } (
			$opt{'where_given'}  ? "where_calls older than $opt{'where_days'} day(s)" : '',
			$opt{'window_given'} ? "window_events older than $opt{'window_days'} day(s)" : '',
		))
		: "both defaults (preview only)";

	unless (-e $opt{'db'}) {
		print STDERR "ledger_retention: no database at $opt{'db'}\n";
		return 1;
	}
	my $dbh = eval {
		DBI->connect("dbi:SQLite:dbname=$opt{'db'}", '', '', {
			RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_busy_timeout => 30000,
		});
	};
	unless ($dbh) {
		print STDERR 'ledger_retention: cannot open ' . $opt{'db'} . ': ' . ($@ || 'unknown error') . "\n";
		return 1;
	}
	$dbh->do('PRAGMA busy_timeout = 30000');

	my $now = &_ledger_now_ms();
	my $where_cutoff = &where_minute_key($now - $opt{'where_days'} * $DAY_MS);
	my $window_cutoff = $now - $opt{'window_days'} * $DAY_MS;
	my $where_where = &where_selection_sql($dbh, $where_cutoff);
	my $window_where = &window_selection_sql($window_cutoff, $now);

	my $db_before = &file_bytes($opt{'db'});
	my $free_before = &free_bytes($dbh);

	my %report = (
		db                => $opt{'db'},
		apply             => $opt{'apply'} ? 1 : 0,
		selectors         => $selectors,
		where_days        => $opt{'where_days'},
		window_days       => $opt{'window_days'},
		db_bytes_before   => $db_before,
		free_bytes_before => $free_before,
		where_calls       => undef,
		window_events     => undef,
		delete_rows       => 0,
		deleted           => 0,
		vacuum            => 'not-run',
		backup            => 'not-taken',
		risk              => 'a deleted telemetry row cannot be recovered; no backup was taken',
	);

	my $plan_where;
	if ($do_where) {
		my $t = 'where_calls';
		if (&table_exists($dbh, $t)) {
			my $before = &table_snapshot($dbh, $t);
			my $old = &table_snapshot($dbh, $t, $where_where);
			$plan_where = $old;
			$report{'where_calls'} = {
				present              => 1,
				rows_before          => $before->{'rows'},
				payload_bytes_before => $before->{'payload_bytes'},
				old_rows             => $old->{'rows'},
				delete_rows          => $old->{'rows'},
				delete_payload_bytes => $old->{'payload_bytes'},
				keep_rows            => $before->{'rows'} - $old->{'rows'},
				deleted              => 0,
				rows_after           => $before->{'rows'},
				payload_bytes_after  => $before->{'payload_bytes'},
			};
		}
		else {
			$report{'where_calls'} = { present => 0, delete_rows => 0, deleted => 0 };
		}
		$report{'delete_rows'} += $report{'where_calls'}{'delete_rows'} || 0;
	}

	my $plan_window;
	if ($do_window) {
		my $t = 'window_events';
		if (&table_exists($dbh, $t)) {
			my $before = &table_snapshot($dbh, $t);
			my $old = &table_snapshot($dbh, $t, &window_age_sql($window_cutoff));
			my $plan = &table_snapshot($dbh, $t, $window_where);
			my $expired = &table_snapshot($dbh, $t, &window_warranty_sql($now));
			$plan_window = $plan;
			$report{'window_events'} = {
				present              => 1,
				rows_before          => $before->{'rows'},
				payload_bytes_before => $before->{'payload_bytes'},
				old_rows             => $old->{'rows'},
				expired_warranty_rows => $expired->{'rows'},
				delete_rows          => $plan->{'rows'},
				delete_payload_bytes => $plan->{'payload_bytes'},
				keep_rows            => $before->{'rows'} - $plan->{'rows'},
				deleted              => 0,
				rows_after           => $before->{'rows'},
				payload_bytes_after  => $before->{'payload_bytes'},
			};
		}
		else {
			$report{'window_events'} = { present => 0, delete_rows => 0, deleted => 0 };
		}
		$report{'delete_rows'} += $report{'window_events'}{'delete_rows'} || 0;
	}

	my $print_report = sub {
		return Mojo::JSON::encode_json(\%report) . "\n" if $opt{'json'};
		my $mode = $report{'apply'} ? 'APPLY' : 'dry run';
		my $out = '';
		$out .= sprintf("ledger retention - %s (%s)\n", $report{'db'}, $mode);
		for my $t ('where_calls', 'window_events') {
			my $r = $report{$t};
			next unless defined $r;
			unless ($r->{'present'}) {
				$out .= sprintf("  %s: not present\n", $t);
				next;
			}
			my $extra = $t eq 'window_events'
				? sprintf(", %d expired warranty", $r->{'expired_warranty_rows'})
				: '';
			if ($report{'apply'}) {
				$out .= sprintf("  %s: %d -> %d row(s), %s -> %s; deleted %d row(s) (%d old%s), %s\n",
					$t, $r->{'rows_before'}, $r->{'rows_after'},
					&human_bytes($r->{'payload_bytes_before'}), &human_bytes($r->{'payload_bytes_after'}),
					$r->{'delete_rows'}, $r->{'old_rows'}, $extra,
					&human_bytes($r->{'delete_payload_bytes'}));
			}
			else {
				$out .= sprintf("  %s: %d row(s), %s; would delete %d row(s) (%d old%s), %s; keep %d\n",
					$t, $r->{'rows_before'}, &human_bytes($r->{'payload_bytes_before'}),
					$r->{'delete_rows'}, $r->{'old_rows'}, $extra,
					&human_bytes($r->{'delete_payload_bytes'}), $r->{'keep_rows'});
			}
		}
		$out .= sprintf("  database file: %s -> %s; %s in free pages (reclaimable by VACUUM)\n",
			&human_bytes($report{'db_bytes_before'}),
			&human_bytes($report{'db_bytes_after'} // $report{'db_bytes_before'}),
			&human_bytes($report{'free_bytes_after'} // $report{'free_bytes_before'}));
		$out .= "  selectors: $report{'selectors'}\n";
		$out .= "  no backup taken (telemetry); no VACUUM run (the tree holds the database)\n";
		$out .= "  risk: $report{'risk'}\n";
		unless ($report{'apply'}) {
			$out .= "nothing written; re-run with --apply and an explicit selector to delete "
				. $report{'delete_rows'} . " row(s)\n";
		}
		return $out;
	};

	if (!$opt{'apply'}) {
		print $print_report->();
		$dbh->disconnect;
		return 0;
	}

	my $total_deleted = 0;
	if ($report{'delete_rows'}) {
		$dbh->begin_work;
		my $deleted_where = 0;
		my $deleted_window = 0;
		my $ok = eval {
			if ($plan_where && $plan_where->{'rows'}) {
				$deleted_where = $dbh->do("delete from where_calls where $where_where") || 0;
			}
			if ($plan_window && $plan_window->{'rows'}) {
				$deleted_window = $dbh->do("delete from window_events where $window_where") || 0;
			}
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
		$total_deleted = $deleted_where + $deleted_window;

		if ($report{'where_calls'} && $report{'where_calls'}{'present'}) {
			my $after = &table_snapshot($dbh, 'where_calls');
			$report{'where_calls'}{'deleted'} = $deleted_where;
			$report{'where_calls'}{'rows_after'} = $after->{'rows'};
			$report{'where_calls'}{'payload_bytes_after'} = $after->{'payload_bytes'};
		}
		if ($report{'window_events'} && $report{'window_events'}{'present'}) {
			my $after = &table_snapshot($dbh, 'window_events');
			$report{'window_events'}{'deleted'} = $deleted_window;
			$report{'window_events'}{'rows_after'} = $after->{'rows'};
			$report{'window_events'}{'payload_bytes_after'} = $after->{'payload_bytes'};
		}
		$report{'deleted'} = $total_deleted;
		$report{'db_bytes_after'} = &file_bytes($opt{'db'});
		$report{'free_bytes_after'} = &free_bytes($dbh);
	}
	else {
		$report{'db_bytes_after'} = $report{'db_bytes_before'};
		$report{'free_bytes_after'} = $report{'free_bytes_before'};
	}

	print $print_report->();
	$dbh->disconnect;
	return 0;
}

exit(&main(@ARGV)) unless caller;
1;
