package subs;
# Peasantry.pm - the idle-worker pool (the peasantry) for agent teams.
#
# Board job 00000276, slice 00000277. A peasant is an agent parked between
# tasks: one pool record joins the agent (agent/thread/host) to a character
# and a model binding, and records its state (idle, reserved, busy). The pool
# lives under <git-common-dir>/agent-claims/peasants/ and shares the claims
# and teams board lock (agent-claims/.lock) so one writer guards all of it.
#
# A parked worker's lease is capped at 30 minutes (MAX_LEASE): the bounded
# tool-call wait receives assignments while the lease lasts; at the cap the
# worker is off lease and closes the turn. Register, heartbeat, take
# (conscript into a team), return and reap all run through this module; the
# team roster stays the truth for team membership. A worker is either idle in
# the pool or on one team: take refuses an idle record only, and register
# refuses a reserved/busy record or an agent already on a team.

use strict;
use warnings;

use Digest::SHA qw(sha1_hex);
use File::Path qw(make_path);

my $PEASANTS_DIR = 'peasants';
my $MAX_LEASE    = 1800;
my $RESERVE_SECS = 120;

my %STATUSES = map { $_ => 1 } qw(idle reserved busy off_lease);

sub agent_peasant_max_lease { return $MAX_LEASE; }
sub agent_peasant_reserve_seconds { return $RESERVE_SECS; }

sub agent_peasant_dir {
	my ($common) = @_;
	my $dir = agent_team_board_dir($common) . "/$PEASANTS_DIR";
	make_path($dir) unless -d $dir;
	return $dir;
}

# Agent ids can carry a slash (coding-agent/<scope>) or a colon (mcp:zed/...),
# so the file is a stable hash and the record holds the real agent string.
sub agent_peasant_path {
	my ($common, $agent) = @_;
	return undef unless agent_peasant_valid_agent($agent);
	return agent_peasant_dir($common) . '/' . sha1_hex("$agent") . '.json';
}

sub agent_peasant_valid_agent {
	my ($agent) = @_;
	return 0 if !defined $agent || ref $agent;
	my $s = "$agent";
	return 0 unless length($s) && length($s) <= 200;
	return 0 if $s =~ /[\x00-\x1f]/;
	return 1;
}

sub agent_peasant_status_known {
	my ($status) = @_;
	return defined $status && $STATUSES{$status} ? 1 : 0;
}

# A requested lease is shortened to the 30-minute ceiling; zero or garbage
# means the ceiling. The cap is measured from parked_at so a heartbeat can
# refresh a lease but can never keep a worker parked past the ceiling.
sub agent_peasant_lease_seconds {
	my ($ttl) = @_;
	return $MAX_LEASE unless defined $ttl && !ref $ttl && "$ttl" =~ /^\d+$/ && int($ttl) > 0;
	my $n = int($ttl);
	return $n > $MAX_LEASE ? $MAX_LEASE : $n;
}

sub _peasant_caps {
	my ($value) = @_;
	return undef unless defined $value;
	my @list = ref $value eq 'ARRAY' ? @{$value} : split(/[,\s]+/, "$value");
	return [ grep { defined $_ && !ref $_ && length $_ } @list ];
}

sub _peasant_now { return time(); }

sub agent_peasant_load {
	my ($common, $agent) = @_;
	return undef unless agent_peasant_valid_agent($agent);
	my $path = agent_peasant_path($common, $agent);
	my $rec = agent_team_read_json($path);
	return undef unless ref $rec eq 'HASH' && (($rec->{'agent'} // '') eq "$agent");
	return $rec;
}

sub agent_peasant_write {
	my ($common, $rec) = @_;
	return undef unless ref $rec eq 'HASH' && agent_peasant_valid_agent($rec->{'agent'});
	$rec->{'updated_at'} = _peasant_now();
	return agent_team_write_json_atomic(agent_peasant_path($common, $rec->{'agent'}), $rec);
}

sub agent_peasant_team_for {
	my ($common, $agent) = @_;
	return '' unless agent_peasant_valid_agent($agent);
	my $tdir = agent_team_teams_dir($common);
	opendir(my $dh, $tdir) or return '';
	my @names = sort grep { /^[A-Za-z0-9_.-]+\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $roster = agent_team_read_json("$tdir/$name");
		next unless ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH';
		return ($roster->{'id'} // $name =~ s/\.json$//r) if $roster->{'members'}{$agent};
	}
	return '';
}

sub agent_peasant_register {
	my ($common, %a) = @_;
	my $agent = $a{'agent'};
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	return agent_team_with_lock($common, sub {
		my $now = _peasant_now();
		my $existing = agent_peasant_load($common, $agent);
		if ($existing) {
			my $status = $existing->{'status'} // 'idle';
			if ($status ne 'idle') {
				my $where = ($existing->{'team_id'} // '') ? " on team $existing->{team_id}" : '';
				return (undef, "agent $agent is already $status$where");
			}
		}
		else {
			my $team = agent_peasant_team_for($common, $agent);
			return (undef, "agent $agent is already in team $team") if length $team;
		}
		my $ttl = agent_peasant_lease_seconds($a{'ttl'});
		my $rec = $existing || { agent => $agent, created_at => $now };
		$rec->{'status'}      = 'idle';
		$rec->{'thread'}       = $a{'thread'}       if defined $a{'thread'};
		$rec->{'host'}         = $a{'host'}         if defined $a{'host'};
		$rec->{'character'}    = $a{'character'}    if defined $a{'character'};
		$rec->{'model'}        = $a{'model'}        if defined $a{'model'};
		$rec->{'model_reason'} = $a{'model_reason'} if defined $a{'model_reason'};
		$rec->{'caps'}         = _peasant_caps($a{'capabilities'}) if defined $a{'capabilities'};
		$rec->{'note'}         = $a{'note'}         if defined $a{'note'};
		$rec->{'parked_at'}   = $now;
		$rec->{'lease_ttl'}   = $ttl;
		$rec->{'lease_until'} = $now + $ttl;
		$rec->{'last_seen'}   = $now;
		delete @{$rec}{qw(team_id reserved_at reserved_by reserved_until)};
		agent_peasant_write($common, $rec);
		return ($rec, '');
	});
}

sub agent_peasant_heartbeat {
	my ($common, $agent, %a) = @_;
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	return agent_team_with_lock($common, sub {
		my $rec = agent_peasant_load($common, $agent);
		return (undef, "no peasant $agent") unless $rec;
		my $now = _peasant_now();
		if (($rec->{'status'} // '') eq 'idle') {
			my $parked = int($rec->{'parked_at'} || $now);
			my $cap = $parked + $MAX_LEASE;
			return (undef, "peasant $agent lease expired (max ${MAX_LEASE}s)")
				if $now >= $cap;
			my $ttl = agent_peasant_lease_seconds(defined $a{'ttl'} ? $a{'ttl'} : $rec->{'lease_ttl'});
			my $until = $now + $ttl;
			$until = $cap if $until > $cap;
			$rec->{'lease_ttl'} = $ttl;
			$rec->{'lease_until'} = $until;
		}
		$rec->{'last_seen'} = $now;
		agent_peasant_write($common, $rec);
		return ($rec, '');
	});
}

sub agent_peasant_list {
	my ($common, %a) = @_;
	return agent_team_with_lock($common, sub {
		my $dir = agent_peasant_dir($common);
		my @rows;
		opendir(my $dh, $dir) or return (\@rows, '');
		my @names = sort grep { /\.json$/ } readdir($dh);
		closedir $dh;
		my $want_status = $a{'status'};
		my $want_team   = $a{'team'};
		my $want_agent  = $a{'agent'};
		for my $name (@names) {
			my $rec = agent_team_read_json("$dir/$name");
			next unless ref $rec eq 'HASH' && agent_peasant_valid_agent($rec->{'agent'});
			next if defined $want_status && length $want_status && ($rec->{'status'} // '') ne $want_status;
			next if defined $want_team && length $want_team && ($rec->{'team_id'} // '') ne $want_team;
			next if defined $want_agent && length $want_agent && ($rec->{'agent'} // '') ne $want_agent;
			push @rows, $rec;
		}
		@rows = sort {
			($a->{'status'} // '') cmp ($b->{'status'} // '') || ($a->{'agent'} // '') cmp ($b->{'agent'} // '')
		} @rows;
		return (\@rows, '');
	});
}

sub agent_peasant_remove {
	my ($common, $agent) = @_;
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	return agent_team_with_lock($common, sub {
		my $rec = agent_peasant_load($common, $agent);
		return (undef, "no peasant $agent") unless $rec;
		my $status = $rec->{'status'} // 'idle';
		if ($status ne 'idle') {
			my $where = ($rec->{'team_id'} // '') ? " on team $rec->{team_id}" : '';
			return (undef, "peasant $agent is $status$where; return it first");
		}
		unlink agent_peasant_path($common, $agent);
		return ($rec, '');
	});
}

# Conscript an idle peasant into a team: reserve it in the pool, add it to the
# team roster, send the leader the high-priority join note (the same "you are
# the leader" note an owner's add --notify sends), then mark it busy. The lock
# is released between those steps because the team helpers take the same lock.
sub agent_peasant_take {
	my ($common, $agent, $team, %a) = @_;
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	$team = defined $team && !ref $team ? "$team" : '';
	$team =~ s/^\s+|\s+$//g;
	return (undef, 'team id required') unless length $team;
	my $actor = (defined $a{'from'} && length $a{'from'}) ? $a{'from'} : 'owner';

	my ($rec, $err) = agent_team_with_lock($common, sub {
		my $r = agent_peasant_load($common, $agent);
		return (undef, "no peasant $agent") unless $r;
		my $status = $r->{'status'} // 'idle';
		if ($status ne 'idle') {
			my $where = ($r->{'team_id'} // '') ? " on team $r->{team_id}" : '';
			return (undef, "peasant $agent is $status$where");
		}
		my $now = _peasant_now();
		$r->{'status'}         = 'reserved';
		$r->{'team_id'}        = $team;
		$r->{'reserved_at'}    = $now;
		$r->{'reserved_by'}    = $actor;
		$r->{'reserved_until'} = $now + $RESERVE_SECS;
		agent_peasant_write($common, $r);
		return ($r, '');
	});
	return (undef, $err) if $err;

	my $restore = sub {
		agent_team_with_lock($common, sub {
			my $r = agent_peasant_load($common, $agent);
			return unless $r;
			$r->{'status'} = 'idle';
			delete @{$r}{qw(team_id reserved_at reserved_by reserved_until)};
			agent_peasant_write($common, $r);
		});
	};

	my $thread = defined $a{'thread'} ? $a{'thread'} : $rec->{'thread'};
	my $host   = defined $a{'host'}   ? $a{'host'}   : $rec->{'host'};
	my ($roster, $add_err) = agent_team_add_member($common, $team, $agent,
		role => $a{'role'} // 'worker',
		status => (defined $a{'status'} && length $a{'status'}) ? $a{'status'} : 'ready',
		thread => $thread, host => $host);
	if ($add_err) {
		$restore->();
		return (undef, $add_err);
	}

	# Mirror add --leader: promote the named leader when the team has none yet.
	if (defined $a{'leader'} && length $a{'leader'}) {
		my $want = $a{'leader'};
		my $cur = defined $roster->{'leader'} ? $roster->{'leader'} : '';
		if ($cur eq '' || $cur eq $want) {
			if (!$roster->{'members'}{$want}) {
				my ($r2, $e2) = agent_team_add_member($common, $team, $want, role => 'leader', status => 'joined');
				$roster = $r2 if !$e2 && $r2;
			}
			my ($r3, $e3) = agent_team_set_leader($common, $team, $want);
			$roster = $r3 if !$e3 && $r3;
		}
	}

	my $notify = exists $a{'notify'} ? ($a{'notify'} ? 1 : 0) : 1;
	my ($note, $note_err);
	if ($notify) {
		my $lead = $roster->{'leader'};
		if (!defined $lead || !length $lead) {
			$note_err = 'no leader to notify (pass --leader A)';
		}
		else {
			my @where;
			push @where, 'thread ' . $thread if defined $thread && length $thread;
			push @where, 'host ' . $host if defined $host && length $host;
			my $where = @where ? ' (' . join(', ', @where) . ')' : '';
			my $char = (defined $rec->{'character'} && length $rec->{'character'}) ? ' as ' . $rec->{'character'} : '';
			my $model = (defined $rec->{'model'} && length $rec->{'model'}) ? ' model ' . $rec->{'model'} : '';
			my $job = $roster->{'root_job'} ? " for job $roster->{root_job}" : '';
			my $text = "team $team: worker $agent joined from the peasantry$char$model$where. "
				. "You are the leader ($lead) of team $team$job. "
				. "Delegate a disjoint slice: agent_teams.pl send --id $team --from $lead --to team:$team/$agent --type assign --corr <corr> --text \"...\"; "
				. "collect ack/result with: agent_teams.pl wait --id $team --agent $lead; "
				. "heartbeat and lease/reap recover a lost worker. Addresses: leader, all, team:$team, team:$team/<agent>.";
			my ($m, $se) = agent_team_send($common, $team, $actor, 'leader', $text,
				type => 'join', priority => 'high',
				worktree => $a{'worktree'}, branch => $a{'branch'});
			if ($se) { $note_err = $se; } else { $note = $m; }
		}
	}

	my ($busy, $busy_err) = agent_team_with_lock($common, sub {
		my $r = agent_peasant_load($common, $agent);
		return (undef, "peasant $agent disappeared after conscription") unless $r;
		my $now = _peasant_now();
		$r->{'status'}    = 'busy';
		$r->{'team_id'}   = $team;
		$r->{'joined_at'} = $now;
		$r->{'last_seen'} = $now;
		delete @{$r}{qw(reserved_at reserved_by reserved_until)};
		agent_peasant_write($common, $r);
		return ($r, '');
	});

	return ({
		peasant => ($busy || $rec),
		team => $roster,
		notified => $note,
		notice => $note_err || ($busy_err ? $busy_err : undef),
	}, '');
}

# Return a worker from its team to the peasantry (or turn a parked record
# idle again). Removing the team member uses the existing roster helper, which
# transfers leadership when the worker was the leader.
sub agent_peasant_return {
	my ($common, $agent, %a) = @_;
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	my $rec0 = agent_peasant_load($common, $agent);
	my $team = (defined $a{'team'} && !ref $a{'team'} && length $a{'team'}) ? "$a{'team'}" : '';
	if (!length $team && $rec0 && ($rec0->{'team_id'} // '') =~ /\S/) {
		$team = $rec0->{'team_id'};
	}
	my $notice = '';
	if (length $team) {
		my ($roster, $msg) = agent_team_remove_member($common, $team, $agent);
		if (!$roster) {
			my $tol = ($msg && $msg =~ /is not in team/) && $rec0 && ($rec0->{'status'} // '') eq 'busy';
			return (undef, $msg) unless $tol;
			$notice = $msg;
		}
		else {
			$notice = $msg // '';
		}
	}
	return agent_team_with_lock($common, sub {
		my $r = agent_peasant_load($common, $agent);
		return (undef, "no peasant $agent") unless $r;
		my $now = _peasant_now();
		my $ttl = agent_peasant_lease_seconds(defined $a{'ttl'} ? $a{'ttl'} : undef);
		$r->{'status'} = 'idle';
		delete @{$r}{qw(team_id reserved_at reserved_by reserved_until joined_at)};
		$r->{'thread'}       = $a{'thread'} if defined $a{'thread'};
		$r->{'host'}         = $a{'host'} if defined $a{'host'};
		$r->{'character'}    = $a{'character'} if defined $a{'character'};
		$r->{'model'}        = $a{'model'} if defined $a{'model'};
		$r->{'parked_at'}    = $now;
		$r->{'lease_ttl'}    = $ttl;
		$r->{'lease_until'}  = $now + $ttl;
		$r->{'last_seen'}    = $now;
		agent_peasant_write($common, $r);
		return ({ peasant => $r, notice => $notice }, '');
	});
}

# Move a worker to another team or back to the pool in one step (Peasantry S5
# drag/drop). peasantry -> team is the existing take() conscription, team ->
# peasantry is return(), and team -> team leaves the old roster, joins the new
# one, reassigns the pool record and posts one high-priority join note to the
# new leader. Membership is checked before anything changes, so a refusal
# leaves the worker on its old team untouched.
sub agent_peasant_move {
	my ($common, $agent, $to_team, %a) = @_;
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	$to_team = defined $to_team && !ref $to_team ? "$to_team" : '';
	$to_team =~ s/^\s+|\s+$//g;
	my $rec0 = agent_peasant_load($common, $agent);
	my $from_team = $rec0 ? ($rec0->{'team_id'} // '') : '';
	$from_team = agent_peasant_team_for($common, $agent) unless length $from_team;
	my $to_pool = ($to_team eq '' || $to_team =~ /^(?:peasantry|pool|idle)$/i) ? 1 : 0;
	if ($to_pool) {
		return agent_peasant_return($common, $agent, team => $from_team, %a);
	}
	return (undef, "already on team $to_team") if length $from_team && $from_team eq $to_team;
	# peasantry -> team: conscript an idle pool worker.
	return agent_peasant_take($common, $agent, $to_team, %a) unless length $from_team;
	# team -> team: verify both rosters before mutating so a refusal changes nothing.
	my ($src_roster, $src_err) = agent_team_load($common, $from_team);
	return (undef, $src_err) if $src_err;
	my $prev = $src_roster->{'members'}{$agent};
	return (undef, "$agent is not in team $from_team") unless $prev;
	my ($dst_roster, $dst_err) = agent_team_load($common, $to_team);
	return (undef, $dst_err) if $dst_err;
	my $thread = defined $a{'thread'} ? $a{'thread'} : ($rec0 ? $rec0->{'thread'} : $prev->{'thread'});
	my $host   = defined $a{'host'}   ? $a{'host'}   : ($rec0 ? $rec0->{'host'}   : $prev->{'host'});
	my ($rem, $rem_notice) = agent_team_remove_member($common, $from_team, $agent);
	if (!$rem) {
		return (undef, $rem_notice || "could not leave team $from_team");
	}
	my ($added, $add_err) = agent_team_add_member($common, $to_team, $agent,
		role => $a{'role'} // 'worker',
		status => (defined $a{'status'} && length $a{'status'}) ? $a{'status'} : 'ready',
		thread => $thread, host => $host);
	if ($add_err) {
		# Roll the membership back so the refusal leaves the worker where it was.
		agent_team_add_member($common, $from_team, $agent,
			role => ($prev->{'role'} // 'worker'), status => ($prev->{'status'} // 'busy'),
			thread => $prev->{'thread'}, host => $prev->{'host'});
		return (undef, $add_err);
	}
	my $leader = $added->{'leader'};
	my $notify = exists $a{'notify'} ? ($a{'notify'} ? 1 : 0) : 1;
	my ($note, $note_err);
	if ($notify) {
		if (!defined $leader || !length $leader) {
			$note_err = 'no leader to notify (pass --leader A)';
		}
		else {
			my $char = ($rec0 && defined $rec0->{'character'} && length $rec0->{'character'}) ? ' as ' . $rec0->{'character'} : '';
			my $text = "team $to_team: worker $agent reassigned from team $from_team$char. "
				. "You are the leader ($leader) of team $to_team. "
				. "Delegate a disjoint slice: agent_teams.pl send --id $to_team --from $leader --to team:$to_team/$agent --type assign --corr <corr> --text \"...\"; "
				. "collect ack/result with: agent_teams.pl wait --id $to_team --agent $leader; "
				. "heartbeat and lease/reap recover a lost worker.";
			my ($m, $se) = agent_team_send($common, $to_team,
				(defined $a{'from'} && length $a{'from'}) ? $a{'from'} : 'owner',
				'leader', $text, type => 'join', priority => 'high',
				worktree => $a{'worktree'}, branch => $a{'branch'});
			if ($se) { $note_err = $se; } else { $note = $m; }
		}
	}
	my ($busy, $busy_err);
	if ($rec0) {
		($busy, $busy_err) = agent_team_with_lock($common, sub {
			my $r = agent_peasant_load($common, $agent);
			return (undef, "no peasant $agent") unless $r;
			my $now = _peasant_now();
			$r->{'status'}    = 'busy';
			$r->{'team_id'}   = $to_team;
			$r->{'joined_at'} = $now;
			$r->{'last_seen'} = $now;
			delete @{$r}{qw(reserved_at reserved_by reserved_until)};
			agent_peasant_write($common, $r);
			return ($r, '');
		});
	}
	return ({
		peasant => ($busy || $rec0),
		team => $added,
		from_team => $from_team,
		notified => $note,
		notice => $note_err || ($busy_err ? $busy_err : undef),
	}, '');
}

# Reap the pool: an idle record whose lease is past (or whose 30-minute park
# ceiling is reached) is off lease and removed, and returned for the caller.
# A stale reservation is reconciled against the team (busy if the add landed,
# idle otherwise) so a crash mid-conscription does not strand the record.
sub agent_peasant_reap_expired {
	my ($common, %a) = @_;
	return agent_team_with_lock($common, sub {
		my $now = _peasant_now();
		my $dir = agent_peasant_dir($common);
		my @expired;
		opendir(my $dh, $dir) or return (\@expired, '');
		my @names = sort grep { /\.json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			my $path = "$dir/$name";
			my $rec = agent_team_read_json($path);
			next unless ref $rec eq 'HASH' && agent_peasant_valid_agent($rec->{'agent'});
			my $agent = $rec->{'agent'};
			my $status = $rec->{'status'} // 'idle';
			if ($status eq 'reserved') {
				my $until = int($rec->{'reserved_until'} || 0);
				next unless $until && $until <= $now;
				my $tin = $rec->{'team_id'} // '';
				my $in_team = 0;
				if (length $tin) {
					my $roster = agent_team_read_json(agent_team_teams_dir($common) . "/$tin.json");
					$in_team = 1 if ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH' && $roster->{'members'}{$agent};
				}
				if ($in_team) {
					$rec->{'status'} = 'busy';
					$rec->{'last_seen'} = $now;
				}
				else {
					$rec->{'status'} = 'idle';
					delete @{$rec}{qw(team_id reserved_at reserved_by reserved_until)};
				}
				agent_peasant_write($common, $rec);
				next;
			}
			next unless $status eq 'idle';
			my $parked = int($rec->{'parked_at'} || 0);
			my $until  = int($rec->{'lease_until'} || 0);
			my $cap    = $parked + $MAX_LEASE;
			my $dead   = ($until && $until <= $now) || ($parked && $cap <= $now) ? 1 : 0;
			next unless $dead;
			unlink $path;
			push @expired, {
				agent => $agent,
				(defined $rec->{'character'} ? (character => $rec->{'character'}) : ()),
				(defined $rec->{'model'} ? (model => $rec->{'model'}) : ()),
				(defined $rec->{'thread'} ? (thread => $rec->{'thread'}) : ()),
				(defined $rec->{'host'} ? (host => $rec->{'host'}) : ()),
				(defined $rec->{'parked_at'} ? (parked_at => $rec->{'parked_at'}) : ()),
				(defined $rec->{'lease_until'} ? (lease_until => $rec->{'lease_until'}) : ()),
				expired_at => $now,
				reason => 'lease_expired',
			};
		}
		return (\@expired, '');
	});
}

1;
