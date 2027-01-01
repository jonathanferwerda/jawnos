#!/usr/bin/perl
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

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;

use Digest::SHA qw(sha1_hex);
use File::Path qw(make_path);
use JSON::PP ();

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

# Resolve the worker's human-readable name: an explicit name is registered for
# the agent (AgentNames.pm), otherwise the agent's existing name is used.
sub _peasant_name_for {
	my ($common, $agent, $want) = @_;
	if (defined $want && !ref $want && length "$want") {
		my ($rec, $err) = &subs::agent_name_set($common, $agent, "$want", no_park => 1);
		return (undef, $err) if $err;
		return ($rec->{'name'}, '');
	}
	my $name = eval { &subs::agent_name_for($common, $agent) } // '';
	return ($name, '');
}

sub _peasant_touch_name {
	my ($common, $agent) = @_;
	eval { &subs::agent_name_touch($common, $agent) } if ($_subs_provides->('agent_name_touch'));
	return;
}

sub _peasant_display {
	my ($rec, $agent) = @_;
	my $name = (ref $rec eq 'HASH' && defined $rec->{'name'} && !ref $rec->{'name'}) ? "$rec->{'name'}" : '';
	return length $name ? "$name ($agent)" : "$agent";
}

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

# Team whose leader seat the agent holds (or where its roster role is leader),
# '' when it leads no team. A team leader belongs to its team and is never an
# idle worker in the pool.
sub _peasant_leader_team {
	my ($common, $agent) = @_;
	return '' unless agent_peasant_valid_agent($agent);
	my $tdir = agent_team_teams_dir($common);
	opendir(my $dh, $tdir) or return '';
	my @names = sort grep { /^[A-Za-z0-9_.-]+\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $roster = agent_team_read_json("$tdir/$name");
		next unless ref $roster eq 'HASH';
		my $tid = (defined $roster->{'id'} && !ref $roster->{'id'} && length "$roster->{'id'}")
			? "$roster->{'id'}" : ($name =~ s/\.json$//r);
		my $lead = (defined $roster->{'leader'} && !ref $roster->{'leader'}) ? "$roster->{'leader'}" : '';
		return $tid if length $lead && $lead eq "$agent";
		my $m = (ref $roster->{'members'} eq 'HASH') ? $roster->{'members'}{$agent} : undef;
		return $tid if ref $m eq 'HASH' && (($m->{'role'} // '') eq 'leader');
	}
	return '';
}

sub agent_peasant_register {
	my ($common, %a) = @_;
	my $agent = $a{'agent'};
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	my ($rec, $err) = agent_team_with_lock($common, sub {
		my $now = _peasant_now();
		my $existing = agent_peasant_load($common, $agent);
		my $leads = _peasant_leader_team($common, $agent);
		if (length $leads) {
			if ($existing) {
				$existing->{'status'} = 'busy';
				$existing->{'team_id'} = $leads;
				$existing->{'last_seen'} = $now;
				delete @{$existing}{qw(reserved_at reserved_by reserved_until loitering loiter_since)};
				agent_peasant_write($common, $existing);
			}
			return (undef, "agent $agent leads team $leads; a team leader is not parked in the peasantry");
		}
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
		my ($pname, $nerr) = _peasant_name_for($common, $agent, $a{'name'});
		return (undef, $nerr) if $nerr;
		$rec->{'name'} = $pname if defined $pname && length $pname;
		$rec->{'status'}      = 'idle';
		$rec->{'thread'}       = $a{'thread'}       if defined $a{'thread'};
		$rec->{'host'}         = $a{'host'}         if defined $a{'host'};
		$rec->{'character'}    = $a{'character'}    if defined $a{'character'};
		$rec->{'model'}        = $a{'model'}        if defined $a{'model'};
		$rec->{'model_reason'} = $a{'model_reason'} if defined $a{'model_reason'};
		$rec->{'caps'}         = _peasant_caps($a{'capabilities'}) if defined $a{'capabilities'};
		$rec->{'note'}         = $a{'note'}         if defined $a{'note'};
		agent_peasant_apply_model($rec, model => $a{'model'}, role => 'coding_assistant')
			if (defined $a{'character'} && length $a{'character'}) || (defined $a{'model'} && length $a{'model'});
		$rec->{'parked_at'}   = $now;
		$rec->{'lease_ttl'}   = $ttl;
		$rec->{'lease_until'} = $now + $ttl;
		$rec->{'last_seen'}   = $now;
		delete @{$rec}{qw(team_id reserved_at reserved_by reserved_until)};
		agent_peasant_write($common, $rec);
		return ($rec, '');
	});
	return (undef, $err) if $err;
	# A worker parked in the pool while its live claim links a slice of a
	# roadmap with more than three slices gets that roadmap's team created.
	# The sweep passes no_roadmap_team so it creates and reports the team in
	# one pass after parking.
	eval { agent_peasant_ensure_roadmap_team($common, $agent) }
		unless $a{'no_roadmap_team'};
	my $fresh = agent_peasant_load($common, $agent);
	$rec = $fresh if $fresh;
	return ($rec, '');
}

# Park a newly named agent in the idle pool unless it is already on a team or
# has a peasant record. Called from agent_name_set (AgentNames.pm) as soon as a
# name is taken, so an agent shows on the Teams board without waiting for a
# claim; a team member is left to its roster and an existing record is kept
# as it is. Errors are returned here and ignored by the caller so naming never
# fails on the pool.
# Keep a team member out of the idle pool: an existing pool record is marked
# busy on the team (never idle, reserved or loitering) so it is not listed as
# an available worker and cannot be conscripted. A team leader's record is held
# the same way when the leader seat is set. No record is created when the agent
# has none. Takes the board lock itself; returns the updated record or undef.
sub agent_peasant_hold_in_team {
	my ($common, $agent, $team) = @_;
	return undef unless agent_peasant_valid_agent($agent);
	$team = defined $team && !ref $team ? "$team" : '';
	$team =~ s/^\s+|\s+$//g;
	return undef unless length $team;
	my ($rec) = agent_team_with_lock($common, sub {
		my $r = agent_peasant_load($common, $agent);
		return (undef, '') unless $r;
		my $now = _peasant_now();
		$r->{'status'}    = 'busy';
		$r->{'team_id'}   = $team;
		$r->{'joined_at'} = $now unless defined $r->{'joined_at'} && !ref $r->{'joined_at'} && length $r->{'joined_at'};
		$r->{'last_seen'} = $now;
		delete @{$r}{qw(reserved_at reserved_by reserved_until loitering loiter_since)};
		agent_peasant_write($common, $r);
		return ($r, '');
	});
	return $rec;
}

sub agent_peasant_park_named {
	my ($common, $agent, %a) = @_;
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	return (undef, 'board required') unless defined $common && !ref $common && length "$common";
	my $leads = _peasant_leader_team($common, $agent);
	if (length $leads) {
		agent_peasant_hold_in_team($common, $agent, $leads);
		return (undef, '');
	}
	my $existing = agent_peasant_load($common, $agent);
	if ($existing) {
		# A rename after the given name should show on the pool record too.
		my $name = eval { &subs::agent_name_for($common, $agent) } // '';
		if (defined $name && length $name && ($existing->{'name'} // '') ne $name) {
			$existing->{'name'} = $name;
			agent_peasant_write($common, $existing);
		}
		return ($existing, '');
	}
	return (undef, '') if length agent_peasant_team_for($common, $agent);
	my $note = (defined $a{'note'} && !ref $a{'note'} && length "$a{'note'}")
		? "$a{'note'}" : 'auto-parked when named';
	return agent_peasant_register($common, agent => $agent, note => $note);
}

sub agent_peasant_heartbeat {
	my ($common, $agent, %a) = @_;
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	return agent_team_with_lock($common, sub {
		my $rec = agent_peasant_load($common, $agent);
		return (undef, "no peasant $agent") unless $rec;
		my $now = _peasant_now();
		if (($rec->{'status'} // '') eq 'idle') {
			my $leads = _peasant_leader_team($common, $agent);
			if (length $leads) {
				$rec->{'status'} = 'busy';
				$rec->{'team_id'} = $leads;
				$rec->{'last_seen'} = $now;
				delete @{$rec}{qw(reserved_at reserved_by reserved_until loitering loiter_since)};
				agent_peasant_write($common, $rec);
				return (undef, "agent $agent leads team $leads; a team leader is not in the idle pool");
			}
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
		_peasant_touch_name($common, $agent);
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
			next if length _peasant_leader_team($common, $rec->{'agent'});
			push @rows, $rec;
		}
		@rows = sort {
			($a->{'status'} // '') cmp ($b->{'status'} // '') || ($a->{'agent'} // '') cmp ($b->{'agent'} // '')
		} @rows;
		return (\@rows, '');
	});
}

# Goodbye before return: release every live claim held by an agent. An
# agent that returns to the pool (or leaves it) while still holding a claim
# leaves that claim to go stale on the board; the later prune/reconcile then
# reopens its job and a leader can hand a finished slice out again. So the
# return/remove paths below call this BEFORE parking or dropping the
# peasant record - the claim half of agent_goodbye.pl, enforced in code so
# no return path can skip it. Matching follows the claim board's owner rule
# plus the scoped-prefix form (agent mcp:zed/<scope> holds claims as
# mcp:zed/<scope>/... and under its registered name). Caller holds the board
# lock when `locked` is set; otherwise the release takes it. Returns the
# released rows ({id, agent, task}).
sub _peasant_release_agent_claims {
	my ($common, $agent, %o) = @_;
	return [] unless agent_peasant_valid_agent($agent);
	my $do = sub {
		my $board = agent_team_board_dir($common);
		my @released;
		my $rec = agent_peasant_load($common, $agent);
		my $name = (ref $rec eq 'HASH' && defined $rec->{'name'} && !ref $rec->{'name'}) ? "$rec->{'name'}" : '';
		opendir(my $dh, $board) or return [];
		my @names = sort grep { /^\d+[.]json$/ } readdir($dh);
		closedir $dh;
		for my $name_file (@names) {
			my $path = "$board/$name_file";
			my $c = agent_team_read_json($path);
			next unless ref $c eq 'HASH';
			my $cagent = (defined $c->{'agent'} && !ref $c->{'agent'}) ? "$c->{'agent'}" : '';
			next unless length $cagent;
			my $hit = ($cagent eq $agent || index($cagent, "$agent/") == 0);
			$hit = 1 if length $name && $cagent eq $name;
			next unless $hit;
			my $cid = (defined $c->{'id'} && !ref $c->{'id'} && length $c->{'id'})
				? "$c->{'id'}" : ($name_file =~ s/[.]json$//r);
			if (unlink $path) {
				push @released, {
					id => $cid, agent => $cagent,
					task => (defined $c->{'task'} && !ref $c->{'task'}) ? "$c->{'task'}" : '',
				};
			}
		}
		return \@released;
	};
	return $o{'locked'} ? ($do->() || []) : (agent_team_with_lock($common, $do) || []);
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
		# Goodbye before leaving the pool: an idle record can still hold a
		# live claim (returned separately), and it must not outlive the agent.
		my $released = _peasant_release_agent_claims($common, $agent, locked => 1);
		unlink agent_peasant_path($common, $agent);
		$rec->{'claims_released'} = $released;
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
		my $leads = _peasant_leader_team($common, $agent);
		return (undef, "agent $agent leads team $leads; a team leader cannot be conscripted") if length $leads;
		my $r = agent_peasant_load($common, $agent);
		return (undef, "no peasant $agent") unless $r;
		my $status = $r->{'status'} // 'idle';
		if ($status ne 'idle') {
			my $where = ($r->{'team_id'} // '') ? " on team $r->{team_id}" : '';
			return (undef, "peasant $agent is $status$where");
		}
		my $on = agent_peasant_team_for($common, $agent);
		return (undef, "agent $agent is already on team $on; return it or move it first") if length $on;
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
	agent_peasant_apply_model($rec, role => 'coding_assistant')
		if (defined $rec->{'character'} && length $rec->{'character'})
			&& !(defined $rec->{'model'} && length $rec->{'model'});
	my ($roster, $add_err) = agent_team_add_member($common, $team, $agent,
		role => $a{'role'} // 'worker',
		status => (defined $a{'status'} && length $a{'status'}) ? $a{'status'} : 'ready',
		thread => $thread, host => $host,
		character => $rec->{'character'}, model => $rec->{'model'},
		model_reason => $rec->{'model_reason'}, model_source => $rec->{'model_source'},
		work_profile => $rec->{'work_profile'},
		(defined $rec->{'name'} && length $rec->{'name'} ? (name => $rec->{'name'}) : ()));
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
			my $disp = _peasant_display($rec, $agent);
			my $text = "team $team: worker $disp joined from the peasantry$char$model$where. "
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
		delete @{$r}{qw(reserved_at reserved_by reserved_until loitering loiter_since)};
		agent_peasant_apply_model($r, role => 'coding_assistant')
			if (defined $r->{'character'} && length $r->{'character'})
				&& !(defined $r->{'model'} && length $r->{'model'});
		agent_peasant_write($common, $r);
		return ($r, '');
	});
	if ($busy && ref $busy eq 'HASH') {
		agent_team_add_member($common, $team, $agent,
			role => $a{'role'} // 'worker', thread => $thread, host => $host,
			character => $busy->{'character'}, model => $busy->{'model'},
			model_reason => $busy->{'model_reason'}, model_source => $busy->{'model_source'},
			work_profile => $busy->{'work_profile'},
			(defined $busy->{'name'} && length $busy->{'name'} ? (name => $busy->{'name'}) : ()));
	}

	return ({
		peasant => ($busy || $rec),
		team => $roster,
		notified => $note,
		notice => $note_err || ($busy_err ? $busy_err : undef),
	}, '');
}

# Return a worker from its team to the peasantry (or turn a parked record
# idle again). Removing the team member uses the existing roster helper, which
# drops the leader seat when the worker was the leader.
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
		agent_peasant_apply_model($r, model => $a{'model'}, role => 'coding_assistant')
			if (defined $r->{'character'} && length $r->{'character'}) || (defined $a{'model'} && length $a{'model'});
		$r->{'parked_at'}    = $now;
		$r->{'lease_ttl'}    = $ttl;
		$r->{'lease_until'}  = $now + $ttl;
		$r->{'last_seen'}    = $now;
		# A worker returned after a completed job loiters in the pool for the
		# next assignment, until its context is over the limit.
		$r->{'loitering'}    = 1;
		$r->{'loiter_since'} = $now;
		_peasant_touch_name($common, $agent);
		# Goodbye before return: release the agent's live claims before it
		# is parked idle/loitering, so no claim goes stale behind a returned
		# worker for a later prune to reopen its (finished) job against.
		# Every return path (CLI result, assignment update, move to the
		# pool, the board) funnels through here, so none can skip it.
		my $released = _peasant_release_agent_claims($common, $agent, locked => 1);
		agent_peasant_write($common, $r);
		return ({ peasant => $r, notice => $notice, claims_released => $released }, '');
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
		thread => $thread, host => $host,
		character => ($rec0 ? $rec0->{'character'} : $prev->{'character'}),
		model => ($rec0 ? $rec0->{'model'} : $prev->{'model'}),
		model_reason => ($rec0 ? $rec0->{'model_reason'} : $prev->{'model_reason'}),
		model_source => ($rec0 ? $rec0->{'model_source'} : $prev->{'model_source'}),
		work_profile => ($rec0 ? $rec0->{'work_profile'} : $prev->{'work_profile'}),
		name => ($rec0 && defined $rec0->{'name'} && length $rec0->{'name'}) ? $rec0->{'name'}
			: (($prev && defined $prev->{'name'} && length $prev->{'name'}) ? $prev->{'name'} : undef));
	if ($add_err) {
		# Roll the membership back so the refusal leaves the worker where it was.
		agent_team_add_member($common, $from_team, $agent,
			role => ($prev->{'role'} // 'worker'), status => ($prev->{'status'} // 'busy'),
			thread => $prev->{'thread'}, host => $prev->{'host'},
			character => $prev->{'character'}, model => $prev->{'model'},
			model_reason => $prev->{'model_reason'}, model_source => $prev->{'model_source'},
			work_profile => $prev->{'work_profile'},
			(defined $prev->{'name'} && length $prev->{'name'} ? (name => $prev->{'name'}) : ()));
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
			my $disp = _peasant_display($rec0, $agent);
			my $text = "team $to_team: worker $disp reassigned from team $from_team$char. "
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
			# A busy pool record for an IDE (mcp) agent that has not been seen for
			# seven minutes and is not running a command is an active worker that
			# no longer exists: drop the record so the Teams board and leaders stop
			# treating it as a live worker. Its name record and agent id (uuid) are
			# left untouched so it keeps the same identity when it returns.
			if ($agent =~ m{^mcp(?:[:/]|$)}) {
				my $tin = $rec->{'team_id'} // '';
				my ($in_team, $rmem) = (0, undef);
				if (length $tin) {
					my $roster = agent_team_read_json(agent_team_teams_dir($common) . "/$tin.json");
					if (ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH'
						&& ref $roster->{'members'}{$agent} eq 'HASH') {
						$in_team = 1;
						$rmem = $roster->{'members'}{$agent};
					}
				}
				my $stale = 0;
				if ($in_team) {
					$stale = 1 if ($_subs_provides->('agent_team_member_is_stale'))
						&& &subs::agent_team_member_is_stale($common, $agent, $rmem, now => $now);
				}
				else {
					my $seen = int($rec->{'last_seen'} || $rec->{'updated_at'} || 0);
					my $window = ($_subs_provides->('agent_team_ide_stale_secs'))
						? &subs::agent_team_ide_stale_secs() : 420;
					$stale = 1 if $seen > 0 && ($now - $seen) > $window;
					$stale = 0 if ($_subs_provides->('agent_team_agent_running_command'))
						&& &subs::agent_team_agent_running_command($common, $agent, now => $now);
				}
				if ($stale && $status ne 'idle') {
					unlink $path;
					push @expired, {
						agent => $agent,
						(defined $rec->{'name'} ? (name => $rec->{'name'}) : ()),
						(defined $rec->{'team_id'} ? (team => $rec->{'team_id'}) : ()),
						expired_at => $now,
						reason => 'stale_ide',
					};
					next;
				}
			}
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
				(defined $rec->{'name'} ? (name => $rec->{'name'}) : ()),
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

# Park (if needed) and wait in the peasantry for conscription or an assign.
# One pass checks the pool record, the team roster and its assignments; the
# loop sleeps between passes (no busy-poll) and never outlives the 30-minute
# park ceiling. At the cap the record is off lease and removed.
# New messages addressed to the peasant since its loiter began: the await's
# message wake. A leader's note, reply or assign (with or without a job id)
# ends the wait so the worker reads and acts instead of loitering past it.
sub _peasant_mail_since {
	my ($common, $given) = @_;
	return int($given) if defined $given && !ref $given && "$given" =~ /^\d+$/;
	my $since = 0;
	my $mdir = agent_team_messages_dir($common);
	if (defined $mdir && length $mdir && -d $mdir && opendir(my $dh, $mdir)) {
		for my $n (readdir($dh)) {
			$since = $1 + 0 if $n =~ /^(\d+)\.json$/ && ($1 + 0) > $since;
		}
		closedir $dh;
	}
	return $since;
}

sub _peasant_mail_for {
	my ($common, $m, $agent) = @_;
	return 0 unless ref $m eq 'HASH' && agent_peasant_valid_agent($agent);
	my $prio = lc($m->{'priority'} // 'normal');
	return 1 if $prio eq 'emergency';
	for my $a (@{ ref $m->{'to_agents'} eq 'ARRAY' ? $m->{'to_agents'} : [] }) {
		return 1 if defined $a && !ref $a && "$a" eq "$agent";
	}
	my $name = eval { &subs::agent_name_for($common, $agent) } // '';
	$name = '' unless defined $name && !ref $name;
	my @to;
	push @to, $m->{'to'} if defined $m->{'to'} && !ref $m->{'to'};
	for my $raw (@to) {
		for my $t (split /,/, $raw) {
			$t =~ s/^\s+|\s+$//g;
			next unless length $t;
			return 1 if $t eq 'all' || $t eq "$agent";
			return 1 if length $name && lc($t) eq lc($name);
			if ($t =~ m{^team:([A-Za-z0-9_.-]+)/(.+)$}) {
				my ($tid, $who) = ($1, $2);
				$who =~ s/^\s+|\s+$//g;
				return 1 if $who eq "$agent";
				return 1 if length $name && lc($who) eq lc($name);
				my $roster = agent_team_read_json(agent_team_teams_dir($common) . "/$tid.json");
				my $lead = ref $roster eq 'HASH' ? ($roster->{'leader'} // '') : '';
				return 1 if length $lead && $lead eq "$agent" && $who eq 'leader';
			}
		}
	}
	if (defined $m->{'to'} && !ref $m->{'to'} && $m->{'to'} eq 'leader') {
		my $team = agent_peasant_team_for($common, $agent);
		if (length $team) {
			my $roster = agent_team_read_json(agent_team_teams_dir($common) . "/$team.json");
			my $lead = ref $roster eq 'HASH' ? ($roster->{'leader'} // '') : '';
			return 1 if length $lead && $lead eq "$agent";
		}
	}
	return 0;
}

# Scan the shared messages dir for new messages addressed to the agent. The
# directory is stat-keyed so an unchanged board is not re-read; only files
# newer than $since are decoded once. Returns an arrayref of message hashes.
sub _peasant_new_mail {
	my ($common, $agent, $since, $state) = @_;
	return [] unless agent_peasant_valid_agent($agent);
	$state = {} unless ref $state eq 'HASH';
	my $mdir = agent_team_messages_dir($common);
	return [] unless defined $mdir && length $mdir && -d $mdir;
	my @st = stat($mdir);
	my $sig = @st ? join(':', $st[1], $st[7], $st[9]) : '';
	my $now = _peasant_now();
	if (length $sig && defined $state->{'sig'} && $state->{'sig'} eq $sig
		&& $state->{'scanned'} && $now < (($st[9] || 0) + 2)) {
		return $state->{'pending'} || [];
	}
	$state->{'sig'} = $sig;
	$state->{'scanned'} = 1;
	opendir(my $dh, $mdir) or return [];
	my @ids = sort { $a <=> $b } map { /^(\d+)\.json$/ ? $1 + 0 : () } readdir($dh);
	closedir $dh;
	my %seen = %{ ref $state->{'seen'} eq 'HASH' ? $state->{'seen'} : {} };
	my @out;
	my $base = $since + 0;
	for my $mid (@ids) {
		next if $mid <= $base;
		next if $seen{$mid}++;
		my $m = agent_team_read_json(sprintf('%s/%08d.json', $mdir, $mid));
		next unless ref $m eq 'HASH';
		$m->{'id'} = sprintf('%08d', $mid) unless defined $m->{'id'} && !ref $m->{'id'} && length "$m->{'id'}";
		my $from = defined $m->{'from'} && !ref $m->{'from'} ? "$m->{'from'}" : '';
		next if length $from && $from eq "$agent";
		next unless _peasant_mail_for($common, $m, $agent);
		push @out, $m;
	}
	$state->{'seen'} = \%seen;
	$state->{'pending'} = \@out;
	return \@out;
}

sub agent_peasant_await {
	my ($common, $agent, %a) = @_;
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	my $await_leads = _peasant_leader_team($common, $agent);
	return (undef, "agent $agent leads team $await_leads; a team leader is not parked in the peasantry") if length $await_leads;
	my $wait = (defined $a{'wait'} && !ref $a{'wait'} && "$a{'wait'}" =~ /^\d+$/) ? int($a{'wait'}) : 300;
	$wait = $MAX_LEASE if $wait > $MAX_LEASE;
	$wait = 0 if $wait < 0;
	my $rec = agent_peasant_load($common, $agent);
	if (!$rec) {
		my ($r, $err) = agent_peasant_register($common, agent => $agent, %a);
		return (undef, $err) if $err;
		$rec = $r;
	}
	# A worker over the context limit stops loitering rather than waiting for
	# another job; under it, it loiters here until a job is assigned.
	my ($loop) = agent_peasant_loop_next($common, $agent,
		(defined $a{'context_pct'} ? (context_pct => $a{'context_pct'}) : ()),
		(defined $a{'conversation'} ? (conversation => $a{'conversation'}) : ()));
	if (ref $loop eq 'HASH' && $loop->{'stop'}) {
		$loop->{'waited'} = 0;
		$loop->{'loitering'} = 0;
		return ($loop, '');
	}
	eval { agent_peasant_loiter_mark($common, $agent,
		(defined $loop->{'context_pct'} ? (context_pct => $loop->{'context_pct'}) : ())) };
	my $now0 = _peasant_now();
	my $parked = int($rec->{'parked_at'} || $now0);
	my $cap = $parked + $MAX_LEASE;
	my $deadline = $now0 + $wait;
	$deadline = $cap if $cap < $deadline;
	my $since = _peasant_mail_since($common, $a{'since_id'});
	my $msg_state = {};
	my $board_lib = __FILE__;
	$board_lib =~ s{[^/]+$}{AgentTeamsAssign.pm};
	my $team_lib = __FILE__;
	$team_lib =~ s{[^/]+$}{AgentTeams.pm};
	my $found;
	while (1) {
		my $r = agent_peasant_load($common, $agent);
		if (!$r) {
			$found = { peasant => { agent => $agent, status => 'off_lease' }, off_lease => 1, reason => 'lease_expired', expired_at => _peasant_now() };
			last;
		}
		my $status = $r->{'status'} // 'idle';
		my $team_id = $r->{'team_id'} // '';
		$team_id = agent_peasant_team_for($common, $agent) unless length $team_id;
		if ($status ne 'idle' && length $team_id) {
			my $roster = agent_team_read_json(agent_team_teams_dir($common) . "/$team_id.json");
			my @assigns;
			my $as = (ref $roster eq 'HASH' && ref $roster->{'assignments'} eq 'HASH') ? $roster->{'assignments'} : {};
			for my $corr (sort keys %$as) {
				my $a2 = $as->{$corr};
				next unless ref $a2 eq 'HASH';
				next if defined $a2->{'worker'} && length $a2->{'worker'} && $a2->{'worker'} ne $agent;
				push @assigns, $a2;
			}
			$found = { peasant => $r, team => $roster, team_id => $team_id, status => $status, assignments => \@assigns, conscripted => 1 };
			last;
		}
		if (length $team_id) {
			my $roster = agent_team_read_json(agent_team_teams_dir($common) . "/$team_id.json");
			my @assigns;
			my $as = (ref $roster eq 'HASH' && ref $roster->{'assignments'} eq 'HASH') ? $roster->{'assignments'} : {};
			for my $corr (sort keys %$as) {
				my $a2 = $as->{$corr};
				next unless ref $a2 eq 'HASH';
				next if defined $a2->{'worker'} && length $a2->{'worker'} && $a2->{'worker'} ne $agent;
				push @assigns, $a2;
			}
			my $member = (ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH') ? $roster->{'members'}{$agent} : undef;
			if (@assigns || ($member && ref $member eq 'HASH')) {
				$found = { peasant => $r, team => $roster, team_id => $team_id, status => $status, assignments => \@assigns, conscripted => 1 };
				last;
			}
		}
		# A new team/leader message addressed to the worker wakes the await so
		# it is never left loitering past an instruction (a note, a reply, an
		# assign without a job id). The job wake above still wins when one is
		# assigned.
		my $mail = _peasant_new_mail($common, $agent, $since, $msg_state);
		if (ref $mail eq 'ARRAY' && @$mail) {
			my $roster_m = length $team_id ? agent_team_read_json(agent_team_teams_dir($common) . "/$team_id.json") : undef;
			$found = { peasant => $r, team => $roster_m, team_id => $team_id, status => $status,
				messages => $mail, woken => 'message', loitering => 1 };
			last;
		}
		# An advertised team job board entry wakes the await so an idle worker
		# sees the work and can grab one instead of sitting in loitering.
		{
			require $team_lib if !defined &subs::agent_team_board_dir && -f $team_lib;
			require $board_lib if !defined &subs::agent_team_board_available && -f $board_lib;
			my ($br) = eval { &subs::agent_team_board_available($common, $agent) };
			if (ref $br eq 'HASH' && ref $br->{'jobs'} eq 'ARRAY' && @{ $br->{'jobs'} }) {
				my $roster_b = length $team_id ? agent_team_read_json(agent_team_teams_dir($common) . "/$team_id.json") : undef;
				$found = { peasant => $r, team => $roster_b, team_id => $team_id, status => $status,
					jobs => $br->{'jobs'}, jobs_count => scalar(@{ $br->{'jobs'} }),
					woken => 'board', loitering => 1 };
				last;
			}
		}
		my $t = _peasant_now();
		if ($t >= $cap || ($r->{'lease_until'} && int($r->{'lease_until'}) <= $t)) {
			unlink agent_peasant_path($common, $agent);
			$found = { peasant => { %$r, status => 'off_lease' }, off_lease => 1, reason => 'lease_expired', expired_at => $t };
			last;
		}
		last if $t >= $deadline;
		sleep 1;
	}
	if (!$found) {
		my $r = agent_peasant_load($common, $agent) || { agent => $agent };
		$found = { peasant => $r, pending => 1, team_id => '' };
	}
	$found->{'waited'} = int(_peasant_now() - $now0) if ref $found eq 'HASH';
	if (ref $found eq 'HASH') {
		if ($found->{'pending'}) {
			eval { agent_peasant_loiter_mark($common, $agent); $found->{'loitering'} = 1; };
		}
		elsif (($found->{'woken'} // '') eq 'message') {
			eval { agent_peasant_loiter_mark($common, $agent); $found->{'loitering'} = 1; };
		}
		elsif (($found->{'woken'} // '') eq 'board') {
			eval { agent_peasant_loiter_mark($common, $agent); $found->{'loitering'} = 1; };
		}
		elsif (!$found->{'off_lease'}) {
			eval { agent_peasant_loiter_clear($common, $agent); $found->{'loitering'} = 0; };
		}
		$found->{'context_pct'} = $loop->{'context_pct'}
			if ref $loop eq 'HASH' && defined $loop->{'context_pct'};
		$found->{'context_limit'} = $loop->{'context_limit'}
			if ref $loop eq 'HASH' && defined $loop->{'context_limit'};
		$found->{'loop'} = $loop->{'loop'} if ref $loop eq 'HASH' && defined $loop->{'loop'};
	}
	return ($found, '');
}

# House override map for character_models (JSON object or character=model lines).
sub agent_peasant_character_models {
	my $raw = eval { &subs::setting_grabber({ app => 'mail', setting => 'character_models' }) };
	return {} unless defined $raw && !ref $raw && length $raw;
	my %out;
	my $decoded = eval { JSON::PP->new->utf8->decode($raw) };
	if (ref $decoded eq 'HASH') {
		for my $k (keys %$decoded) {
			next unless defined $k && !ref $k && defined $decoded->{$k} && !ref $decoded->{$k} && length $decoded->{$k};
			$out{$k} = "$decoded->{$k}";
		}
		return \%out;
	}
	for my $line (split /\r?\n/, $raw) {
		$line =~ s/^\s+|\s+$//g;
		next unless length $line && $line !~ /^#/;
		my ($c, $m) = $line =~ /^([^=:]+?)\s*[=:]\s*(.+)$/;
		next unless defined $c && defined $m && length $m;
		$c =~ s/^\s+|\s+$//g;
		$out{$c} = $m if length $c;
	}
	return \%out;
}

# Score reachable catalogue models against a character's work profile, place
# the winner via crew::resolve_model and fall back to crew::choose_model. A
# character_models override is tried first; when it is unreachable the answer
# names that reason and still falls back to a scored model.
sub agent_peasant_resolve_model {
	my ($character, %a) = @_;
	$character = '' unless defined $character && !ref $character;
	my $role = (defined $a{'role'} && !ref $a{'role'} && length $a{'role'}) ? "$a{'role'}" : 'coding_assistant';
	my $profile = ref $a{'profile'} eq 'HASH' ? $a{'profile'} : undef;
	$profile = eval { &subs::guide_character_work_profile($character) }
		if !$profile && length $character;
	$profile = { reasoning => 3, speed => 3, tools => 3, context => 3, vision => 2, cost => 2 }
		unless ref $profile eq 'HASH' && keys %$profile;
	eval { require './perl/crew.pl' } unless defined &crew::resolve_model || defined &crew::choose_model;
	my $try_place = sub {
		my ($m) = @_;
		return ('', '') unless defined $m && length $m;
		my @res = eval { defined &crew::resolve_model ? &crew::resolve_model($m) : () };
		my $err = $@ ? "$@" : '';
		my ($model, $why) = @res ? @res : ('', '');
		$why = $err if length $err && !(defined $why && length $why);
		return (defined $model ? $model : '', (defined $why && length $why) ? $why : 'unreachable');
	};
	my $override_reason = '';
	my $overrides = agent_peasant_character_models();
	if (length $character && ref $overrides eq 'HASH' && defined $overrides->{$character} && length $overrides->{$character}) {
		my $want = $overrides->{$character};
		my ($res, $why) = $try_place->($want);
		return { model => $res, requested => $want, source => 'override', reason => $why, character => $character, profile => $profile } if length $res;
		$override_reason = "character override $want is unreachable: $why";
	}
	my $want_model = (defined $a{'requested'} && !ref $a{'requested'} && length $a{'requested'}) ? "$a{'requested'}" : '';
	if (length $want_model) {
		my ($res, $why) = $try_place->($want_model);
		return { model => $res, requested => $want_model, source => 'requested', reason => $why, character => $character, profile => $profile } if length $res;
		$override_reason = ($override_reason ? "$override_reason; " : '') . "requested model $want_model is unreachable: $why";
	}
	my $cats = eval { &subs::ai_model_catalogue('chat') } || [];
	my @cands;
	for my $g (@{ ref $cats eq 'ARRAY' ? $cats : [] }) {
		next unless ref $g eq 'HASH';
		for my $m (@{ $g->{'models'} || [] }) {
			next unless ref $m eq 'HASH' && defined $m->{'value'} && !ref $m->{'value'} && length $m->{'value'};
			push @cands, { %$m, provider => ($g->{'id'} // '') };
		}
	}
	my $ctx = eval { defined &crew::choice_context ? &crew::choice_context() : undef };
	my @scored;
	for my $m (@cands) {
		my $val = $m->{'value'};
		my $name = lc(($m->{'name'} // '') . ' ' . $val);
		my @caps = @{ (ref $m->{'caps'} eq 'ARRAY') ? $m->{'caps'} : [] };
		my $score = 0;
		my $vision = $profile->{'vision'} // 2;
		if (grep { $_ eq 'vision' } @caps) { $score += $vision >= 3 ? 3 : 1; }
		else { $score -= 3 if $vision >= 4; }
		my $thinks = 0;
		if (($_subs_provides->('ai_model_thinks'))) { my $r = eval { &subs::ai_model_thinks($val) }; $thinks = $r ? 1 : 0; }
		$score += (($profile->{'reasoning'} // 3) >= 4) ? 2 : 1 if $thinks;
		$score -= 2 if ($profile->{'reasoning'} // 3) <= 2 && $name =~ /(?:reason|think|opus|max|pro)\b/;
		if (($_subs_provides->('ai_qualify_cached'))) {
			my $q = eval { &subs::ai_qualify_cached($role, $val) } || eval { &subs::ai_qualify_cached('coding_assistant', $val) };
			if (ref $q eq 'HASH' && defined $q->{'score'}) {
				$score += $q->{'score'} * 1.5;
				$score -= 3 if $q->{'score'} <= 2;
			}
		}
		my $paid = $m->{'paid'} ? 1 : 0;
		my $trial = $m->{'trial'} ? 1 : 0;
		my $cost = $profile->{'cost'} // 2;
		$score -= ($cost >= 4 ? 3 : $cost >= 3 ? 1 : 0) if $paid && !$trial;
		$score += 1 if !$paid || $trial;
		my $bucket = lc($m->{'bucket'} // '');
		$score -= 2 if $bucket =~ /premium|expensive|high/ && $cost >= 3;
		my $speed = $profile->{'speed'} // 3;
		$score += 2 if $speed >= 4 && $name =~ /(?:flash|mini|haiku|small|instant|fast|quick|nano|lite)\b/;
		$score -= 2 if $speed <= 2 && $name =~ /(?:flash|mini|haiku|nano|lite)\b/;
		my $tools = $profile->{'tools'} // 3;
		$score += 1 if $tools >= 4 && $name =~ /(?:instruct|tool|agent|coder|code|reason|pro|plus|large)\b/;
		if ($ctx && defined &crew::model_viable) {
			my ($viable) = eval { &crew::model_viable($val, $ctx) };
			$score += 1 if $viable;
		}
		push @scored, [ $score, $m ];
	}
	@scored = sort { $b->[0] <=> $a->[0] || ($a->[1]{'value'} cmp $b->[1]{'value'}) } @scored;
	my $tried = 0;
	my $tried_reason = '';
	for my $s (@scored) {
		last if $tried >= 8;
		my $val = $s->[1]{'value'};
		my ($res, $why) = $try_place->($val);
		$tried++;
		if (length $res) {
			my $reason = $override_reason ? "$override_reason; fell back to $why" : $why;
			return { model => $res, requested => $val, source => 'profile', reason => $reason, character => $character, profile => $profile, score => $s->[0] };
		}
		$tried_reason = "$val: $why" unless length $tried_reason;
	}
	my @role_pick = eval { defined &crew::choose_model ? &crew::choose_model($role) : () };
	if (@role_pick && defined $role_pick[0] && length $role_pick[0]) {
		my $reason = ($override_reason ? "$override_reason; " : '')
			. 'role placement: ' . (defined $role_pick[1] && length $role_pick[1] ? $role_pick[1] : 'chosen');
		return { model => $role_pick[0], requested => '', source => 'role', reason => $reason, character => $character, profile => $profile };
	}
	my $reason = $override_reason || $tried_reason || 'no reachable model for the profile';
	return { model => '', requested => '', source => 'none', reason => $reason, character => $character, profile => $profile };
}

# Fill a pool/member record with the character's work profile and resolved model.
sub agent_peasant_apply_model {
	my ($rec, %a) = @_;
	return $rec unless ref $rec eq 'HASH';
	my $char = defined $rec->{'character'} && !ref $rec->{'character'} ? "$rec->{'character'}" : '';
	my $req = (defined $a{'model'} && !ref $a{'model'} && length $a{'model'}) ? "$a{'model'}"
		: (defined $rec->{'model'} && !ref $rec->{'model'} && length $rec->{'model'} ? "$rec->{'model'}" : '');
	return $rec unless length $char || length $req;
	my $bind = agent_peasant_resolve_model($char, requested => $req, role => ($a{'role'} // 'coding_assistant'));
	return $rec unless ref $bind eq 'HASH';
	$rec->{'model'} = $bind->{'model'} if defined $bind->{'model'} && length $bind->{'model'};
	$rec->{'model'} = $req if !(defined $rec->{'model'} && length $rec->{'model'}) && length $req;
	$rec->{'model_reason'} = $bind->{'reason'} if defined $bind->{'reason'};
	$rec->{'model_source'} = $bind->{'source'} if defined $bind->{'source'};
	$rec->{'work_profile'} = $bind->{'profile'} if ref $bind->{'profile'} eq 'HASH';
	return $rec;
}

# The watcher's lifecycle sweep: reap expired team assignment leases and expired
# idle peasants at a bounded cadence. Both reapers take the shared board lock
# themselves, so they run one after the other and never nested; a state file
# keeps the 5-second claim-board watcher from scanning the board every tick.
# Seams (common, now, interval, state_path, state_read, state_write, reap_teams,
# reap_peasants) make it testable on a temp board.
# Epoch seconds from an int/float; board claim and pulse times are seconds,
# but tolerate millisecond epochs (13 digits) as stored in the main DB.
sub _peasant_epoch {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^\d+(?:\.\d+)?$/;
	my $n = 0 + $v;
	$n = int($n > 1e12 ? $n / 1000 : $n);
	return $n > 0 ? $n : undef;
}

# A claim is live while its pulse/updated timestamp is inside its lease. A
# clean release deletes the claim file; a crashed agent stops pulsing and the
# stale lease ages it out.
sub _peasant_claim_is_live {
	my ($c, $now) = @_;
	return 0 unless ref $c eq 'HASH';
	my $updated = _peasant_epoch($c->{'updated'} // $c->{'started'});
	my $pulse   = _peasant_epoch($c->{'pulse'});
	$pulse = $updated unless defined $pulse;
	return 0 unless defined $pulse;
	$now = _peasant_now() unless defined $now && "$now" =~ /^\d+$/;
	my $age = $now - $pulse;
	$age = 0 if $age < 0;
	my $lease = int($c->{'lease_ttl'} // 0);
	$lease = 3600 if $lease <= 0;
	return $age < $lease ? 1 : 0;
}

# Live claim records sit at the board root (agent-claims/*.json under the git
# common dir); rosters, peasants, jobs and messages are in subdirectories.
# Returns rows of {agent,id,claim}. A missing board or bad record yields none.
sub _peasant_active_claim_agents {
	my ($common, $now) = @_;
	my $board = agent_team_board_dir($common);
	opendir(my $dh, $board) or return ([], '');
	my @names = sort grep { /\.json$/ } readdir($dh);
	closedir $dh;
	my @out;
	for my $name (@names) {
		my $c = agent_team_read_json("$board/$name");
		next unless ref $c eq 'HASH';
		my $agent = $c->{'agent'};
		next unless agent_peasant_valid_agent($agent);
		next unless defined $c->{'pulse'} || defined $c->{'lease_ttl'}
			|| defined $c->{'task'} || defined $c->{'goal'}
			|| defined $c->{'job_id'} || defined $c->{'phase'};
		next unless _peasant_claim_is_live($c, $now);
		my $id = (defined $c->{'id'} && length $c->{'id'}) ? $c->{'id'} : ($name =~ s/\.json$//r);
		push @out, { agent => $agent, id => $id, claim => $c };
	}
	return (\@out, '');
}

# ---- roadmap auto-team ------------------------------------------------------
# An idle pool worker whose live claim links a slice job gets a team created
# automatically when that slice belongs to a roadmap job with more than three
# direct child slices and no team is already associated with the roadmap's
# work. The team is leaderless (an agent takes the lead later) and its root
# job is the roadmap, so the Teams board carries the roadmap lane once.

sub _peasant_job_pad {
	my ($id) = @_;
	return '' unless defined $id && !ref $id;
	my $s = "$id";
	$s =~ s/^\s+|\s+$//g;
	return '' unless length $s;
	return sprintf('%08d', $s) if $s =~ /^\d+$/;
	return $s;
}

sub _peasant_jobs_load {
	my ($common) = @_;
	my %jobs;
	my $dir = agent_team_board_dir($common) . '/jobs';
	opendir(my $dh, $dir) or return \%jobs;
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $job = agent_team_read_json("$dir/$name");
		next unless ref $job eq 'HASH';
		my $id = _peasant_job_pad($job->{'id'});
		$id = _peasant_job_pad($name =~ /^(\d+)\.json$/ ? $1 : '') unless length $id;
		next unless length $id;
		$job->{'id'} = $id;
		my $parent = _peasant_job_pad($job->{'parent_id'});
		$job->{'parent_id'} = $parent if length $parent;
		$jobs{$id} = $job;
	}
	return \%jobs;
}

# Walk a job up its parent_id chain to the roadmap root. Returns [slice, parent,
# ..., roadmap] when the job has at least one existing parent; undef when the
# job is unknown or is itself the root (not a slice of a roadmap).
sub _peasant_job_chain {
	my ($jobs, $id) = @_;
	return undef unless ref $jobs eq 'HASH';
	my $cur = _peasant_job_pad($id);
	return undef unless length $cur && ref $jobs->{$cur} eq 'HASH';
	my @chain = ($cur);
	my %seen = ($cur => 1);
	my $n = 0;
	while ($n++ < 64) {
		my $job = $jobs->{$cur};
		last unless ref $job eq 'HASH';
		my $parent = _peasant_job_pad($job->{'parent_id'});
		last unless length $parent;
		last if $seen{$parent}++;
		my $pjob = $jobs->{$parent};
		last unless ref $pjob eq 'HASH';
		push @chain, $parent;
		$cur = $parent;
	}
	return undef if @chain < 2;
	return \@chain;
}

sub _peasant_job_root {
	my ($jobs, $id) = @_;
	my $cur = _peasant_job_pad($id);
	return '' unless length $cur;
	return $cur unless ref $jobs eq 'HASH' && ref $jobs->{$cur} eq 'HASH';
	my $chain = _peasant_job_chain($jobs, $cur);
	return $chain ? $chain->[-1] : $cur;
}

# Direct child jobs of the roadmap root count as its slices (a slice is a child
# job, labelled slice or not).
sub _peasant_roadmap_slice_count {
	my ($jobs, $root_id) = @_;
	my $root = _peasant_job_pad($root_id);
	return 0 unless length $root && ref $jobs eq 'HASH';
	my $n = 0;
	for my $id (keys %$jobs) {
		my $job = $jobs->{$id};
		next unless ref $job eq 'HASH';
		$n++ if _peasant_job_pad($job->{'parent_id'}) eq $root;
	}
	return $n;
}

# Meaningful words for team/roadmap association and naming: lowercase,
# whitespace-free tokens with short synonyms (db -> database, ui -> interface).
my %PEASANT_TOKEN_ALIAS = (
	db => 'database', sql => 'database', sqlite => 'database', sqlite3 => 'database',
	docs => 'documentation', doc => 'documentation', docx => 'documentation',
	ui => 'interface', ux => 'interface', js => 'javascript',
);
my %PEASANT_TOKEN_STOP = map { $_ => 1 } qw(
	the and for with from that this into onto your our all any not but are was were has have been will can may just only also than then them they its of in on at to by an as is or be do does
	roadmap slice team teams job jobs task tasks open done status child parent work works item items
	build line read write fix fixes add adds new old next
);

sub _peasant_work_tokens {
	my ($text) = @_;
	my %tok;
	return \%tok unless defined $text && !ref $text && length "$text";
	for my $w (split /[^A-Za-z0-9]+/, lc "$text") {
		next unless length $w;
		my $v = $PEASANT_TOKEN_ALIAS{$w};
		$w = $v if defined $v;
		$w =~ s/s$// if length($w) > 4 && !$PEASANT_TOKEN_ALIAS{$w};
		next if length($w) < 3;
		next if $PEASANT_TOKEN_STOP{$w};
		$tok{$w} = 1;
	}
	return \%tok;
}

# A team is associated with the roadmap work when its root_job, a queued job,
# an assignment job or its task resolves to the same roadmap root (or the
# roadmap/slice task), or when the team's id/task shares a meaningful word with
# the roadmap work (for example a db team for a database roadmap).
sub _peasant_team_for_roadmap {
	my ($common, $jobs, $root_id, $chain) = @_;
	my $root = _peasant_job_pad($root_id);
	return '' unless length $root;
	my %chain = map { $_ => 1 } @{ ref $chain eq 'ARRAY' ? $chain : [] };
	my (%tasks, %tokens);
	for my $id (keys %chain) {
		my $j = ref $jobs eq 'HASH' ? $jobs->{$id} : undef;
		next unless ref $j eq 'HASH';
		my $t = defined $j->{'task'} && !ref $j->{'task'} ? "$j->{'task'}" : '';
		$tasks{$t} = 1 if length $t;
		my @bits;
		for my $k (qw(task title labels paths)) {
			my $v = $j->{$k};
			next unless defined $v;
			if (ref $v eq 'ARRAY') { push @bits, map { defined $_ && !ref $_ ? "$_" : () } @$v; }
			elsif (!ref $v && length "$v") { push @bits, "$v"; }
		}
		my $tt = _peasant_work_tokens(join(' ', @bits));
		$tokens{$_} = 1 for keys %$tt;
	}
	my $belongs = sub {
		my ($jid) = @_;
		my $p = _peasant_job_pad($jid);
		return 0 unless length $p;
		return 1 if $p eq $root || $chain{$p};
		return _peasant_job_root($jobs, $p) eq $root ? 1 : 0;
	};
	my $tdir = agent_team_teams_dir($common);
	opendir(my $dh, $tdir) or return '';
	my @names = sort grep { /^[A-Za-z0-9_.-]+\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $roster = agent_team_read_json("$tdir/$name");
		next unless ref $roster eq 'HASH';
		my $tid = (defined $roster->{'id'} && !ref $roster->{'id'} && length "$roster->{'id'}")
			? "$roster->{'id'}" : ($name =~ s/\.json$//r);
		my $rj = defined $roster->{'root_job'} && !ref $roster->{'root_job'} ? "$roster->{'root_job'}" : '';
		return $tid if length $rj && $belongs->($rj);
		if (ref $roster->{'assignments'} eq 'HASH') {
			for my $as (values %{ $roster->{'assignments'} }) {
				next unless ref $as eq 'HASH';
				my $aj = defined $as->{'job'} && !ref $as->{'job'} ? "$as->{'job'}" : '';
				return $tid if length $aj && $belongs->($aj);
			}
		}
		if (ref $roster->{'queue'} eq 'ARRAY') {
			for my $q (@{ $roster->{'queue'} }) {
				my $qj = ref $q eq 'HASH' ? ($q->{'job'} // '') : $q;
				return $tid if defined $qj && !ref $qj && length "$qj" && $belongs->($qj);
			}
		}
		my $task = defined $roster->{'task'} && !ref $roster->{'task'} ? "$roster->{'task'}" : '';
		return $tid if length $task && $tasks{$task};
		if (%tokens) {
			my $name_bits = defined $roster->{'name'} && !ref $roster->{'name'} ? "$roster->{'name'}" : '';
			my $rt = _peasant_work_tokens(join(' ', $tid, $name_bits, $task));
			for my $tk (keys %$rt) {
				return $tid if $tokens{$tk};
			}
		}
	}
	return '';
}

sub _peasant_claim_job_for_agent {
	my ($common, $agent, $now) = @_;
	return '' unless agent_peasant_valid_agent($agent);
	my $board = agent_team_board_dir($common);
	opendir(my $dh, $board) or return '';
	my @names = sort grep { /\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $c = agent_team_read_json("$board/$name");
		next unless ref $c eq 'HASH';
		next unless ($c->{'agent'} // '') eq "$agent";
		next unless defined $c->{'pulse'} || defined $c->{'lease_ttl'}
			|| defined $c->{'task'} || defined $c->{'goal'}
			|| defined $c->{'job_id'} || defined $c->{'phase'};
		next unless _peasant_claim_is_live($c, $now);
		my $jid = _peasant_job_pad($c->{'job_id'});
		return $jid if length $jid;
	}
	return '';
}

# Ensure one idle peasant has a team for the wide roadmap its live claim slices.
# The first idle worker there takes the leader seat: the worker that triggers a
# new team (or finds an empty leaderless one) is conscripted from the peasantry
# into it as leader. A later idle worker on the roadmap joins the existing team
# as a worker and notifies its leader with the high join note.
# Returns ({ created => 0|1, led => 0|1, joined => 0|1, ... }, '') or (undef, $error).
sub agent_peasant_ensure_roadmap_team {
	my ($common, $agent, %o) = @_;
	return ({ created => 0 }, '') unless agent_peasant_valid_agent($agent);
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/)
		? int($o{'now'}) : _peasant_now();
	my $rec = agent_peasant_load($common, $agent);
	return ({ created => 0 }, '') unless $rec && ($rec->{'status'} // 'idle') eq 'idle';
	return ({ created => 0 }, '') if length agent_peasant_team_for($common, $agent);
	my $claim = ref $o{'claim'} eq 'HASH' ? $o{'claim'} : undef;
	my $job_id = $claim ? _peasant_job_pad($claim->{'job_id'})
		: _peasant_claim_job_for_agent($common, $agent, $now);
	return ({ created => 0 }, '') unless length $job_id;
	my $jobs = ref $o{'jobs'} eq 'HASH' ? $o{'jobs'} : _peasant_jobs_load($common);
	my $chain = _peasant_job_chain($jobs, $job_id);
	return ({ created => 0 }, '') unless $chain;
	my $root_id = $chain->[-1];
	my $slices = _peasant_roadmap_slice_count($jobs, $root_id);
	return ({ created => 0 }, '') unless $slices > 3;
	my $existing = _peasant_team_for_roadmap($common, $jobs, $root_id, $chain);
	my $team_id = $existing;
	my $made_team = 0;
	my ($has_leader, $has_members) = (0, 0);
	my $lead = '';
	unless (length $team_id) {
		my $roadmap = $jobs->{$root_id};
		my $task = (ref $roadmap eq 'HASH' && defined $roadmap->{'task'} && !ref $roadmap->{'task'})
			? "$roadmap->{'task'}" : '';
		my %args = (root_job => $root_id, chain_jobs => [ @{ $chain || [] } ]);
		$args{'task'} = $task if length $task;
		if (ref $roadmap eq 'HASH') {
			my @bits;
			for my $k (qw(task title labels paths)) {
				my $v = $roadmap->{$k};
				next unless defined $v;
				if (ref $v eq 'ARRAY') { push @bits, map { defined $_ && !ref $_ ? "$_" : () } @$v; }
				elsif (!ref $v && length "$v") { push @bits, "$v"; }
			}
			$args{'title'} = $roadmap->{'title'} if defined $roadmap->{'title'} && !ref $roadmap->{'title'};
			$args{'labels'} = $roadmap->{'labels'} if ref $roadmap->{'labels'} eq 'ARRAY';
			$args{'paths'} = $roadmap->{'paths'} if ref $roadmap->{'paths'} eq 'ARRAY';
			my $ctx = join(' ', @bits);
			$args{'name_context'} = $ctx if length $ctx;
		}
		my ($team, $err) = agent_team_create($common, %args);
		return (undef, $err || 'could not create the roadmap team')
			if $err || ref $team ne 'HASH';
		$team_id = $team->{'id'} // '';
		if ($team->{'reused'}) {
			my $members = ref $team->{'members'} eq 'HASH' ? $team->{'members'} : {};
			$lead = defined $team->{'leader'} && !ref $team->{'leader'} ? "$team->{'leader'}" : '';
			$has_leader = length($lead) ? 1 : 0;
			$has_members = keys %$members ? 1 : 0;
		} else {
			$made_team = 1;
		}
	}
	else {
		my ($roster, $lerr) = agent_team_load($common, $team_id);
		return ({ created => 0, team => $team_id, roadmap => $root_id }, '')
			if $lerr || ref $roster ne 'HASH';
		my $members = ref $roster->{'members'} eq 'HASH' ? $roster->{'members'} : {};
		$lead = defined $roster->{'leader'} && !ref $roster->{'leader'} ? "$roster->{'leader'}" : '';
		$has_leader = length($lead) ? 1 : 0;
		$has_members = keys %$members ? 1 : 0;
	}
	# An empty leaderless lane (new or existing) is the case where the waiting
	# worker is first there and takes the leader seat; otherwise they join the
	# existing team as a worker (silent when the team has no leader yet).
	my $as_leader = ($made_team || (!$has_leader && !$has_members)) ? 1 : 0;
	my %take = ($as_leader
		? (leader => $agent, role => 'worker', notify => 0)
		: (role => 'worker', notify => ($has_leader ? 1 : 0)));
	$take{'from'} = 'auto-team';
	my ($taken, $terr) = agent_peasant_take($common, $agent, $team_id, %take);
	if ($terr || ref $taken ne 'HASH') {
		my $why = $terr || ($as_leader ? 'could not add the worker as leader' : 'could not add the worker to the team');
		return (undef, $made_team ? "team $team_id created but $why" : $why);
	}
	my $roster = ref $taken->{'team'} eq 'HASH' ? $taken->{'team'} : undef;
	my $team_lead = $roster
		? (defined $roster->{'leader'} && !ref $roster->{'leader'} ? "$roster->{'leader'}" : '')
		: $lead;
	return ({
		created => ($made_team ? 1 : 0),
		led => ($as_leader ? 1 : 0),
		joined => ($as_leader ? 0 : 1),
		team_id => $team_id,
		team => $roster,
		roadmap => $root_id,
		slice => $job_id,
		slices => $slices,
		leader => $team_lead,
	}, '');
}

# Sweep live claims whose agent is parked idle in the pool and ensure a team for
# each wide roadmap slice. Returns (\@created, \@errors).
sub _peasant_ensure_roadmap_teams {
	my ($common, $now) = @_;
	$now = _peasant_now() unless defined $now && "$now" =~ /^\d+$/;
	my ($rows) = _peasant_active_claim_agents($common, $now);
	$rows = [] unless ref $rows eq 'ARRAY';
	my $jobs = _peasant_jobs_load($common);
	my (@created, @errors);
	for my $row (@$rows) {
		next unless ref $row eq 'HASH';
		my $agent = $row->{'agent'};
		next unless agent_peasant_valid_agent($agent);
		my $rec = agent_peasant_load($common, $agent);
		next unless $rec && ($rec->{'status'} // 'idle') eq 'idle';
		my ($res, $err) = eval { agent_peasant_ensure_roadmap_team($common, $agent,
			now => $now, claim => $row->{'claim'}, jobs => $jobs) };
		$err = "$@" if $@ && (!defined $err || !length "$err");
		if (defined $err && length "$err") {
			push @errors, "agent $agent: $err";
			next;
		}
		next unless ref $res eq 'HASH' && $res->{'created'};
		push @created, {
			team => ($res->{'team_id'} // ''),
			roadmap => ($res->{'roadmap'} // ''),
			slice => ($res->{'slice'} // ''),
			agent => $agent,
			slices => ($res->{'slices'} // 0),
		};
	}
	return (\@created, \@errors);
}

# Idempotently park active unteamed agents. Team members and busy/reserved
# peasants are left to the roster and take/move flows; register refuses those
# too, so a racing conscript is never overwritten. Existing idle peasants are
# refreshed (lease/parked_at) without clobbering note/character/model.
sub _peasant_park_agents {
	my ($common, $rows) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	my @parked;
	for my $row (@$rows) {
		next unless ref $row eq 'HASH';
		my $agent = $row->{'agent'};
		next unless agent_peasant_valid_agent($agent);
		next if length agent_peasant_team_for($common, $agent);
		my $existing = agent_peasant_load($common, $agent);
		if ($existing) {
			my $st = $existing->{'status'} // 'idle';
			next unless $st eq 'idle';
		}
		my %args = (agent => $agent, no_roadmap_team => 1);
		if (!$existing) {
			my $id = $row->{'id'} // '';
			$args{'note'} = "auto-parked from claim $id" if length $id;
		}
		my ($rec, $err) = agent_peasant_register($common, %args);
		push @parked, { agent => $agent, status => ($rec->{'status'} // 'idle'),
			new => ($existing ? 0 : 1) } if $rec;
	}
	return (\@parked, '');
}

# Default sweep step: scan live claims and park their unteamed agents.
sub _peasant_auto_park_active {
	my ($common, $now) = @_;
	$now = _peasant_now() unless defined $now && "$now" =~ /^\d+$/;
	my ($rows) = _peasant_active_claim_agents($common, $now);
	return _peasant_park_agents($common, $rows);
}

sub agent_peasant_lifecycle_tick {
	my ($common, %o) = @_;
	my $passed_common = (defined $common && !ref $common && length $common) ? 1 : 0;
	$common = (defined $common && !ref $common && length $common) ? "$common" : '';
	if (!length $common) {
		my ($rc, $root) = eval { &subs::land_queue_git('rev-parse', '--show-toplevel') };
		$root =~ s/\s+$// if defined $root;
		$common = eval { &subs::claim_message_common_dir($root) } // ''
			if $rc == 0 && defined $root && length $root;
	}
	return { ok => 0, error => 'no claim board', throttled => 0, teams => 0, peasants => 0, reaped => [] }
		unless length $common;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	# The team job watch rides the same watcher call before the lifecycle
	# throttle, keeping its own 10 s cadence so a leader hears about claimed,
	# stale, closed or changed purview jobs promptly. Test callers passing a
	# temp common keep the watch state under that temp common.
	my $watch_lib = __FILE__;
	$watch_lib =~ s{[^/]+$}{AgentTeamsAssign.pm};
	require $watch_lib if !defined &agent_team_job_watch_tick && -f $watch_lib;
	if (defined &agent_team_job_watch_tick) {
		my %wh = (now => $now);
		if (defined $o{'state_path'} && !ref $o{'state_path'} && length "$o{'state_path'}") {
			$wh{'state_path'} = "$o{'state_path'}.job_watch";
		}
		elsif ($passed_common) {
			$wh{'state_path'} = "$common/team_job_watch_state.json";
		}
		eval { agent_team_job_watch_tick($common, %wh) };
	}
	my $interval = (defined $o{'interval'} && !ref $o{'interval'} && "$o{'interval'}" =~ /^\d+$/) ? int($o{'interval'}) : 60;
	$interval = 1 if $interval < 1;
	my $state_path = (defined $o{'state_path'} && !ref $o{'state_path'} && length $o{'state_path'})
		? "$o{'state_path'}"
		: (eval { &subs::home('~/.president/agent_teams_lifecycle.json') }
			|| (($ENV{'HOME'} // '') . '/.president/agent_teams_lifecycle.json'));
	my $state_read = ref $o{'state_read'} eq 'CODE' ? $o{'state_read'} : sub {
		return {} unless defined $state_path && length $state_path && -f $state_path;
		open(my $fh, '<:raw', $state_path) or return {};
		local $/;
		my $raw = <$fh> // '';
		close $fh;
		my $d = eval { JSON::PP->new->utf8->decode($raw) };
		return ref $d eq 'HASH' ? $d : {};
	};
	my $state_write = ref $o{'state_write'} eq 'CODE' ? $o{'state_write'} : sub {
		my ($s) = @_;
		return 0 unless defined $state_path && length $state_path;
		my ($dir) = $state_path =~ m{^(.*)/[^/]+$};
		eval { make_path($dir) } if defined $dir && length $dir && !-d $dir;
		my $tmp = "$state_path.$$.tmp";
		open(my $fh, '>:raw', $tmp) or return 0;
		print $fh JSON::PP->new->utf8->canonical->encode($s);
		close $fh or do { unlink $tmp; return 0 };
		return rename($tmp, $state_path) ? 1 : 0;
	};
	my $state = $state_read->();
	$state = {} unless ref $state eq 'HASH';
	my $last = int($state->{'last'} || 0);
	if ($last > 0 && $now >= $last && $now - $last < $interval) {
		return { ok => 1, throttled => 1, last => $last, interval => $interval,
			teams => 0, peasants => 0, reaped => [], retired => [], retired_count => 0,
			teams_created => [], teams_created_count => 0 };
	}
	my $who = (defined $o{'agent'} && !ref $o{'agent'} && length $o{'agent'}) ? "$o{'agent'}" : 'watch';
	my $reap_teams = ref $o{'reap_teams'} eq 'CODE' ? $o{'reap_teams'} : sub {
		return &subs::agent_team_reap_expired($_[0], agent => $_[1]);
	};
	my $reap_peasants = ref $o{'reap_peasants'} eq 'CODE' ? $o{'reap_peasants'} : sub {
		return &subs::agent_peasant_reap_expired($_[0], from => $_[1]);
	};
	my $retire_stale = ref $o{'retire_stale'} eq 'CODE' ? $o{'retire_stale'} : sub {
		return &subs::agent_team_retire_stale($_[0], agent => $_[1], now => $now);
	};
	my ($team_reaped, $team_err, $peasant_reaped, $peasant_err) = ([], '', [], '');
	($team_reaped, $team_err) = eval { $reap_teams->($common, $who) };
	if ($@ && !$team_err) { $team_err = "$@"; }
	$team_err = '' unless defined $team_err;
	$team_reaped = [] unless ref $team_reaped eq 'ARRAY';
	($peasant_reaped, $peasant_err) = eval { $reap_peasants->($common, $who) };
	if ($@ && !$peasant_err) { $peasant_err = "$@"; }
	$peasant_err = '' unless defined $peasant_err;
	$peasant_reaped = [] unless ref $peasant_reaped eq 'ARRAY';
	my ($retired, $retire_err) = ([], '');
	($retired, $retire_err) = eval { $retire_stale->($common, $who) };
	if ($@ && !$retire_err) { $retire_err = "$@"; }
	$retire_err = '' unless defined $retire_err;
	$retired = [] unless ref $retired eq 'ARRAY';
	my @reaped;
	for my $t (@$team_reaped) {
		next unless ref $t eq 'HASH';
		push @reaped, {
			kind => 'team',
			team => ($t->{'team'} // ''),
			corr => ($t->{'corr'} // $t->{'correlation_id'} // ''),
			worker => ($t->{'worker'} // ''),
		};
	}
	for my $p (@$peasant_reaped) {
		next unless ref $p eq 'HASH';
		push @reaped, { kind => 'peasant', agent => ($p->{'agent'} // '') };
	}

	# Spawned MCP/Coding agents not on a team auto-park into the peasantry so
	# they show on the Teams board. Team members and busy/reserved workers are
	# skipped; register is idempotent and refreshes the lease while the claim
	# pulses, and a dead claim stops refreshing so lease/reap removes it.
	my $parked = [];
	my $park_err = '';
	my $park_ok = eval {
		my ($rows, $err) = _peasant_auto_park_active($common, $now);
		$parked = $rows if ref $rows eq 'ARRAY';
		$park_err = defined $err ? "$err" : '';
		1;
	};
	if (!$park_ok) {
		$park_err = length($park_err) ? $park_err : "$@";
		$park_err = 'auto-park failed' unless length $park_err;
	}
	# An idle peasant whose live claim links a slice of a roadmap with more than
	# three slices gets that roadmap's team created once when no team is already
	# associated with the roadmap work. Run after auto-park so a newly parked
	# worker is seen in the pool; a failure is reported without failing the sweep.
	my $teams_created = [];
	my $auto_team_err = '';
	eval {
		my ($created, $errs) = _peasant_ensure_roadmap_teams($common, $now);
		$teams_created = $created if ref $created eq 'ARRAY';
		$auto_team_err = join('; ', @{ $errs || [] });
		1;
	};
	if ($@ && !length $auto_team_err) {
		$auto_team_err = "$@";
		$auto_team_err =~ s/\s+$//;
	}
	# The team/mailbox TTL prune runs on its own daily cadence (default 1 day)
	# so abandoned rosters and old team messages do not grow forever.
	my $prune_interval = (defined $o{'prune_interval'} && !ref $o{'prune_interval'} && "$o{'prune_interval'}" =~ /^\d+$/)
		? int($o{'prune_interval'}) : 86400;
	$prune_interval = 1 if $prune_interval < 1;
	my $prune_last = int($state->{'prune_last'} || 0);
	my ($pruned, $prune_error);
	if ($prune_last <= 0 || $now < $prune_last || $now - $prune_last >= $prune_interval) {
		my ($pr, $perr);
		($pr, $perr) = eval { &subs::agent_team_prune($common, now => $now) };
		if ($@ && !$perr) { $perr = "$@"; }
		$perr = '' unless defined $perr;
		if (ref $pr eq 'HASH') {
			$pruned = $pr;
			$prune_last = $now if !length $perr;
		}
		$prune_error = $perr if length $perr;
	}
	my %new_state = (
		last => $now, agent => $who,
		teams => scalar(@$team_reaped), peasants => scalar(@$peasant_reaped),
		retired => scalar(@$retired),
		parked => scalar(@$parked),
		teams_created => scalar(@$teams_created),
	);
	$new_state{'prune_last'} = $prune_last if $prune_last > 0;
	$state_write->(\%new_state);
	my @errors;
	push @errors, "team: $team_err" if length $team_err;
	push @errors, "peasant: $peasant_err" if length $peasant_err;
	push @errors, "retire: $retire_err" if length $retire_err;
	push @errors, "prune: $prune_error" if defined $prune_error && length $prune_error;
	push @errors, "park: $park_err" if length $park_err;
	push @errors, "auto team: $auto_team_err" if length $auto_team_err;
	return {
		ok => (@errors ? 0 : 1),
		throttled => 0,
		now => $now,
		interval => $interval,
		teams => scalar(@$team_reaped),
		peasants => scalar(@$peasant_reaped),
		reaped => \@reaped,
		retired => $retired,
		retired_count => scalar(@$retired),
		parked => $parked,
		parked_count => scalar(@$parked),
		teams_created => $teams_created,
		teams_created_count => scalar(@$teams_created),
		(defined $pruned ? (pruned => $pruned) : ()),
		(@errors ? (error => join('; ', @errors), errors => \@errors) : ()),
	};
}

# ---- loiter loop and context gate ------------------------------------------
# A peasant between jobs loiters in the pool awaiting an assignment. The loop
# keeps going until the agent's context is more than 70% full: the worker then
# stops loitering instead of taking another job. The threshold is a constant so
# tests do not depend on a settings row.
my $PEASANT_CONTEXT_MAX = 70;
sub agent_peasant_context_max { return $PEASANT_CONTEXT_MAX; }

# Mirror a loitering mark on the agent's team roster row (when it is still a
# member) so the lead can recognise a loitering member. Takes the board lock
# itself; callers must not hold it.
sub _peasant_member_mark {
	my ($common, $agent, %f) = @_;
	my $team = agent_peasant_team_for($common, $agent);
	return '' unless length $team;
	agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $team);
		return unless ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH';
		my $m = $roster->{'members'}{$agent};
		return unless ref $m eq 'HASH';
		for my $k (keys %f) {
			if (defined $f{$k}) { $m->{$k} = $f{$k} } else { delete $m->{$k} }
		}
		agent_team_save($common, $roster);
	});
	return $team;
}

# Mark a peasant as loitering: it is parked, will take a job if assigned, and
# nothing else is owed to it. Mirrors the mark on its team roster row.
sub agent_peasant_loiter_mark {
	my ($common, $agent, %a) = @_;
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	my $loiter_leads = _peasant_leader_team($common, $agent);
	return (undef, "agent $agent leads team $loiter_leads; a team leader does not loiter in the peasantry") if length $loiter_leads;
	my ($rec, $err) = agent_team_with_lock($common, sub {
		my $r = agent_peasant_load($common, $agent);
		return (undef, "no peasant $agent") unless $r;
		my $now = _peasant_now();
		$r->{'loitering'} = 1;
		$r->{'loiter_since'} = $now unless defined $r->{'loiter_since'};
		$r->{'last_seen'} = $now;
		$r->{'context_pct'} = int($a{'context_pct'})
			if defined $a{'context_pct'} && !ref $a{'context_pct'} && "$a{'context_pct'}" =~ /^\d+$/;
		agent_peasant_write($common, $r);
		return ($r, '');
	});
	return (undef, $err) if $err;
	my $team = _peasant_member_mark($common, $agent, loitering => 1,
		(defined $rec->{'loiter_since'} ? (loiter_since => $rec->{'loiter_since'}) : ()));
	return ({ peasant => $rec, team_id => $team, loitering => 1 }, '');
}

sub agent_peasant_loiter_clear {
	my ($common, $agent) = @_;
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	my ($rec, $err) = agent_team_with_lock($common, sub {
		my $r = agent_peasant_load($common, $agent);
		return (undef, "no peasant $agent") unless $r;
		delete @{$r}{qw(loitering loiter_since)};
		agent_peasant_write($common, $r);
		return ($r, '');
	});
	return (undef, $err) if $err;
	my $team = _peasant_member_mark($common, $agent, loitering => undef, loiter_since => undef);
	return ({ peasant => $rec, team_id => $team, loitering => 0 }, '');
}

# The agent's context percentage: an explicit caller value, the last stored
# value, or the coding conversation window estimate for its thread.
sub _peasant_context_of {
	my ($rec, %a) = @_;
	my $pct;
	if (defined $a{'context_pct'} && !ref $a{'context_pct'} && "$a{'context_pct'}" =~ /^\d+$/) {
		$pct = int($a{'context_pct'});
	}
	elsif (ref $rec eq 'HASH' && defined $rec->{'context_pct'} && !ref $rec->{'context_pct'} && "$rec->{'context_pct'}" =~ /^\d+$/) {
		$pct = int($rec->{'context_pct'});
	}
	else {
		my $conv = (defined $a{'conversation'} && !ref $a{'conversation'} && length "$a{'conversation'}")
			? "$a{'conversation'}"
			: (ref $rec eq 'HASH' ? ($rec->{'thread'} // '') : '');
		$conv = '' unless defined $conv && !ref $conv;
		if (length $conv) {
			my $ctx = eval { &subs::coding_conversation_context($conv) };
			$pct = int($ctx->{'pct'}) if ref $ctx eq 'HASH' && defined $ctx->{'pct'};
		}
	}
	return $pct;
}

# The loiter-loop gate: whether the worker may keep loitering for another job.
# Over the context limit it stops (loop => 0, stop => 1) and its loitering mark
# is cleared. Under it the loop continues (loop => 1).
sub agent_peasant_loop_next {
	my ($common, $agent, %a) = @_;
	return (undef, 'agent required') unless agent_peasant_valid_agent($agent);
	my $rec = agent_peasant_load($common, $agent);
	my $pct = _peasant_context_of($rec, %a);
	my $limit = defined $a{'limit'} && !ref $a{'limit'} && "$a{'limit'}" =~ /^\d+$/ ? int($a{'limit'}) : $PEASANT_CONTEXT_MAX;
	my $stop = (defined $pct && $pct >= $limit) ? 1 : 0;
	if (ref $rec eq 'HASH' && defined $pct && ($rec->{'context_pct'} // '') ne $pct) {
		agent_team_with_lock($common, sub {
			my $r = agent_peasant_load($common, $agent);
			return unless $r;
			$r->{'context_pct'} = $pct;
			$r->{'context_at'} = _peasant_now();
			agent_peasant_write($common, $r);
		});
	}
	if ($stop) {
		eval { agent_peasant_loiter_clear($common, $agent) };
	}
	return ({
		ok => 1, agent => $agent,
		context_pct => (defined $pct ? $pct : undef),
		context_limit => $limit,
		loop => ($stop ? 0 : 1), stop => $stop,
		reason => ($stop ? "context $pct% is at or over ${limit}% full" : ''),
	}, '');
}

# Is the agent loitering now? A loitering mark, a parked idle pool record with
# a live lease, or a roster member marked loitering all count.
sub agent_peasant_loitering {
	my ($common, $agent, %a) = @_;
	return 0 unless agent_peasant_valid_agent($agent);
	my $rec = agent_peasant_load($common, $agent);
	return 1 if ref $rec eq 'HASH' && $rec->{'loitering'};
	if (ref $rec eq 'HASH' && ($rec->{'status'} // '') eq 'idle') {
		my $now = _peasant_now();
		my $until = int($rec->{'lease_until'} || 0);
		return 1 if !$until || $until > $now;
	}
	my $team = agent_peasant_team_for($common, $agent);
	if (length $team) {
		my $roster = agent_team_read_json(agent_team_teams_dir($common) . "/$team.json");
		my $m = (ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH') ? $roster->{'members'}{$agent} : undef;
		return 1 if ref $m eq 'HASH' && ($m->{'loitering'} || ($m->{'status'} // '') eq 'loitering');
	}
	return 0;
}

1;
