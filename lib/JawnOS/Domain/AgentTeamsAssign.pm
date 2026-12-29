package subs;

# AgentTeamsAssign.pm - board-side assignment of a job to a team member with a
# correlation id, and the member's Ack/Result updates. Continuation of
# AgentTeams.pm (both are package subs and share the AgentTeams helpers by name).
#
# An assignment is validated against the job board (agent-claims/jobs/<id>.json
# when that directory exists): the job must exist and must not be done. The
# assign is a high-priority team message of type assign; Ack and Result reuse
# the assignment state machine in agent_team_send.

use strict;
use warnings;

sub _assign_trim {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	$v = "$v";
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _assign_job_pad {
	my ($job) = @_;
	return $job unless $job =~ /^\d{1,12}$/;
	# The board's ids are 8-digit numbers: an over-padded 0000000001 from the
	# Assign job box names the same job as 00000001, so always normalize.
	return sprintf('%08d', $job);
}

sub agent_team_assign_job {
	my ($common, $id, %o) = @_;
	$id = _assign_trim($id);
	return (undef, 'team id required') unless length $id;
	my ($roster, $lerr) = agent_team_load($common, $id);
	return (undef, $lerr) if $lerr;
	my $from = _assign_trim($o{'from'});
	$from = $roster->{'leader'} // '' unless length $from;
	return (undef, 'from required') unless length $from;
	my $worker = _assign_trim($o{'worker'} // $o{'to'} // $o{'agent'});
	return (undef, 'worker required') unless length $worker;
	my $mem = (ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
	return (undef, "$worker is not in team $id") unless $mem->{$worker};
	my $job = _assign_trim($o{'job'});
	return (undef, 'job required') unless length $job;
	return (undef, "invalid job id $job") unless $job =~ /^\d{1,12}$/;
	my $jid = _assign_job_pad($job);
	my $jdir = agent_team_board_dir($common) . '/jobs';
	if (-d $jdir) {
		my $jfile = "$jdir/$jid.json";
		my $j = -f $jfile ? agent_team_read_json($jfile) : undef;
		return (undef, "no job $jid") unless ref $j eq 'HASH';
		my $st = lc($j->{'status'} // 'open');
		return (undef, "job $jid is done") if $st eq 'done';
	}
	my $corr = _assign_trim($o{'correlation_id'} // $o{'corr'});
	$corr = agent_team_correlation_id() unless length $corr;
	my $text = _assign_trim($o{'text'});
	my $body = length $text ? "job $jid: $text" : "job $jid";
	my $brief = _assign_trim($roster->{'system_prompt'});
	if (length $brief) {
		$body = "Team context: " . $brief . "\n\n" . $body;
	}
	my ($m, $serr) = agent_team_send($common, $id, $from, "team:$id/$worker", $body,
		type => 'assign', priority => 'high', correlation_id => $corr, job => $jid);
	return (undef, $serr) if $serr;
	return ({
		ok => 1,
		team => $id,
		from => $from,
		worker => $worker,
		job => $jid,
		corr => $corr,
		correlation_id => $corr,
		message => $m,
	}, '');
}

# ---- team job queue (Assign to team, then Play) -----------------------------
# The Teams board Play button runs through the team's assigned jobs and sends
# each to the coding agent. A job assigned from the Claims context menu lands
# here: the roster keeps an ordered queue[] of {job, state, added_at, thread},
# deduplicated by job id and validated against the job board (the job must
# exist and not be done). Existing worker assignments (agent_team_assign_job)
# are also read so a manual assign is in the same list.
sub agent_team_queue_job {
	my ($common, $id, $job, %o) = @_;
	$id = _assign_trim($id);
	return (undef, 'team id required') unless length $id;
	return (undef, "invalid team id $id") unless agent_team_valid_id($id);
	my $jid = _assign_trim($job);
	return (undef, 'job required') unless length $jid;
	return (undef, "invalid job id $job") unless $jid =~ /^\d{1,12}$/;
	$jid = _assign_job_pad($jid);
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my $jdir = agent_team_board_dir($common) . '/jobs';
		if (-d $jdir) {
			my $j = -f "$jdir/$jid.json" ? agent_team_read_json("$jdir/$jid.json") : undef;
			return (undef, "no job $jid") unless ref $j eq 'HASH';
			my $st = lc($j->{'status'} // 'open');
			return (undef, "job $jid is done") if $st eq 'done';
		}
		my $q = (ref $roster->{'queue'} eq 'ARRAY') ? $roster->{'queue'} : [];
		my ($had) = grep { ref $_ eq 'HASH' && ($_->{'job'} // '') eq $jid } @$q;
		unless ($had) {
			my $by = _assign_trim($o{'from'});
			$by = $roster->{'leader'} // '' unless length $by;
			push @$q, { job => $jid, state => 'queued', added_at => time(), by => $by };
			$roster->{'queue'} = $q;
			agent_team_save($common, $roster);
		}
		return ({ ok => 1, team => $id, job => $jid, queue => $q }, '');
	});
}

sub agent_team_queue_list {
	my ($common, $id) = @_;
	my ($roster, $err) = agent_team_load($common, $id);
	return ([], $err) if $err;
	my $q = (ref $roster->{'queue'} eq 'ARRAY') ? $roster->{'queue'} : [];
	my @out;
	for my $e (@$q) {
		next unless ref $e eq 'HASH' && length($e->{'job'} // '');
		push @out, {
			job => $e->{'job'}, state => ($e->{'state'} // 'queued'),
			added_at => int($e->{'added_at'} || 0), thread => ($e->{'thread'} // ''),
		};
	}
	return (\@out, '');
}

# Record what Play did with a queued job: started (with its thread), failed or
# existing. A caller passes the job id and the fields to merge.
sub agent_team_queue_mark {
	my ($common, $id, $job, %f) = @_;
	$id = _assign_trim($id);
	my $jid = _assign_job_pad(_assign_trim($job));
	return (undef, 'team id required') unless length $id;
	return (undef, 'job required') unless length $jid;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my $q = (ref $roster->{'queue'} eq 'ARRAY') ? $roster->{'queue'} : [];
		for my $e (@$q) {
			next unless ref $e eq 'HASH' && ($e->{'job'} // '') eq $jid;
			for my $k (qw(state thread run error started_at worker corr)) {
				$e->{$k} = $f{$k} if defined $f{$k};
			}
		}
		$roster->{'queue'} = $q;
		agent_team_save($common, $roster);
		return ({ ok => 1, team => $id, job => $jid }, '');
	});
}

# Self-join job pickup: an agent told "join team db" takes the first queued job
# waiting on that team as its assignment. Skip a job that is already done,
# already has a thread, was claimed by someone else, or already has an open
# assignment (including the agent's own: a second join does not stack one).
# The assignment is an ordinary assign message (high, corr, job) and its queue
# entry is marked state "assigned" so Play does not start a second thread for
# it. Returns ({ ok => 1, picked => 0|1, job, corr, assignment }, '').
sub agent_team_pickup_job {
	my ($common, $id, $agent, %o) = @_;
	$id = _assign_trim($id);
	$agent = _assign_trim($agent);
	return ({ ok => 1, picked => 0 }, '') unless length $id && length $agent;
	my ($roster, $lerr) = agent_team_load($common, $id);
	return ({ ok => 1, picked => 0 }, '') if $lerr || ref $roster ne 'HASH';
	my $members = ref $roster->{'members'} eq 'HASH' ? $roster->{'members'} : {};
	return ({ ok => 1, picked => 0 }, '') unless $members->{$agent};
	my $as = ref $roster->{'assignments'} eq 'HASH' ? $roster->{'assignments'} : {};
	for my $corr (keys %$as) {
		my $a = $as->{$corr};
		next unless ref $a eq 'HASH';
		next unless (defined $a->{'worker'} && "$a->{'worker'}" eq $agent);
		my $st = lc($a->{'state'} // 'queued');
		next if $st eq 'replied' || $st eq 'error' || $st eq 'affirmed' || $st eq 'dismissed';
		return ({ ok => 1, picked => 0, reason => 'worker has an open assignment',
			corr => $corr, job => ($a->{'job'} // '') }, '');
	}
	my $q = ref $roster->{'queue'} eq 'ARRAY' ? $roster->{'queue'} : [];
	my $jdir = agent_team_board_dir($common) . '/jobs';
	my $jid = '';
	for my $e (@$q) {
		next unless ref $e eq 'HASH';
		my $st = lc($e->{'state'} // 'queued');
		next unless $st eq 'queued' || $st eq 'pending';
		my $j = _assign_job_pad(_assign_trim($e->{'job'}));
		next unless length $j;
		my $open = 0;
		for my $corr (keys %$as) {
			my $a = $as->{$corr};
			next unless ref $a eq 'HASH';
			next unless ($a->{'job'} // '') eq $j;
			my $ast = lc($a->{'state'} // 'queued');
			next if $ast eq 'replied' || $ast eq 'error' || $ast eq 'affirmed' || $ast eq 'dismissed';
			$open = 1;
			last;
		}
		next if $open;
		if (-d $jdir) {
			my $jrow = -f "$jdir/$j.json" ? agent_team_read_json("$jdir/$j.json") : undef;
			next unless ref $jrow eq 'HASH';
			next unless lc($jrow->{'status'} // 'open') eq 'open';
			next if length($jrow->{'thread'} // '');
			my $cb = $jrow->{'claimed_by'} // '';
			next if length $cb && $cb ne $agent;
		}
		$jid = $j;
		last;
	}
	return ({ ok => 1, picked => 0 }, '') unless length $jid;
	my $from = _assign_trim($o{'from'});
	$from = $roster->{'leader'} // '' unless length $from;
	$from = 'owner' unless length $from;
	my ($res, $err) = agent_team_assign_job($common, $id,
		from => $from, worker => $agent, job => $jid, text => 'picked up on joining the team');
	if ($err || ref $res ne 'HASH') {
		return ({ ok => 1, picked => 0, job => $jid, error => ($err || 'could not assign the picked job') }, '');
	}
	my $corr = $res->{'corr'} // $res->{'correlation_id'} // '';
	eval { agent_team_queue_mark($common, $id, $jid,
		state => 'assigned', worker => $agent, corr => $corr) };
	return ({
		ok => 1, picked => 1, team => $id, agent => $agent, job => $jid,
		corr => $corr, correlation_id => $corr,
		assignment => $res,
		message => ($res->{'message'} || undef),
	}, '');
}

# ---- continuous Play: the team's play window -------------------------------
# A continuous Play keeps a team playing until a deadline: the roster keeps
# play => { active, concurrency, until, started_at }, and the utility tick
# (intelligence_team_play_tick) starts the next queued job whenever a slot
# frees. A press with no window clears it (a plain Play).
sub agent_team_play_get {
	my ($common, $id) = @_;
	my ($roster, $err) = agent_team_load($common, $id);
	return ({}, $err) if $err;
	my $p = (ref $roster->{'play'} eq 'HASH') ? $roster->{'play'} : {};
	return ({%$p}, '');
}

sub agent_team_play_set {
	my ($common, $id, %f) = @_;
	$id = _assign_trim($id);
	return (undef, 'team id required') unless length $id;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		if ($f{'clear'}) {
			delete $roster->{'play'};
		}
		else {
			my $p = (ref $roster->{'play'} eq 'HASH') ? $roster->{'play'} : {};
			for my $k (qw(active concurrency until started_at)) {
				$p->{$k} = $f{$k} if defined $f{$k};
			}
			$roster->{'play'} = $p;
		}
		agent_team_save($common, $roster);
		return ({ ok => 1, team => $id, play => ($roster->{'play'} || {}) }, '');
	});
}

sub agent_team_prompt_set {
	my ($common, $id, $prompt) = @_;
	$id = _assign_trim($id);
	return (undef, 'team id required') unless length $id;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		$prompt = _assign_trim($prompt);
		if (length $prompt) {
			$roster->{'system_prompt'} = substr($prompt, 0, 4000);
		}
		else {
			delete $roster->{'system_prompt'};
		}
		agent_team_save($common, $roster);
		return ({ ok => 1, team => $id, system_prompt => ($roster->{'system_prompt'} // '') }, '');
	});
}

sub agent_team_assignment_update {
	my ($common, $id, %o) = @_;
	$id = _assign_trim($id);
	return (undef, 'team id required') unless length $id;
	my $from = _assign_trim($o{'from'} // $o{'agent'});
	my $corr = _assign_trim($o{'corr'} // $o{'correlation_id'});
	return (undef, 'from required') unless length $from;
	return (undef, 'corr required') unless length $corr;
	my $action = lc _assign_trim($o{'action'});
	return (undef, 'action must be ack or result')
		unless $action eq 'ack' || $action eq 'result';
	my $text = _assign_trim($o{'text'});
	$text = $action eq 'ack' ? 'ack' : 'result' unless length $text;
	my ($roster, $lerr) = agent_team_load($common, $id);
	return (undef, $lerr) if $lerr;
	my $as = (ref $roster->{'assignments'} eq 'HASH') ? $roster->{'assignments'} : {};
	my $a = $as->{$corr};
	return (undef, "no assignment $corr") unless ref $a eq 'HASH';
	my $worker = _assign_trim($a->{'worker'} // $a->{'last_worker'});
	return (undef, "$from is not the worker for $corr")
		unless length $worker && $from eq $worker;
	my $st = lc($a->{'state'} // 'queued');
	if ($action eq 'ack' && $st ne 'queued' && $st ne 'acked') {
		return (undef, "assignment $corr is $st");
	}
	if ($action eq 'result' && $st eq 'error') {
		return (undef, "assignment $corr is closed");
	}
	my ($m, $serr) = agent_team_send($common, $id, $from, 'leader', $text,
		type => $action, priority => 'high', correlation_id => $corr);
	return (undef, $serr) if $serr;
	my ($after) = agent_team_load($common, $id);
	my $new = (ref $after eq 'HASH' && ref $after->{'assignments'} eq 'HASH')
		? ($after->{'assignments'}{$corr}{'state'} // $st) : $st;
	return ({
		ok => 1,
		team => $id,
		corr => $corr,
		worker => $from,
		action => $action,
		state => $new,
		message => $m,
	}, '');
}

1;
