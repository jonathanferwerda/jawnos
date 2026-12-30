#!/usr/bin/perl
package subs;

# ClaimPulse: the claim board's heartbeat, lease and phase rules.
#
# A claim is a lease, not just a note. Every tool call an agent makes while it
# holds a claim refreshes the claim's pulse; a claim that stops pulsing is no
# longer live, so a crashed or disconnected agent cannot hold paths for the
# whole 12h hard TTL. Every phase uses the same one-hour lease (3600 s), so a
# claim nobody has touched for over an hour goes stale:
#   working  - the agent is editing/reading
#   landing  - the branch is queued for landing
#   blocked  - the agent is waiting on a person or another agent
#   review   - the claim is waiting for review
# The hard TTL (JAWNOS_CLAIM_TTL, default 12h) still caps a claim even when it
# keeps pulsing, so an abandoned session cannot live forever.
# A claim written without its thread's scope carries only the client label
# (mcp:zed) while the thread's tool calls pulse the scoped id (mcp:zed/<scope>).
# A pulse that names the worktree refreshes such a bare-label claim there and
# upgrades its agent to the scoped id, so a live thread cannot expire at its own lease.
#
# Pure core Perl: scripts/agent_claim.pl, scripts/agent_write_mcp.pl,
# lib/JawnOS/Domain/Coding.pm and the landing scripts require this file
# directly, so the house never has to boot for a heartbeat. The board lives in
# <git-common-dir>/agent-claims/ beside the claim files and the shared lock.
use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use Fcntl qw(:flock);
use File::Basename qw(basename);
use File::Path qw(make_path);
use JSON::PP ();

my $JSON = JSON::PP->new->utf8->canonical;
my $DEFAULT_WORK_LEASE = 3600;
my $DEFAULT_LANDING_LEASE = 3600;
my $LOCK_NAME = '.lock';
my %PHASE_LEASE = (
	working => $DEFAULT_WORK_LEASE,
	landing => $DEFAULT_LANDING_LEASE,
	blocked => $DEFAULT_LANDING_LEASE,
	review => $DEFAULT_LANDING_LEASE,
);
my %PHASE_OK = map { $_ => 1 } keys %PHASE_LEASE;

sub claim_pulse_phases {
	return sort keys %PHASE_OK;
}

sub claim_pulse_phase_ok {
	my ($phase) = @_;
	return 0 unless defined $phase && !ref $phase;
	return $PHASE_OK{$phase} ? 1 : 0;
}

sub claim_pulse_phase {
	my ($c) = @_;
	my $p = ref $c eq 'HASH' ? ($c->{'phase'} // '') : '';
	return length $p && $PHASE_OK{$p} ? $p : 'working';
}

sub claim_pulse_lease_default {
	my ($phase) = @_;
	my $p = claim_pulse_phase({ phase => $phase });
	return $PHASE_LEASE{$p};
}

# The lease a claim carries: an explicit lease_ttl wins; otherwise a claim with
# a pulse uses its phase's default; a legacy claim with neither keeps the old
# TTL-only rule so old board files keep reading as they did.
sub claim_pulse_lease_ttl {
	my ($c, $phase) = @_;
	return undef unless ref $c eq 'HASH';
	my $n = $c->{'lease_ttl'};
	return int($n) if defined $n && $n =~ /^\d+$/ && $n > 0;
	return claim_pulse_lease_default(defined $phase ? $phase : claim_pulse_phase($c))
		if exists $c->{'pulse'} || exists $c->{'lease_ttl'};
	return undef;
}

sub claim_pulse_age_text {
	my ($s) = @_;
	$s = 0 if !defined $s || $s < 0;
	$s = int($s);
	return "${s}s" if $s < 60;
	my $m = int($s / 60);
	return "${m}m" if $m < 60;
	my $h = int($m / 60);
	return "${h}h" if $h < 48;
	return int($h / 24) . 'd';
}

sub claim_pulse_state {
	my ($c, $now, $ttl) = @_;
	$now = time unless defined $now && $now =~ /^\d+$/;
	$c = {} unless ref $c eq 'HASH';
	my $phase = claim_pulse_phase($c);
	my $updated = int($c->{'updated'} // $c->{'started'} // 0);
	my $pulse = $c->{'pulse'};
	$pulse = $updated unless defined $pulse && $pulse =~ /^\d+$/;
	my $age = $now - $updated;
	$age = 0 if $age < 0;
	my $pulse_age = $now - $pulse;
	$pulse_age = 0 if $pulse_age < 0;
	my $lease = claim_pulse_lease_ttl($c, $phase);
	my $reason = '';
	my $kind = '';
	my $wt = $c->{'worktree'};
	if (defined $wt && length $wt && !-d $wt) {
		$kind = 'worktree_gone';
		$reason = 'worktree gone';
	}
	elsif (defined $ttl && $ttl =~ /^\d+$/ && $ttl > 0 && $age >= $ttl) {
		$kind = 'ttl';
		$reason = 'age ' . claim_pulse_age_text($age) . ' over ttl ' . claim_pulse_age_text($ttl);
	}
	elsif (defined $lease && $lease > 0 && $pulse_age >= $lease) {
		$kind = 'pulse';
		$reason = 'no pulse for ' . claim_pulse_age_text($pulse_age)
			. ' over lease ' . claim_pulse_age_text($lease) . " (phase $phase)";
	}
	my $remaining = '';
	if (defined $lease && $lease > 0) {
		$remaining = $lease - $pulse_age;
		$remaining = 0 if $remaining < 0;
	}
	return {
		stale => (length $reason ? 1 : 0),
		reason => $reason,
		kind => $kind,
		phase => $phase,
		updated => $updated,
		pulse => $pulse,
		pulse_age => int($pulse_age),
		lease_ttl => $lease,
		lease_remaining => (defined $lease ? int($remaining) : undef),
		age => int($age),
	};
}

sub claim_pulse_board_dir {
	my ($common) = @_;
	return '' unless defined $common && length $common;
	return "$common/agent-claims";
}

sub claim_pulse_read_claim {
	my ($path) = @_;
	return undef unless defined $path && length $path && -f $path;
	open(my $fh, '<', $path) or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	my $c = eval { $JSON->decode($text // '') };
	return ref $c eq 'HASH' ? $c : undef;
}

sub claim_pulse_write_claim {
	my ($path, $c) = @_;
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>', $tmp) or return 0;
	print $fh $JSON->encode($c);
	close($fh) or do { unlink $tmp; return 0 };
	unless (rename($tmp, $path)) { unlink $tmp; return 0 }
	return 1;
}

sub claim_pulse_norm_path {
	my ($p) = @_;
	$p = '' unless defined $p;
	$p =~ s/^\s+|\s+$//g;
	$p =~ s{^\./}{};
	$p =~ s{/+$}{};
	$p =~ s{/+}{/}g;
	return $p;
}

sub claim_pulse_find {
	my ($common, %q) = @_;
	my $dir = claim_pulse_board_dir($common);
	return () unless length $dir && -d $dir;
	my $id = defined $q{'id'} && length $q{'id'} ? "$q{'id'}" : '';
	$id = sprintf('%08d', $id) if length $id && $id =~ /^\d+$/;
	my $wt = claim_pulse_norm_path($q{'worktree'});
	my $agent = defined $q{'agent'} && length $q{'agent'} ? "$q{'agent'}" : '';
	opendir(my $dh, $dir) or return ();
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	my @found;
	for my $name (@names) {
		my $path = "$dir/$name";
		my $c = claim_pulse_read_claim($path);
		next unless $c;
		my $cid = defined $c->{'id'} && length $c->{'id'} ? "$c->{'id'}" : ($name =~ /^(\d+)/ ? $1 : '');
		$c->{'id'} = $cid if !defined $c->{'id'} || !length $c->{'id'};
		next if length $id && $cid ne $id;
		if (length $wt) {
			next unless claim_pulse_norm_path($c->{'worktree'} // '') eq $wt;
		}
		if (length $agent) {
			next unless (defined $c->{'agent'} && $c->{'agent'} eq $agent);
		}
		push @found, { path => $path, claim => $c };
	}
	return @found;
}

# The first claim a query names. For a board touch the caller names the
# worktree, the exact agent id or the claim id; an ambiguous query touches
# nothing rather than refreshing somebody else's claim.
sub claim_pulse_locate {
	my ($common, %q) = @_;
	my @found = claim_pulse_find($common, %q);
	return () unless @found;
	return @found if $q{'all'};
	return ($found[0]);
}

sub claim_pulse_touch {
	my ($common, %q) = @_;
	my $dir = claim_pulse_board_dir($common);
	return { ok => 0, reason => 'no board' } unless length $dir && -d $dir;
	my $now = (defined $q{'now'} && $q{'now'} =~ /^\d+$/) ? int($q{'now'}) : time;
	my $phase = $q{'phase'};
	return { ok => 0, reason => 'unknown phase' }
		if defined $phase && length $phase && !claim_pulse_phase_ok($phase);
	my $agent = defined $q{'agent'} && length $q{'agent'} ? "$q{'agent'}" : '';
	my $wt = claim_pulse_norm_path($q{'worktree'});
	my $id = defined $q{'id'} && length $q{'id'} ? "$q{'id'}" : '';
	return { ok => 0, reason => 'pulse wants id, worktree or agent' }
		unless length $agent || length $wt || length $id;
	open(my $lock, '>>', "$dir/$LOCK_NAME") or return { ok => 0, reason => "cannot open lock: $!" };
	flock($lock, LOCK_EX) or do { close $lock; return { ok => 0, reason => "cannot lock: $!" } };
	my @found = claim_pulse_find($common, id => $id, worktree => $wt, agent => $agent);
	my $upgrade = '';
	# The exact agent matched nothing: a claim written without its thread scope
	# carries the bare base label (the id before /<scope>) while its thread's
	# calls pulse the scoped id. A scoped pulse refreshes that bare-label claim
	# in the same worktree and upgrades its agent id; a scope-less pulse (bare
	# label) refreshes the same-client claim in that worktree.
	if (!@found && !length $id && length $wt && length $agent) {
		my $caller_base = $agent =~ m{^(.+?)/[A-Za-z0-9._:-]{4,120}$} ? $1 : $agent;
		my @same = grep {
			my $a = $_->{'claim'}{'agent'} // '';
			my $ab = $a =~ m{^(.+?)/[A-Za-z0-9._:-]{4,120}$} ? $1 : $a;
			$ab eq $caller_base && ($a eq $caller_base || $agent eq $caller_base)
		} claim_pulse_find($common, worktree => $wt);
		if (@same) {
			@found = @same;
			$upgrade = ($caller_base ne $agent) ? $caller_base : '';
		}
	}
	my @touched;
	my $skipped = '';
	for my $f (@found) {
		my $c = $f->{'claim'};
		# A caller with only an agent id may not refresh a claim whose worktree
		# is another checkout's claim if the id is shared (e.g. the bare mcp:zed
		# label); the caller's own worktree filters that.
		my $p = defined $phase && length $phase ? $phase : claim_pulse_phase($c);
		my $lease = $q{'lease'};
		$lease = claim_pulse_lease_default($p) unless defined $lease && $lease =~ /^\d+$/ && $lease > 0;
		my $old_phase = claim_pulse_phase($c);
		my $old_agent = $c->{'agent'} // '';
		$c->{'phase'} = $p;
		$c->{'lease_ttl'} = int($lease);
		# A pulse is not a board edit: it refreshes the lease without bumping
		# `updated`, so the board signature (and the 4s relay) stays quiet and a
		# live agent is not mistaken for somebody editing its claim fields. A
		# phase change or an explicit field does move `updated`.
		my $changed = $old_phase ne $p;
		if (length $upgrade && $old_agent eq $upgrade) {
			$c->{'agent'} = $agent;
			$changed = 1;
		}
		$c->{'pulse'} = $now;
		$c->{'pulse_count'} = (($c->{'pulse_count'} // 0) + 1);
		$c->{'last_pulse_tool'} = "$q{'tool'}" if defined $q{'tool'} && length $q{'tool'};
		for my $field (qw(next note ticket)) {
			next unless defined $q{$field};
			next if defined $c->{$field} && "$c->{$field}" eq "$q{$field}";
			$c->{$field} = "$q{$field}";
			$changed = 1;
		}
		if ($changed) {
			$c->{'updated'} = $now;
			$c->{'phase_since'} = $now;
			$c->{'phase_changed'} = $now if $old_phase ne $p;
		}
		$c->{'phase_since'} = $c->{'pulse'} if !defined $c->{'phase_since'};
		unless (claim_pulse_write_claim($f->{'path'}, $c)) {
			$skipped = 'write failed';
			next;
		}
		push @touched, $c;
	}
	close $lock;
	return { ok => 0, reason => ($skipped || 'no matching claim'), claims => [] } unless @touched;
	return { ok => 1, claims => \@touched, claim => $touched[0] };
}

# A board reader's view of one claim's lease, matching claim_pulse_state but
# bounded to the fields the chart needs. Kept here so the claim script, the
# domain board and the landing scripts agree on one rule.
sub claim_pulse_row {
	my ($c, $now, $ttl) = @_;
	my $st = claim_pulse_state($c, $now, $ttl);
	return {
		phase => $st->{'phase'},
		pulse => $st->{'pulse'},
		lease_ttl => $st->{'lease_ttl'},
		lease_remaining => $st->{'lease_remaining'},
		pulse_age => $st->{'pulse_age'},
		pulse_stale => $st->{'stale'},
		pulse_state => $st->{'kind'},
		pulse_reason => $st->{'reason'},
	};
}

# A stale claim no longer holds its linked job: an unfinished job slice (status
# claimed, planning, building or testing) whose claim_id is this claim goes
# back to open with its holder fields cleared, unless the work has landed (the
# job is done) or carries completion stamps (finished but never flipped to
# done - marked done here, never reopened for a leader to hand out again).
# Caller holds the board lock.
sub claim_pulse_reopen_job {
	my ($common, $claim, $now) = @_;
	return () unless defined $common && length $common && ref $claim eq 'HASH';
	my $pad = sub {
		my ($v) = @_;
		return '' unless defined $v && !ref $v && "$v" =~ /^\d+$/;
		return sprintf('%08d', $v);
	};
	my $cid = $pad->($claim->{'id'});
	my $jid = $pad->($claim->{'job_id'});
	return () unless length $cid || length $jid;
	my $jdir = "$common/agent-claims/jobs";
	opendir(my $dh, $jdir) or return ();
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	my @reopened;
	for my $name (@names) {
		my $path = "$jdir/$name";
		my $job = claim_pulse_read_claim($path);
		next unless $job;
		my $st = lc($job->{'status'} // 'open');
		next unless $st =~ /^(?:claimed|planning|building|testing)$/;
		my $jcid = $pad->($job->{'claim_id'});
		my $job_id = $pad->($job->{'id'} // ($name =~ /^(\d+)/ ? $1 : ''));
		my $links = (length $jcid && length $cid && $jcid eq $cid)
			|| (length $jid && length $job_id && $jid eq $job_id
				&& (!length $jcid || $jcid eq $cid));
		next unless $links;
		my $completed = length($job->{'completed_at'} // '') || length($job->{'completed_by'} // '')
			|| length($job->{'completed_claim_id'} // '');
		if (!$completed) {
			$job->{'status'} = 'open';
			delete @{$job}{qw(claimed_by claimed_at claim_id worktree branch completed_by completed_at completed_claim_id auto_closed_by_job)};
		}
		else {
			$job->{'status'} = 'done';
		}
		$job->{'updated_at'} = $now;
		if (!$completed) {
			$job->{'reopened_at'} = $now;
			$job->{'reopened_from_claim'} = $cid if length $cid;
		}
		$job->{'id'} = $job_id if length $job_id;
		next unless claim_pulse_write_claim($path, $job);
		push @reopened, { id => $job_id, title => ($job->{'title'} // '') } unless $completed;
	}
	return @reopened;
}

# Sweep stale claims off the board: a claim whose pulse lease has expired (or
# whose worktree is gone) is dead and holds nothing; remove its file so the
# board never accumulates abandoned claims. Legacy claims with no pulse keep
# the TTL-only rule. Its unfinished linked job returns to open. Returns the
# rows removed.
sub claim_pulse_sweep {
	my ($common, %opt) = @_;
	my $dir = claim_pulse_board_dir($common);
	return () unless length $dir && -d $dir;
	my $now = (defined $opt{'now'} && $opt{'now'} =~ /^\d+$/) ? int($opt{'now'}) : time;
	my $ttl = (defined $opt{'ttl'} && $opt{'ttl'} =~ /^\d+$/) ? int($opt{'ttl'}) : (12 * 3600);
	my $prune = defined $opt{'prune'} ? ($opt{'prune'} ? 1 : 0) : 1;
	open(my $lock, '>>', "$dir/$LOCK_NAME") or return ();
	flock($lock, LOCK_EX) or do { close $lock; return () };
	opendir(my $dh, $dir) or do { close $lock; return () };
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	my @out;
	for my $name (@names) {
		my $path = "$dir/$name";
		my $c = claim_pulse_read_claim($path);
		next unless $c;
		my $id = defined $c->{'id'} && length $c->{'id'} ? "$c->{'id'}" : ($name =~ /^(\d+)/ ? $1 : '');
		my $st = claim_pulse_state($c, $now, $ttl);
		next unless $st->{'stale'};
		my @reopened;
		if ($prune) {
			unlink $path or next;
			@reopened = claim_pulse_reopen_job($common, $c, $now);
		}
		push @out, { id => $id, reason => $st->{'reason'}, kind => $st->{'kind'},
			agent => ($c->{'agent'} // ''), task => ($c->{'task'} // ''),
			(@reopened ? (reopened_jobs => [ map { $_->{'id'} } @reopened ]) : ()) };
	}
	close $lock;
	return @out;
}

1;
