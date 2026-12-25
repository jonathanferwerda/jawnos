#!/usr/bin/perl

# Withdraw (cancel) a live landing-queue ticket before the coordinator lands it.
#
#   perl scripts/land_cancel.pl --ticket 00004873 --reason "withdrawn by agent"
#   perl scripts/land_cancel.pl --branch agent/jawn-web-a7-five-slices
#   perl scripts/land_cancel.pl --ticket 00004873 --force      # also a running ticket
#   perl scripts/land_cancel.pl --queue-dir DIR --ticket ID    # test/authority override
#
# The queue's terminal set is fixed (scripts/land_lib.pl): landed, refused,
# blocked and superseded are never retried; LandQueue::live() is only
# queued/running. An explicit cancel records the ticket terminal as state
# `superseded` with result.reason_class `cancelled`, through the same atomic
# write_ticket + event transition the coordinator's refuse_ticket uses for a
# withdrawn/stale ticket (scripts/land_coordinator.pl). It never hand-edits the
# event log beyond LandQueue's own writers, and it never pushes or restarts.
#
# Queued tickets cancel cleanly. A running ticket may already be inside a
# wave, so it is refused unless --force; an already-terminal ticket is an
# idempotent no-op (exit 0).
#
# Exit: 0 cancelled or already terminal - 1 state/write error or running
# without --force - 2 usage / no ticket / not in a worktree.

use strict;
use warnings;

use FindBin;
use Getopt::Long qw(GetOptions);
use JSON::PP ();

require "$FindBin::Bin/land_lib.pl";

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
usage: perl scripts/land_cancel.pl (--ticket ID | --branch BRANCH) [options]
  --ticket ID          queue ticket id (e.g. 00004873); alias --id
  --branch BRANCH      cancel the newest ticket for this branch
  --reason TEXT        human reason recorded on the ticket (default: withdrawn)
  --agent NAME         who is cancelling (default: $JAWNOS_AGENT or 'agent')
  --force              also withdraw a ticket that is currently running in a wave
  --queue-dir DIR      override the land-queue directory (tests / authority)
  --json               print the resulting ticket state as JSON
  --help               this message
USAGE
	exit($code // 2);
}

my %opt = (
	agent     => $ENV{'JAWNOS_AGENT'} // 'agent',
	reason    => 'withdrawn before landing (cancel)',
	force     => 0,
	queue_dir => undef,
	id        => undef,
	branch    => undef,
	json      => 0,
	help      => 0,
);

GetOptions(
	'id|ticket=s' => \$opt{'id'},
	'branch=s'    => \$opt{'branch'},
	'reason=s'    => \$opt{'reason'},
	'agent=s'     => \$opt{'agent'},
	'force'       => \$opt{'force'},
	'queue-dir=s' => \$opt{'queue_dir'},
	'json'        => \$opt{'json'},
	'help'        => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};
usage(2) unless defined $opt{'id'} || (defined $opt{'branch'} && length $opt{'branch'});

my $id = $opt{'id'};
$id = sprintf('%08d', $id) if defined $id && $id =~ /^\d+$/;

my $dir;
if (defined $opt{'queue_dir'} && length $opt{'queue_dir'}) {
	# Test/authority override: this IS the land-queue directory (the dir that
	# contains <id>.json and land.jsonl), so skip git repo/queue_dir resolution.
	$dir = $opt{'queue_dir'};
}
else {
	my ($root, $common) = eval { LandQueue::repo() };
	if (!$root) {
		my $why = $@ || 'not inside a git worktree';
		$why =~ s/\s+$//;
		print STDERR "land_cancel: $why\n";
		exit 2;
	}
	$dir = LandQueue::queue_dir($common);
}

my $t;
if (defined $id) {
	$t = LandQueue::ticket_by_id($dir, $id);
}
else {
	$t = LandQueue::find_ticket($dir, branch => $opt{'branch'});
}

if (!$t) {
	print STDERR "land_cancel: no ticket for " . ($id // $opt{'branch'} // '?') . "\n";
	exit 2;
}

my $tid    = $t->{'id'};
my $branch = $t->{'branch'} // '';
my $state  = $t->{'state'} // 'queued';

if (!LandQueue::live($t)) {
	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode({
			ok => 1, id => $tid, branch => $branch, state => $state, changed => 0,
		}), "\n";
	}
	else {
		print "ticket $tid already terminal ($state); nothing to cancel\n";
	}
	exit 0;
}

if ($state eq 'running' && !$opt{'force'}) {
	print STDERR "land_cancel: ticket $tid is running; it may already be inside a wave. Re-run with --force to withdraw it.\n";
	exit 1;
}

my $why = $opt{'reason'};
my $by  = $opt{'agent'};
my $now = time;

$t->{'state'}       = 'superseded';
$t->{'pid'}         = 0;
$t->{'finished_at'} = $now;
$t->{'result'} = {
	code         => 1,
	reason_class => 'cancelled',
	message      => $why,
	cancelled_by => $by,
	cancelled_at => $now,
};

eval {
	LandQueue::write_ticket($dir, $t);
	LandQueue::event($dir, {
		event        => 'superseded',
		id           => $tid,
		branch       => $branch,
		reason_class => 'cancelled',
	});
};
if ($@) {
	my $err = $@;
	$err =~ s/\s+$//;
	print STDERR "land_cancel: cancel failed for $tid: $err\n";
	exit 1;
}

if ($opt{'json'}) {
	print JSON::PP->new->canonical->encode({
		ok => 1, id => $tid, branch => $branch, state => 'superseded',
		reason_class => 'cancelled', cancelled_by => $by, changed => 1,
	}), "\n";
}
else {
	print "cancelled ticket $tid ($branch): state superseded (cancelled by $by)\n";
}
exit 0;
