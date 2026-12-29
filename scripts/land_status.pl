#!/usr/bin/perl

# What is in the landing queue, and what happened to a ticket.
#
#   perl scripts/land_status.pl                  the queue and what is running
#   perl scripts/land_status.pl --id 00000007
#   perl scripts/land_status.pl --branch agent/pen
#   perl scripts/land_status.pl --id 7 --wait --timeout 60
#   perl scripts/land_status.pl --stats          measured waits, suite times, red rate
#   perl scripts/land_status.pl --stats --json   the same numbers as one JSON object
#   perl scripts/land_status.pl --refused         every refused ticket, with its why
#   perl scripts/land_status.pl --triage          the refusal ledger: trunk blockers,
#                                                 what a fix must touch, its queued fix
#   perl scripts/land_status.pl --refused --check exit 1 when one is waiting
#   perl scripts/land_status.pl --all             every ticket, terminal ones included
#   perl scripts/land_status.pl --json
#
# --wait exists for a caller that wants a verdict in this turn; the coordinator
# owns the work either way, so a timeout is not a failure, only a later look.
# Exit: 0 landed (or a successful query) - 1 refused/blocked - 2 no ticket or
# timeout.

use strict;
use warnings;

use FindBin;
use Getopt::Long qw(GetOptions);
use JSON::PP ();

require "$FindBin::Bin/land_lib.pl";

my %opt = (
	'timeout'        => 60,
	'authority_port' => 8022,
	'authority_root' => '$HOME/jawnos',
);
GetOptions(
	'id=s'             => \$opt{'id'},
	'branch=s'         => \$opt{'branch'},
	'json'             => \$opt{'json'},
	'wait'             => \$opt{'wait'},
	'timeout=s'        => \$opt{'timeout'},
	'stats'            => \$opt{'stats'},
	'all'              => \$opt{'all'},
	'refused'          => \$opt{'refused'},
	'triage'           => \$opt{'triage'},
	'check'            => \$opt{'check'},
	'authority=s'      => \$opt{'authority'},
	'authority-root=s' => \$opt{'authority_root'},
	'authority-port=s' => \$opt{'authority_port'},
	'help'             => \$opt{'help'},
) or usage(2);
usage(0) if $opt{'help'};
usage(2) unless $opt{'timeout'} =~ /^\d+$/;
usage(2) unless $opt{'authority_port'} =~ /^\d+$/;
# A check with no range asks the refused question: the one a monitor wants.
$opt{'refused'} = 1 if $opt{'check'} && !$opt{'all'};
$opt{'id'} = sprintf('%08d', $opt{'id'}) if defined $opt{'id'} && $opt{'id'} =~ /^\d+$/;

# A shell that polled us from a loop (`while ...; do land_status ...; done`) can
# exit while this process is still decoding ticket files; stdout is buffered,
# so SIGPIPE would only land on the first flush. Leave as soon as the parent
# is gone instead of scanning the whole queue for nobody.
exit 2 if orphaned();

if ($opt{'authority'}) {
	my @fwd;
	push @fwd, '--id', $opt{'id'} if defined $opt{'id'};
	push @fwd, '--branch', $opt{'branch'} if defined $opt{'branch'};
	push @fwd, '--json' if $opt{'json'};
	push @fwd, '--wait' if $opt{'wait'};
	push @fwd, '--timeout', $opt{'timeout'};
	push @fwd, '--stats' if $opt{'stats'};
	push @fwd, '--all' if $opt{'all'};
	push @fwd, '--refused' if $opt{'refused'};
	push @fwd, '--triage' if $opt{'triage'};
	push @fwd, '--check' if $opt{'check'};

	my ($lroot) = eval { LandQueue::repo() };
	my $primary = $lroot ? LandQueue::primary_checkout($lroot) : '';
	my ($arc, $aout, $aerr) = LandQueue::run_authority(
		host    => $opt{'authority'},
		port    => $opt{'authority_port'},
		root    => $opt{'authority_root'},
		script  => 'scripts/land_status.pl',
		args    => \@fwd,
		primary => $primary,
	);
	print STDOUT $aout if length $aout;
	print STDERR $aerr if length $aerr;
	exit $arc;
}

my ($root, $common) = eval { LandQueue::repo() };
if (!$root) {
	my $why = $@ || 'not inside a git worktree';
	$why =~ s/\s+$//;
	print STDERR "land_status: $why\n";
	exit 2;
}
my $dir = LandQueue::queue_dir($common);

if ($opt{'stats'}) {
	stats($dir, $opt{'json'});
	exit 0;
}

if ($opt{'triage'}) {
	print_triage($dir, $opt{'json'});
	exit 0;
}

if ($opt{'all'} || $opt{'refused'}) {
	# The state counts and the candidates come from the queue index; only the
	# matching tickets themselves are decoded, instead of every ticket in the
	# queue once per printed refusal. --branch narrows the listing too, so a
	# poll of one branch's --all does not decode the whole history.
	my $state = LandQueue::ticket_state_counts($dir);
	my $rows = LandQueue::ticket_rows($dir);
	my $branch = defined $opt{'branch'} && length $opt{'branch'} ? $opt{'branch'} : '';
	# Any row the index calls live is decoded too: an in-place edit can turn a
	# queued ticket into a refused one without moving the queue directory.
	my @cand = sort {
		($rows->{$a}{'submitted_at'} // 0) <=> ($rows->{$b}{'submitted_at'} // 0)
			|| $a cmp $b
	} grep {
		my $row = $rows->{$_};
		my $s = ($row->{'state'} // 'queued');
		(length($branch) && ($row->{'branch'} // '') ne $branch)
			? 0
			: (!$opt{'refused'} || $s eq 'refused' || $s eq 'blocked'
				|| $s eq 'superseded' || $s eq 'queued' || $s eq 'running');
	} keys %$rows;
	my @shown;
	for my $id (@cand) {
		my $t = LandQueue::ticket_by_id($dir, $id) or next;
		next if $opt{'refused'} && !is_refused($t);
		next if length $branch && ($t->{'branch'} // '') ne $branch;
		push @shown, $t;
	}
	my $bad = grep { is_refused($_) } @shown;
	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode({
			ok => 1,
			tickets => \@shown,
			counts => $state,
		}), "\n";
	}
	else {
		if (!@shown) {
			print $opt{'refused'} ? "no refused tickets\n" : "no tickets\n";
		}
		print_ticket($_) for @shown;
		print 'tickets: ', join(', ', map { "$_ $state->{$_}" } sort keys %$state), "\n" if %$state;
	}
	exit(($opt{'check'} && $bad) ? 1 : 0);
}

my $t = defined $opt{'id'}
	? LandQueue::ticket_by_id($dir, $opt{'id'})
	: LandQueue::find_ticket($dir, branch => $opt{'branch'});
if (!$t && (defined $opt{'id'} || defined $opt{'branch'})) {
	print STDERR "land_status: no ticket for " . ($opt{'id'} // $opt{'branch'}) . "\n";
	exit 2;
}

if ($t && $opt{'wait'}) {
	my $deadline = time + $opt{'timeout'};
	my $pulsed = 0;
	while (LandQueue::live($t) && time < $deadline) {
		sleep 2;
		exit 2 if orphaned();
		# One ticket file per poll, not a scan of the whole queue: waiters
		# poll for up to --timeout seconds each, and the queue only grows.
		$t = LandQueue::ticket_by_id($dir, $t->{'id'}) || $t;
		# The agent waiting here is alive: keep its claim's landing lease
		# alive at the slow landing cadence (30s), so a long wave does not
		# expire the waiting agent while a crashed one still expires.
		my $wt = $t->{'worktree'} // '';
		if (length $wt && time - $pulsed >= 30) {
			$pulsed = time;
			LandQueue::claim_worktree_pulse($common, $wt, phase => 'landing',
				tool => 'land_status', ticket => ($t->{'id'} // ''),
				next => 'landing queue (waiting for the verdict)');
		}
	}
	if (LandQueue::live($t)) {
		print STDERR "land_status: ticket $t->{'id'} is still " . ($t->{'state'} // 'queued')
			. " after $opt{'timeout'} s\n";
		print_ticket($t) unless $opt{'json'};
		print json_line($t) if $opt{'json'};
		exit 2;
	}
}

print json_line($t) if $opt{'json'};
print_ticket($t) unless $opt{'json'};
print_queue($dir) unless $opt{'json'} || $t;

if ($t) {
	my $s = $t->{'state'} // 'queued';
	exit 0 if $s eq 'landed';
	exit 1 if $s eq 'refused' || $s eq 'blocked' || $s eq 'superseded';
	exit 0;
}
exit 0;

# True once the shell that launched us is gone: a poll loop that ended (or was
# cut off) leaves us with init as parent, still holding CPU for a lost pipe.
sub orphaned {
	return getppid() == 1;
}

# A refused ticket is a terminal one that did not land: it still owes a fix or a
# decision, and that is what the board must show.
sub is_refused {
	my ($t) = @_;
	my $s = ($t->{'state'} // '');
	return $s eq 'refused' || $s eq 'blocked' || $s eq 'superseded';
}

sub json_line {
	my ($t) = @_;
	my $pos = ($t && LandQueue::live($t)) ? LandQueue::position($dir, $t->{'id'}) : 0;
	return JSON::PP->new->canonical->encode({
		ok => 1,
		ticket => $t,
		position => $pos,
		counts => LandQueue::counts($dir),
		($t ? (cleanup => [ cleanup_steps($t) ]) : ()),
	}) . "\n";
}

# A queued landing rebases, so the branch's original commits are not ancestors
# of the trunk any more and `git branch -d` declines them. The verdict is where
# the agent is standing, so name the two steps that are safe once it says
# landed -- and only then: a refused ticket keeps its worktree for the fix.
sub cleanup_steps {
	my ($t) = @_;
	return () unless ($t->{'state'} // '') eq 'landed';
	my @steps;
	my $wt = $t->{'worktree'} // '';
	# Release the claim first: it runs from the worktree the agent is standing
	# in, before the worktree is gone.
	push @steps, 'perl scripts/agent_claim.pl release';
	push @steps, "git worktree remove $wt" if length $wt && -d $wt;
	push @steps, "git branch -D $t->{'branch'}" if length($t->{'branch'} // '');
	return @steps;
}

sub print_ticket {
	my ($t) = @_;
	return unless $t;
	my $s = $t->{'state'} // 'queued';
	my $live = LandQueue::live($t);
	my $pos = $live ? LandQueue::position($dir, $t->{'id'}) : 0;
	my $line = "ticket $t->{'id'}: $s";
	$line .= " (position $pos)" if $live && $pos;
	$line .= " v$t->{'result'}{'version'}" if ref $t->{'result'} eq 'HASH'
		&& length($t->{'result'}{'version'} // '');
	print "$line\n";
	print '  branch: ', ($t->{'branch'} // '?'), "\n";
	print '  box: ', ($t->{'box'} // '?'), ', agent: ', ($t->{'agent'} // '?'), "\n";
	print '  reason: ', ($t->{'reason'} // ''), "\n" if length($t->{'reason'} // '');
	my @jobs = LandQueue::parse_job_ids(@{ $t->{'jobs'} || [] });
	print '  jobs: ', join(', ', @jobs), "\n" if @jobs;
	my $prio = $t->{'priority'} // '';
	if (length $prio && $prio ne 'normal') {
		print '  priority: ', $prio,
			(@{ $t->{'fixes_tests'} || [] }
				? ' (fixes ' . join(', ', @{ $t->{'fixes_tests'} }) . ')' : ''), "\n";
	}
	if (length($t->{'blocker_fingerprint'} // '')) {
		print '  triage: fixes trunk blocker ', $t->{'blocker_fingerprint'}, "\n";
	}
	if (length($t->{'result'}{'fingerprint'} // '')) {
		print '  triage: refusal fingerprint ', $t->{'result'}{'fingerprint'},
			' (count ', ($t->{'result'}{'triage_count'} // '?'), ")\n";
	}
	if ($s eq 'queued' && ($t->{'priority'} // '') ne 'blocker') {
		my ($blk) = @{ LandQueue::triage_blockers($dir) };
		if ($blk) {
			print '  triage: behind trunk blocker ', $blk->{'fingerprint'},
				"; dependent tickets park until its fix lands, independent ones bypass (land_status --triage)\n";
		}
	}
	print '  submitted: ', age($t->{'submitted_at'}), " ago\n";
	if (ref $t->{'result'} eq 'HASH' && length($t->{'result'}{'message'} // '')) {
		print '  result: ', $t->{'result'}{'message'}, "\n";
	}
	# The suite output the refusal kept: TIMEOUT, boot and assertion detail an
	# agent needs without opening the whole run. Cap it so a huge log stays a line.
	if (ref $t->{'result'} eq 'HASH' && length($t->{'result'}{'excerpt'} // '')) {
		my @lines = split /\n/, $t->{'result'}{'excerpt'};
		my $cut = 0;
		if (@lines > 40) {
			@lines = @lines[0 .. 39];
			$cut = 1;
		}
		my $text = join("\n", @lines);
		if (length $text > 4000) {
			$text = substr($text, 0, 4000);
			$cut = 1;
		}
		print "  excerpt:\n";
		print "    $_\n" for split /\n/, $text;
		print "    ... (truncated)\n" if $cut;
	}
	if (ref $t->{'warden'} eq 'HASH') {
		print '  warden: ', ($t->{'warden'}{'state'} // '?'), ' - ', ($t->{'warden'}{'detail'} // ''), "\n";
		print '  warden worktree: ', $t->{'warden'}{'worktree'}, "\n"
			if length($t->{'warden'}{'worktree'} // '');
		print '  warden report: ', $t->{'warden'}{'report'}, "\n"
			if length($t->{'warden'}{'report'} // '');
	}
	my @next = cleanup_steps($t);
	print '  next: your work is on the trunk, so these are safe now: `',
		join('`, `', @next), "`\n" if @next;
}

sub print_queue {
	my ($dir) = @_;
	my $c = LandQueue::counts($dir);
	print 'queue: ', ($c->{'queued'} // 0), ' queued, ', ($c->{'running'} // 0), " running\n";
	# A parked queue must say so in the plain queue view, not only in
	# --triage: the next agent to enqueue is owed the reason up front.
	my $blockers = LandQueue::triage_blockers($dir);
	for my $b (@$blockers[0 .. ($#$blockers > 2 ? 2 : $#$blockers)]) {
		print '  TRUNK BLOCKER triaged: ', $b->{'fingerprint'},
			' (refused ', ($b->{'count'} // 0), '); queue parks behind its fix'
			. " - land_status --triage\n";
	}
	my @live = LandQueue::live_rows($dir);
	my $n = 0;
	for my $row (@live) {
		$n++;
		if (($row->{'state'} // '') eq 'running') {
			my $t = LandQueue::ticket_by_id($dir, $row->{'id'}) || {};
			my $pid = $t->{'pid'} // 0;
			print "  running $row->{'id'}  $row->{'branch'}", ($pid ? " (pid $pid)" : ''), "\n";
		}
		else {
			print "  $n. $row->{'id'}  $row->{'branch'}  ", age($row->{'submitted_at'}), "\n";
		}
	}
	return unless @live;
}

# The refusal ledger behind the queue: every fingerprint the coordinator
# remembers, blocked (escalated) first. A blocked record names the paths a
# fix must touch and the queued ticket declared/stamped as its fix, so an
# agent can adopt the blocker instead of queueing behind the park.
sub print_triage {
	my ($dir, $as_json) = @_;
	my $records = LandQueue::triage_records($dir);
	my @fixer;
	my %fixer_branch;
	for my $row (LandQueue::live_rows($dir)) {
		my $t = LandQueue::ticket_by_id($dir, $row->{'id'}) or next;
		push @fixer, $t;
	}
	for my $rec (@$records) {
		my ($fix) = grep {
			($_->{'blocker_fingerprint'} // '') eq $rec->{'fingerprint'}
			|| grep { my $ft = $_;
				grep { $_ eq $ft } @{ $rec->{'failing_tests'} || [] } }
				@{ $_->{'fixes_tests'} || [] }
		} @fixer;
		$fixer_branch{ $rec->{'fingerprint'} } = $fix ? ($fix->{'branch'} // $fix->{'id'}) : undef;
		$rec->{'queued_fix'} = $fixer_branch{ $rec->{'fingerprint'} };
	}
	if ($as_json) {
		print JSON::PP->new->canonical->encode({
			ok => 1, triage => $records,
			blockers => LandQueue::triage_blockers($dir),
		}), "\n";
		return;
	}
	if (!@$records) {
		print "no triaged refusals\n";
		return;
	}
	for my $rec (@$records) {
		my $state = $rec->{'status'} // 'watching';
		print $state, '  ', $rec->{'fingerprint'}, "\n";
		print '  refused ', ($rec->{'count'} // 0), ' landing(s): ',
			join(', ', sort keys %{ $rec->{'branches'} || {} }), "\n";
		print '  a fix touches: ', join(', ', @{ $rec->{'paths'} || [] }), "\n"
			if @{ $rec->{'paths'} || [] };
		print '  queued fix: ', $rec->{'queued_fix'}, " (lands alone, ahead of FIFO)\n"
			if length($rec->{'queued_fix'} // '');
		print '  resolved by ', $rec->{'resolved_by'}, "\n"
			if ($state eq 'resolved' && length($rec->{'resolved_by'} // ''));
		print '  enqueue a fix with: land_enqueue --priority blocker --fixes-test '
			. ($rec->{'failing_tests'}[0] // 'TEST'), "\n"
			if $state eq 'blocked' && !length($rec->{'queued_fix'} // '');
	}
	return;
}

sub stats {
	my ($dir, $as_json) = @_;
	my $events = LandQueue::events($dir);
	my (@waits, @suites, @sizes);
	my %result;
	my %suite_class;
	my ($waves, $red) = (0, 0);
	my (%fail, %push, $have_push);
	for my $e (@$events) {
		if (($e->{'event'} // '') eq 'wave') {
			$waves++;
			$red++ if ($e->{'result'} // '') eq 'red';
			push @suites, $e->{'suite_ms'} if defined $e->{'suite_ms'};
			push @sizes,  $e->{'size'}     if defined $e->{'size'};
			$result{$e->{'result'} // 'unknown'}++;
			# Only newer waves carry a class; old records must not read as
			# 'unknown' and drown the classifier's own signal.
			if (defined $e->{'suite_class'} && !ref $e->{'suite_class'}) {
				$suite_class{ $e->{'suite_class'} }++;
			}
		}
		elsif (($e->{'event'} // '') eq 'landed' && defined $e->{'wait_s'}) {
			push @waits, $e->{'wait_s'};
		}
		# A wave now names why a push was refused; old events carry only result.
		if (defined $e->{'push_class'} && !ref $e->{'push_class'}) {
			$have_push = 1;
			$push{ $e->{'push_class'} }++;
		}
		# Refused waves keep the suite output in excerpt, push_message or message.
		# Count the test files it names so the flake and the real failure separate.
		for my $k (qw(excerpt push_message message)) {
			my $text = $e->{$k};
			next unless defined $text && !ref $text;
			$fail{$1}++ while $text =~ m{(t/\d+[-\w.]*\.t)}g;
		}
	}
	my @top = sort { $fail{$b} <=> $fail{$a} || $a cmp $b } keys %fail;
	@top = @top[0 .. 9] if @top > 10;
	my $red_rate = $waves ? sprintf('%.1f', 100 * $red / $waves) + 0 : undef;

	if ($as_json) {
		my %out = (
			waves => $waves,
			red   => $red,
			(defined $red_rate ? (red_rate => $red_rate) : ()),
			results => \%result,
			wait => (@waits ? {
				p50 => LandQueue::percentile(\@waits, 0.5) + 0,
				p95 => LandQueue::percentile(\@waits, 0.95) + 0,
			} : undef),
			suite => (@suites ? {
				p50 => LandQueue::percentile(\@suites, 0.5) / 1000,
				p95 => LandQueue::percentile(\@suites, 0.95) / 1000,
			} : undef),
			wave_size => [ sort { $a <=> $b } @sizes ],
		);
		$out{'push_classes'} = { map { $_ => ($push{$_} // 0) } qw(trunk guard network other) }
			if $have_push;
		# Fixed keys keep the shape stable; the coordinator emits just these.
		$out{'suite_classes'} = { map { $_ => ($suite_class{$_} // 0) }
			qw(pass load deterministic timeout unknown reused) } if %suite_class;
		$out{'top_failing'} = [ map { { test => $_, count => $fail{$_} } } @top ] if @top;
		print JSON::PP->new->canonical->encode(\%out), "\n";
		return;
	}

	print 'waves: ', $waves, "\n";
	printf "red rate: %.1f%% (%d/%d waves)\n", $red_rate, $red, $waves if $waves;
	print 'results: ', join(', ', map { "$_ $result{$_}" } sort keys %result), "\n" if %result;
	print 'wait (s): p50 ', fmt(LandQueue::percentile(\@waits, 0.5)),
		'  p95 ', fmt(LandQueue::percentile(\@waits, 0.95)), "\n" if @waits;
	print 'suite (s): p50 ', fmt(LandQueue::percentile(\@suites, 0.5) / 1000),
		'  p95 ', fmt(LandQueue::percentile(\@suites, 0.95) / 1000), "\n" if @suites;
	print 'wave size: ', join(', ', sort { $a <=> $b } @sizes), "\n" if @sizes;
	print 'push classes: ', join(', ', map { "$_ " . ($push{$_} // 0) } qw(trunk guard network other)), "\n"
		if $have_push;
	print 'suite classes: ', join(', ', map { "$_ " . ($suite_class{$_} // 0) }
		qw(pass load deterministic timeout unknown reused)), "\n" if %suite_class;
	if (@top) {
		print "top failing tests:\n";
		printf "  %3d  %s\n", $fail{$_}, $_ for @top;
	}
}

sub fmt {
	my ($v) = @_;
	return 'n/a' unless defined $v;
	return sprintf('%.1f', $v);
}

sub age {
	my ($t) = @_;
	return 'unknown' unless defined $t && $t > 0;
	my $s = time - $t;
	return $s . 's' if $s < 60;
	return int($s / 60) . 'm' if $s < 3600;
	return int($s / 3600) . 'h';
}

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
land_status.pl - what is in the landing queue
  perl scripts/land_status.pl [--id ID | --branch B] [--wait] [--timeout 60]
                              [--stats [--json]] [--json]
                              [--refused [--check] | --all]
                              [--authority HOST] [--authority-root PATH]
                              [--authority-port 8022]
  --refused lists the tickets that are refused, blocked or superseded; --check
  exits 1 when one is waiting and implies --refused. --all lists every ticket.
USAGE
	exit $code;
}
