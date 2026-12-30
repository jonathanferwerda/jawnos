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
use JSON::PP ();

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
		# A completed job is never handed out: done status, or completion
		# stamps left by a finish whose status never flipped (the stale-
		# claim reopen path marks those done instead of reopening them).
		return (undef, "job $jid is done") if $st eq 'done'
			|| length($j->{'completed_at'} // '') || length($j->{'completed_by'} // '');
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
	# An assigned worker is on a job, not loitering: clear its loitering mark
	# (pool record and roster row) so the lead does not see it as available.
	eval { &subs::agent_peasant_loiter_clear($common, $worker) };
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
			return (undef, "job $jid is done") if $st eq 'done'
				|| length($j->{'completed_at'} // '') || length($j->{'completed_by'} // '');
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
			next if length($jrow->{'completed_at'} // '') || length($jrow->{'completed_by'} // '');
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
	# A completed job returns the worker to the peasantry: when the result
	# closes the job (or the caller marks it complete), the worker leaves the
	# team and parks back in the pool, loitering for its next assignment.
	my $returned;
	my $completed = 0;
	if ($action eq 'result') {
		my $jid = _assign_job_pad(_assign_trim($a->{'job'}));
		$completed = 1 if $o{'complete'} && "$o{'complete'}" ne '0';
		if (!$completed && length $jid) {
			my $jfile = agent_team_board_dir($common) . "/jobs/$jid.json";
			my $jrow = -f $jfile ? agent_team_read_json($jfile) : undef;
			$completed = 1 if ref $jrow eq 'HASH' && lc($jrow->{'status'} // 'open') eq 'done';
		}
		if ($completed) {
			my $pr = eval { &subs::agent_peasant_load($common, $from) };
			if (ref $pr eq 'HASH') {
				my ($r2, $e2) = eval { &subs::agent_peasant_return($common, $from, team => $id) };
				$returned = $r2 if ref $r2 eq 'HASH' && !$e2;
			}
		}
	}
	return ({
		ok => 1,
		team => $id,
		corr => $corr,
		worker => $from,
		action => $action,
		state => $new,
		message => $m,
		($completed ? (job_complete => 1) : ()),
		($returned ? (peasant_returned => 1, peasant => $returned->{'peasant'}) : ()),
	}, '');
}

# ---- team job watch ---------------------------------------------------------
# The leader sees every change under the team's purview: the root_job and its
# descendant slices, plus any queued or assigned job and their descendants.
# A tick snapshots each job's status, holder, claim, thread, reopened and stale
# state (a claimed/planning/building/testing job whose recorded claim is missing
# or expired is stale), diffs against the stored snapshot and sends the leader
# one high job-watch note for the changes. The first sight of a team only
# seeds, so an older board does not flood the leader.

sub _team_watch_epoch {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^\d+(?:\.\d+)?$/;
	my $n = 0 + $v;
	$n = int($n > 1e12 ? $n / 1000 : $n);
	return $n > 0 ? $n : undef;
}

sub _team_watch_claim_live {
	my ($c, $now) = @_;
	return 0 unless ref $c eq 'HASH';
	my $pulse = _team_watch_epoch($c->{'pulse'}) // _team_watch_epoch($c->{'updated'}) // _team_watch_epoch($c->{'started'});
	return 0 unless defined $pulse;
	my $age = $now - $pulse;
	$age = 0 if $age < 0;
	my $ttl = int($c->{'lease_ttl'} // 0);
	$ttl = 3600 if $ttl <= 0;
	return $age < $ttl ? 1 : 0;
}

sub _team_watch_claims {
	my ($common, $now) = @_;
	my (%by_id, %by_job);
	my $board = agent_team_board_dir($common);
	opendir(my $dh, $board) or return { by_id => \%by_id, by_job => \%by_job };
	my @names = sort grep { /\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $c = agent_team_read_json("$board/$name");
		next unless ref $c eq 'HASH';
		next unless defined $c->{'agent'} || defined $c->{'job_id'} || defined $c->{'pulse'} || defined $c->{'lease_ttl'};
		my $cid = _assign_job_pad(_assign_trim($c->{'id'} // ($name =~ /^(\d+)\.json$/ ? $1 : '')));
		my $jid = _assign_job_pad(_assign_trim($c->{'job_id'}));
		my $row = {
			id => $cid, job_id => $jid, agent => _assign_trim($c->{'agent'}),
			live => _team_watch_claim_live($c, $now) ? 1 : 0,
		};
		$by_id{$cid} = $row if length $cid;
		push @{ $by_job{$jid} }, $row if length $jid;
	}
	return { by_id => \%by_id, by_job => \%by_job };
}

sub _team_watch_purview {
	my ($jobs, $roster) = @_;
	my %kids;
	for my $id (keys %$jobs) {
		my $j = $jobs->{$id};
		my $p = _assign_job_pad(_assign_trim($j->{'parent_id'}));
		push @{ $kids{$p} }, $id if length $p;
	}
	my @roots;
	push @roots, _assign_job_pad(_assign_trim($roster->{'root_job'})) if defined $roster->{'root_job'};
	my $q = ref $roster->{'queue'} eq 'ARRAY' ? $roster->{'queue'} : [];
	for my $e (@$q) {
		next unless ref $e eq 'HASH';
		my $j = _assign_job_pad(_assign_trim($e->{'job'}));
		push @roots, $j if length $j;
	}
	my $as = ref $roster->{'assignments'} eq 'HASH' ? $roster->{'assignments'} : {};
	for my $corr (keys %$as) {
		my $a = $as->{$corr};
		next unless ref $a eq 'HASH';
		my $j = _assign_job_pad(_assign_trim($a->{'job'}));
		push @roots, $j if length $j;
	}
	my %pur;
	my @stack = grep { length } @roots;
	my %seen;
	while (@stack) {
		my $id = pop @stack;
		next unless length $id;
		next if $seen{$id}++;
		$pur{$id} = 1;
		for my $c (@{ $kids{$id} || [] }) { push @stack, $c unless $seen{$c}; }
	}
	return \%pur;
}

sub _team_watch_snapshot {
	my ($job, $jid, $claims) = @_;
	my $status = lc($job->{'status'} // 'open');
	my $cid = _assign_job_pad(_assign_trim($job->{'claim_id'}));
	my @linked;
	if (length $cid && $claims->{by_id}{$cid}) { push @linked, $claims->{by_id}{$cid}; }
	else { push @linked, @{ $claims->{by_job}{$jid} || [] }; }
	my ($live, $cagent) = (0, '');
	for my $c (@linked) {
		$live = 1 if $c->{'live'};
		$cagent = $c->{'agent'} if !length $cagent && length $c->{'agent'};
	}
	my $inprog = $status =~ /^(?:claimed|planning|building|testing)$/ ? 1 : 0;
	my $stale = ($inprog && length $cid && !$live) ? 1 : 0;
	my $holder = _assign_trim($job->{'claimed_by'});
	$holder = $cagent if !length $holder && length $cagent;
	my @paths = @{ ref $job->{'paths'} eq 'ARRAY' ? $job->{'paths'} : [] };
	my @labels = @{ ref $job->{'labels'} eq 'ARRAY' ? $job->{'labels'} : [] };
	return {
		status => $status, title => _assign_trim($job->{'title'}),
		claimed_by => $holder, claim_id => $cid, claim_agent => $cagent,
		thread => _assign_trim($job->{'thread'}),
		updated_at => int($job->{'updated_at'} || 0),
		completed_by => _assign_trim($job->{'completed_by'}),
		completed_at => int($job->{'completed_at'} || 0),
		reopened => (defined $job->{'reopened_at'} && "$job->{'reopened_at'}" ne '' && "$job->{'reopened_at'}" ne '0') ? 1 : 0,
		reopened_at => int($job->{'reopened_at'} || 0),
		reopened_from_claim => _assign_job_pad(_assign_trim($job->{'reopened_from_claim'})),
		stale => $stale,
		paths => join('|', sort @paths), labels => join('|', sort @labels),
		parent_id => _assign_job_pad(_assign_trim($job->{'parent_id'})),
	};
}

sub _team_watch_kind {
	my ($p, $c) = @_;
	return '' unless ref $p eq 'HASH' && ref $c eq 'HASH';
	my $ps = lc($p->{'status'} // '');
	my $cs = lc($c->{'status'} // '');
	my $reopen = ($p->{'reopened_at'} // 0) != ($c->{'reopened_at'} // 0)
		|| ($p->{'reopened_from_claim'} // '') ne ($c->{'reopened_from_claim'} // '');
	return 'closed' if $cs eq 'done' && $ps ne 'done';
	if ($reopen) {
		return length($c->{'reopened_from_claim'} // '') ? 'stale' : 'reopened';
	}
	if ($ps ne $cs) {
		return 'claimed' if $cs =~ /^(?:claimed|planning|building|testing)$/
			&& $ps !~ /^(?:claimed|planning|building|testing)$/;
		return 'reopened' if $cs eq 'open' && $ps =~ /^(?:claimed|planning|building|testing)$/;
		return 'status';
	}
	return 'stale' if ($c->{'stale'} // 0) && !($p->{'stale'} // 0);
	return 'claimed' if ($p->{'claimed_by'} // '') ne ($c->{'claimed_by'} // '') && length($c->{'claimed_by'} // '');
	for my $k (qw(title claimed_by claim_id claim_agent thread updated_at completed_by completed_at stale reopened reopened_at reopened_from_claim paths labels parent_id status)) {
		my $pv = defined $p->{$k} ? "$p->{$k}" : '';
		my $cv = defined $c->{$k} ? "$c->{$k}" : '';
		return 'updated' if $pv ne $cv;
	}
	return '';
}

sub _team_watch_text {
	my ($events) = @_;
	my @lines;
	for my $e (@$events) {
		my $j = 'job ' . ($e->{'job'} // '');
		$j .= ' (' . $e->{'title'} . ')' if length($e->{'title'} // '');
		my $k = $e->{'kind'} // '';
		my $line;
		if ($k eq 'closed') {
			$line = "$j closed" . (length($e->{'completed_by'} // '') ? " by $e->{'completed_by'}" : '') . ' (done)';
		}
		elsif ($k eq 'claimed') {
			my $who = length($e->{'claimed_by'} // '') ? " by $e->{'claimed_by'}" : '';
			$line = "$j claimed$who" . (length($e->{'status'} // '') ? " (status $e->{'status'})" : '');
		}
		elsif ($k eq 'stale') { $line = "$j stale: its claim is missing or expired"; }
		elsif ($k eq 'reopened') { $line = "$j reopened"; }
		elsif ($k eq 'added') { $line = "$j added under the team"; }
		elsif ($k eq 'removed') { $line = "$j removed from the board or the team purview"; }
		elsif ($k eq 'status') {
			$line = "$j status " . (($e->{'prev_status'} // '') || '?') . ' -> ' . (($e->{'status'} // '') || '?');
		}
		else { $line = "$j updated"; }
		push @lines, '- ' . $line;
	}
	return join("\n", @lines);
}

sub agent_team_job_watch_tick {
	my ($common, %o) = @_;
	$common = (defined $common && !ref $common && length $common) ? "$common" : '';
	if (!length $common) {
		my ($rc, $root) = eval { &subs::land_queue_git('rev-parse', '--show-toplevel') };
		$root =~ s/\s+$// if defined $root;
		$common = eval { &subs::claim_message_common_dir($root) } // ''
			if $rc == 0 && defined $root && length $root;
	}
	return { ok => 0, error => 'no claim board', throttled => 0, teams => 0, events_count => 0, events => [], notified => [] }
		unless length $common;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $interval = (defined $o{'interval'} && !ref $o{'interval'} && "$o{'interval'}" =~ /^\d+$/) ? int($o{'interval'}) : 10;
	$interval = 1 if $interval < 1;
	my $state_path = (defined $o{'state_path'} && !ref $o{'state_path'} && length $o{'state_path'})
		? "$o{'state_path'}"
		: (eval { &subs::home('~/.president/agent_teams_job_watch.json') }
			|| (($ENV{'HOME'} // '') . '/.president/agent_teams_job_watch.json'));
	my $JSON = JSON::PP->new->utf8->canonical;
	my $state_read = ref $o{'state_read'} eq 'CODE' ? $o{'state_read'} : sub {
		return {} unless defined $state_path && length $state_path && -f $state_path;
		open(my $fh, '<:raw', $state_path) or return {};
		local $/;
		my $raw = <$fh> // '';
		close $fh;
		my $d = eval { $JSON->decode($raw) };
		return ref $d eq 'HASH' ? $d : {};
	};
	my $state_write = ref $o{'state_write'} eq 'CODE' ? $o{'state_write'} : sub {
		my ($s) = @_;
		return 0 unless defined $state_path && length $state_path;
		my ($dir) = $state_path =~ m{^(.*)/[^/]+$};
		eval { make_path($dir) } if defined $dir && length $dir && !-d $dir;
		my $tmp = "$state_path.$$.tmp";
		open(my $fh, '>:raw', $tmp) or return 0;
		print $fh $JSON->encode($s);
		close $fh or do { unlink $tmp; return 0 };
		return rename($tmp, $state_path) ? 1 : 0;
	};
	my $state = $state_read->();
	$state = {} unless ref $state eq 'HASH';
	my $last = int($state->{'last'} || 0);
	if ($last > 0 && $now >= $last && $now - $last < $interval) {
		return { ok => 1, throttled => 1, last => $last, interval => $interval,
			teams => 0, events_count => 0, events => [], notified => [] };
	}
	my %jobs;
	my $jdir = agent_team_board_dir($common) . '/jobs';
	if (opendir(my $dh, $jdir)) {
		my @names = sort grep { /^\d+\.json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			my $j = agent_team_read_json("$jdir/$name");
			next unless ref $j eq 'HASH';
			my $id = _assign_job_pad(_assign_trim($j->{'id'} // ($name =~ /^(\d+)\.json$/ ? $1 : '')));
			next unless length $id;
			$j->{'id'} = $id;
			$jobs{$id} = $j;
		}
	}
	my $claims = _team_watch_claims($common, $now);
	my $prev_teams = ref $state->{'teams'} eq 'HASH' ? $state->{'teams'} : {};
	my %new_teams;
	my (@events, @notified, @errors);
	my $teams_seen = 0;
	my $tdir = agent_team_teams_dir($common);
	if (opendir(my $dh, $tdir)) {
		my @names = sort grep { /^[A-Za-z0-9_.-]+\.json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			my $roster = agent_team_read_json("$tdir/$name");
			next unless ref $roster eq 'HASH';
			my $tid = (defined $roster->{'id'} && length "$roster->{'id'}") ? "$roster->{'id'}" : ($name =~ s/\.json$//r);
			my $leader = _assign_trim($roster->{'leader'});
			next unless length $leader;
			$teams_seen++;
			my $pur = _team_watch_purview(\%jobs, $roster);
			my %cur;
			for my $jid (sort keys %$pur) {
				next unless ref $jobs{$jid} eq 'HASH';
				$cur{$jid} = _team_watch_snapshot($jobs{$jid}, $jid, $claims);
			}
			my $prev = ref $prev_teams->{$tid} eq 'HASH' ? $prev_teams->{$tid} : undef;
			my @ev;
			if (ref $prev eq 'HASH') {
				for my $jid (sort keys %cur) {
					my $c = $cur{$jid};
					my $p = $prev->{$jid};
					if (ref $p ne 'HASH') {
						push @ev, { team => $tid, job => $jid, kind => 'added', title => ($c->{'title'} // ''),
							status => ($c->{'status'} // ''), prev_status => '', claimed_by => ($c->{'claimed_by'} // ''),
							completed_by => '', stale => ($c->{'stale'} ? 1 : 0) };
						next;
					}
					my $kind = _team_watch_kind($p, $c);
					next unless length $kind;
					push @ev, { team => $tid, job => $jid, kind => $kind, title => ($c->{'title'} // ''),
						status => ($c->{'status'} // ''), prev_status => ($p->{'status'} // ''),
						claimed_by => ($c->{'claimed_by'} // ''), completed_by => ($c->{'completed_by'} // ''),
						stale => ($c->{'stale'} ? 1 : 0) };
				}
				for my $jid (sort keys %$prev) {
					next if exists $cur{$jid};
					my $p = $prev->{$jid};
					next unless ref $p eq 'HASH';
					push @ev, { team => $tid, job => $jid, kind => 'removed', title => ($p->{'title'} // ''),
						status => '', prev_status => ($p->{'status'} // ''), claimed_by => ($p->{'claimed_by'} // ''),
						completed_by => '', stale => 0 };
				}
			}
			$new_teams{$tid} = \%cur;
			next unless @ev;
			push @events, @ev;
			my $text = "team $tid: " . _team_watch_text(\@ev)
				. "\nReview the job board or run agent_teams.pl roster --id $tid.";
			my ($m, $serr) = eval { agent_team_send($common, $tid, 'job-watch', 'leader', $text, type => 'note', priority => 'high') };
			if (!$m || $serr) {
				push @errors, "team $tid: " . ($serr || $@ || 'could not notify the leader');
			}
			else {
				push @notified, { team => $tid, leader => $leader, message_id => ($m->{'id'} // ''), events_count => scalar(@ev) };
			}
		}
	}
	my $new_state = { last => $now, teams => \%new_teams };
	$state_write->($new_state);
	return {
		ok => (@errors ? 0 : 1), throttled => 0, now => $now, interval => $interval,
		teams => $teams_seen, events_count => scalar(@events), events => \@events, notified => \@notified,
		(@errors ? (error => join('; ', @errors), errors => \@errors) : ()),
	};
}

# ---- loitering members and the leader cycle --------------------------------
# A team member is loitering when it has no open assignment and is waiting for
# the next job: its roster row is marked loitering, or its peasant pool record
# is loitering or parked idle with a live lease. The lead reads this to tell
# which members are available for the next slice.

sub _team_open_assignments {
	my ($roster) = @_;
	my %open;
	my $as = ref $roster->{'assignments'} eq 'HASH' ? $roster->{'assignments'} : {};
	for my $corr (sort keys %$as) {
		my $a = $as->{$corr};
		next unless ref $a eq 'HASH';
		my $st = lc($a->{'state'} // 'queued');
		next if $st eq 'replied' || $st eq 'error' || $st eq 'affirmed' || $st eq 'dismissed';
		my $w = $a->{'worker'} // $a->{'last_worker'} // '';
		next unless length $w;
		push @{ $open{$w} }, { corr => $corr, job => ($a->{'job'} // ''), state => $st };
	}
	return \%open;
}

sub agent_team_loitering_members {
	my ($common, $team, %o) = @_;
	$team = _assign_trim($team);
	return (undef, 'team id required') unless length $team;
	my ($roster, $lerr) = agent_team_load($common, $team);
	return (undef, $lerr || "no team $team") unless ref $roster eq 'HASH';
	my $member = ref $roster->{'members'} eq 'HASH' ? $roster->{'members'} : {};
	my $open = _team_open_assignments($roster);
	my @rows;
	for my $agent (sort keys %$member) {
		my $m = $member->{$agent};
		next unless ref $m eq 'HASH';
		next if $open->{$agent} && @{ $open->{$agent} };
		my $rec = eval { &subs::agent_peasant_load($common, $agent) };
		my $p_loiter = 0;
		if (ref $rec eq 'HASH') {
			$p_loiter = 1 if $rec->{'loitering'};
			my $st = $rec->{'status'} // 'idle';
			my $until = int($rec->{'lease_until'} || 0);
			$p_loiter = 1 if $st eq 'idle' && (!$until || $until > time());
		}
		my $r_loiter = ($m->{'loitering'} || lc($m->{'status'} // '') eq 'loitering') ? 1 : 0;
		next unless $p_loiter || $r_loiter;
		push @rows, {
			agent => $agent,
			(defined $m->{'name'} && length $m->{'name'} ? (name => $m->{'name'}) : ()),
			role => ($m->{'role'} // 'worker'),
			status => ($m->{'status'} // ''),
			since => (ref $rec eq 'HASH' && defined $rec->{'loiter_since'}
				? $rec->{'loiter_since'} : ($m->{'loiter_since'} // 0)),
			(ref $rec eq 'HASH' && defined $rec->{'context_pct'}
				? (context_pct => $rec->{'context_pct'}) : ()),
		};
	}
	return ({ ok => 1, team => $team, loitering => \@rows, count => scalar @rows }, '');
}

sub _team_assign_jobs_load {
	my ($common) = @_;
	my $dir = agent_team_board_dir($common) . '/jobs';
	my %jobs;
	opendir(my $dh, $dir) or return \%jobs;
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $j = agent_team_read_json("$dir/$name");
		next unless ref $j eq 'HASH';
		my $id = _assign_job_pad(_assign_trim($j->{'id'} // ($name =~ /^(\d+)\.json$/ ? $1 : '')));
		$jobs{$id} = $j if length $id;
	}
	return \%jobs;
}

sub _team_job_chain {
	my ($jobs, $id) = @_;
	my $jid = _assign_job_pad(_assign_trim($id));
	return undef unless length $jid;
	my @chain;
	my %seen;
	while (length $jid && !$seen{$jid}++) {
		my $j = $jobs->{$jid};
		return undef unless ref $j eq 'HASH';
		push @chain, $jid;
		my $p = _assign_job_pad(_assign_trim($j->{'parent_id'}));
		last unless length $p;
		$jid = $p;
	}
	return \@chain;
}

# Ready slices related to the team: descendants of the team's root_job (or a
# job with the team's task), open, unclaimed, every dependency done, and not
# already queued or assigned on the team.
sub agent_team_find_slices {
	my ($common, $team, %o) = @_;
	$team = _assign_trim($team);
	return (undef, 'team id required') unless length $team;
	my ($roster, $lerr) = agent_team_load($common, $team);
	return (undef, $lerr || "no team $team") unless ref $roster eq 'HASH';
	my $jobs = _team_assign_jobs_load($common);
	my $root = _assign_job_pad(_assign_trim($roster->{'root_job'}));
	my $task = _assign_trim($roster->{'task'});
	my %busy;
	my $as = ref $roster->{'assignments'} eq 'HASH' ? $roster->{'assignments'} : {};
	for my $corr (keys %$as) {
		my $a = $as->{$corr}; next unless ref $a eq 'HASH';
		my $st = lc($a->{'state'} // 'queued');
		next if $st eq 'replied' || $st eq 'error' || $st eq 'affirmed' || $st eq 'dismissed';
		$busy{_assign_job_pad(_assign_trim($a->{'job'}))} = 1 if $a->{'job'};
	}
	for my $q (@{ ref $roster->{'queue'} eq 'ARRAY' ? $roster->{'queue'} : [] }) {
		next unless ref $q eq 'HASH';
		my $st = lc($q->{'state'} // 'queued');
		next if $st eq 'done' || $st eq 'error';
		$busy{_assign_job_pad(_assign_trim($q->{'job'}))} = 1 if $q->{'job'};
	}
	my @slices;
	for my $id (sort keys %$jobs) {
		my $j = $jobs->{$id};
		next unless ref $j eq 'HASH';
		next unless lc($j->{'status'} // 'open') eq 'open';
		next if length($j->{'completed_at'} // '') || length($j->{'completed_by'} // '');
		next if $j->{'claimed_by'} || $j->{'claim_id'};
		next unless ref $j->{'labels'} eq 'ARRAY' && grep { $_ eq 'slice' } @{ $j->{'labels'} };
		next if $busy{$id};
		my $related = 0;
		if (length $root) {
			my $chain = _team_job_chain($jobs, $id);
			$related = 1 if ref $chain eq 'ARRAY' && grep { $_ eq $root } @$chain;
		}
		if (!$related && length $task) {
			my $jt = lc(_assign_trim($j->{'task'}));
			$related = 1 if length $jt && $jt eq lc $task;
		}
		next unless $related;
		my $ready = 1;
		for my $d (@{ ref $j->{'depends_on'} eq 'ARRAY' ? $j->{'depends_on'} : [] }) {
			my $dj = $jobs->{_assign_job_pad(_assign_trim($d))};
			$ready = 0 if ref $dj eq 'HASH' && lc($dj->{'status'} // 'open') ne 'done';
		}
		next unless $ready;
		push @slices, {
			id => $id,
			title => ($j->{'title'} // ''),
			paths => (ref $j->{'paths'} eq 'ARRAY' ? $j->{'paths'} : []),
			order => (defined $j->{'order'} && "$j->{'order'}" =~ /^-?\d+$/ ? int($j->{'order'}) : 0),
			estimate => ($j->{'estimate'} // ''),
			parent_id => ($j->{'parent_id'} // ''),
		};
	}
	@slices = sort { ($a->{'order'} <=> $b->{'order'}) || ($a->{'id'} cmp $b->{'id'}) } @slices;
	return ({ ok => 1, team => $team, slices => \@slices, count => scalar @slices,
		root_job => $root, task => $task }, '');
}

# The leader's cycle: find the team's ready slices, assign them to loitering
# members (one job per member, up to limit), and report whether the lead should
# loiter and await messages. A member given a job stops being loitering.
sub agent_team_leader_cycle {
	my ($common, $team, %o) = @_;
	$team = _assign_trim($team);
	return (undef, 'team id required') unless length $team;
	my ($roster, $lerr) = agent_team_load($common, $team);
	return (undef, $lerr || "no team $team") unless ref $roster eq 'HASH';
	my $from = _assign_trim($o{'from'});
	$from = _assign_trim($roster->{'leader'}) unless length $from;
	return (undef, 'team has no leader; pass from') unless length $from;
	my ($loit) = eval { agent_team_loitering_members($common, $team) };
	my @loiter = @{ (ref $loit eq 'HASH' ? ($loit->{'loitering'} || []) : []) };
	my @workers = map { $_->{'agent'} } @loiter;
	my ($found) = eval { agent_team_find_slices($common, $team) };
	my @slices = @{ (ref $found eq 'HASH' ? ($found->{'slices'} || []) : []) };
	my $limit = (defined $o{'limit'} && !ref $o{'limit'} && "$o{'limit'}" =~ /^\d+$/ && $o{'limit'} > 0)
		? int($o{'limit'}) : 0;
	my @assigned;
	while (@workers && @slices) {
		last if $limit && scalar(@assigned) >= $limit;
		my $worker = shift @workers;
		my $sl = shift @slices;
		my $text = "Leader cycle: you own job $sl->{'id'} - $sl->{'title'}. "
			. "Ack this assignment, work it in your worktree, report result; "
			. "then return to loitering in the peasantry until your context is over 70% full.";
		my ($res, $err) = agent_team_assign_job($common, $team,
			from => $from, worker => $worker, job => $sl->{'id'}, text => $text);
		if ($err || ref $res ne 'HASH') {
			push @assigned, { worker => $worker, job => $sl->{'id'}, ok => 0,
				error => ($err || 'could not assign the job') };
			next;
		}
		eval { &subs::agent_peasant_loiter_clear($common, $worker) };
		push @assigned, { worker => $worker, job => $sl->{'id'}, ok => 1,
			corr => ($res->{'corr'} // ''), message => ($res->{'message'} // undef) };
	}
	my $ok_count = scalar grep { $_->{'ok'} } @assigned;
	return ({
		ok => 1, team => $team, from => $from,
		assigned => \@assigned, assigned_count => $ok_count,
		loitering => [ map { $_->{'agent'} } @loiter ],
		loitering_count => scalar @loiter,
		ready => [ map { $_->{'id'} } @slices ],
		ready_count => scalar @slices,
		awaiting => ($ok_count ? 0 : 1),
		wait => ($ok_count ? 0 : 1),
	}, '');
}

# The team lead's status digest: what each member is doing right now (its open
# team assignment job and state, its roster status) and which members are
# loitering and for how long. The MCP server appends the text to a team lead's
# loiter or team-wait result when it returns or times out, so the lead sees
# the team at every wake. Pure read.
sub _team_lead_duration_text {
	my ($sec) = @_;
	return '0s' unless defined $sec && !ref $sec && $sec > 0;
	$sec = int($sec);
	return "${sec}s" if $sec < 120;
	my $min = int($sec / 60);
	return "${min}m" if $min < 60;
	my $hr = int($min / 60);
	return "${hr}h" . ($min % 60 ? sprintf('%02dm', $min % 60) : '') if $hr < 48;
	return int($hr / 24) . 'd';
}

# Whether two agent ids name the same agent runtime (mcp:zed and its scoped
# mcp:zed/<scope> form, coding-agent likewise). Pure.
sub _team_agent_same {
	my ($a, $b) = @_;
	return 0 unless defined $a && !ref $a && defined $b && !ref $b && length $a && length $b;
	return 1 if "$a" eq "$b";
	my $af = $a =~ m{^([^/]+)/} ? $1 : $a;
	my $bf = $b =~ m{^([^/]+)/} ? $1 : $b;
	return 0 unless $af eq $bf && ($af =~ m{^mcp:} || $af eq 'coding-agent');
	return ($a !~ m{/} || $b !~ m{/}) ? 1 : 0;
}

# Whether the agent holds a job: an open team assignment or a board job it
# claimed and has not finished. An agent with either is on a job, not waiting.
sub _team_agent_has_job {
	my ($common, $agent, $open, $jobs) = @_;
	return 1 if ref $open eq 'HASH' && $open->{$agent} && @{ $open->{$agent} };
	$jobs = _team_assign_jobs_load($common) unless ref $jobs eq 'HASH';
	for my $id (keys %$jobs) {
		my $j = $jobs->{$id};
		next unless ref $j eq 'HASH';
		my $st = lc($j->{'status'} // 'open');
		next if $st eq 'done';
		next if length($j->{'completed_at'} // '') || length($j->{'completed_by'} // '');
		my $cb = $j->{'claimed_by'} // '';
		return 1 if _team_agent_same($cb, $agent);
	}
	return 0;
}

# A team member with no job reminds its team leader that it is waiting for a
# job: a 'ready' team note to the leader for each team it belongs to (never
# when it is the leader), at most once per cooldown seconds per team (recorded
# on the member row as wait_reminded_at). No reminder goes out while the agent
# holds an open team assignment or has claimed an unfinished board job. Takes
# the board lock itself for the send and the cooldown write.
sub agent_team_waiting_reminder {
	my ($common, $agent, %o) = @_;
	$agent = _assign_trim($agent);
	return (undef, 'agent required') unless length $agent;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $cooldown = (defined $o{'cooldown'} && !ref $o{'cooldown'} && "$o{'cooldown'}" =~ /^\d+$/) ? int($o{'cooldown'}) : 300;
	my $only = _assign_trim($o{'team'});
	my $dir = agent_team_teams_dir($common);
	opendir(my $dh, $dir) or return ({ ok => 1, agent => $agent, sent => 0, teams => [], reason => 'no team board' }, '');
	my @names = sort grep { /^[A-Za-z0-9_.-]+\.json$/ } readdir($dh);
	closedir $dh;
	my $jobs = _team_assign_jobs_load($common);
	my @sent;
	for my $name (@names) {
		my $roster = agent_team_read_json("$dir/$name");
		next unless ref $roster eq 'HASH';
		my $tid = (defined $roster->{'id'} && !ref $roster->{'id'} && length "$roster->{'id'}") ? "$roster->{'id'}" : ($name =~ s/\.json$//r);
		next if length $only && $tid ne $only;
		my $members = ref $roster->{'members'} eq 'HASH' ? $roster->{'members'} : {};
		my $m = $members->{$agent};
		next unless ref $m eq 'HASH';
		my $leader = (defined $roster->{'leader'} && !ref $roster->{'leader'}) ? "$roster->{'leader'}" : '';
		next unless length $leader;
		next if $leader eq $agent;
		my $open = _team_open_assignments($roster);
		next if _team_agent_has_job($common, $agent, $open, $jobs);
		my $last = int($m->{'wait_reminded_at'} || 0);
		next if $cooldown > 0 && $last > 0 && ($now - $last) < $cooldown;
		my $who = (defined $m->{'name'} && !ref $m->{'name'} && length "$m->{'name'}")
			? "$m->{'name'} ($agent)" : $agent;
		my $text = "$who has no job and is waiting for a job on team $tid. Run the leader cycle to assign a ready slice.";
		my ($msg, $serr) = agent_team_send($common, $tid, $agent, 'leader', $text,
			type => 'ready', priority => 'normal');
		next unless ref $msg eq 'HASH' && !$serr;
		agent_team_with_lock($common, sub {
			my ($r, $e) = agent_team_load($common, $tid);
			return unless ref $r eq 'HASH' && ref $r->{'members'} eq 'HASH' && ref $r->{'members'}{$agent} eq 'HASH';
			$r->{'members'}{$agent}{'wait_reminded_at'} = $now;
			agent_team_save($common, $r);
		});
		push @sent, {
			team => $tid, leader => $leader,
			message => $msg, message_id => ($msg->{'id'} // ''),
			text => $text,
		};
	}
	return ({
		ok => 1, agent => $agent, sent => scalar(@sent), teams => \@sent,
		(@sent ? () : (reason => 'no waiting reminder needed')),
	}, '');
}

sub agent_team_lead_status {
	my ($common, $team, %o) = @_;
	$team = _assign_trim($team);
	return (undef, 'team id required') unless length $team;
	my ($roster, $lerr) = agent_team_load($common, $team);
	return (undef, $lerr || "no team $team") unless ref $roster eq 'HASH';
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $self = _assign_trim(defined $o{'agent'} ? $o{'agent'} : $o{'from'});
	my $member = (ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
	my $open = _team_open_assignments($roster);
	my $jobs = _team_assign_jobs_load($common);
	my ($loit) = eval { agent_team_loitering_members($common, $team) };
	my %loit_of;
	for my $row (@{ (ref $loit eq 'HASH' ? ($loit->{'loitering'} || []) : []) }) {
		next unless ref $row eq 'HASH' && defined $row->{'agent'} && !ref $row->{'agent'};
		$loit_of{"$row->{'agent'}"} = $row;
	}
	my (@agents, @loitering, @waiting);
	for my $agent (sort keys %$member) {
		next if length $self && $agent eq $self;
		my $m = $member->{$agent};
		next unless ref $m eq 'HASH';
		my @rows;
		for my $a (@{ $open->{$agent} || [] }) {
			my $jid = _assign_job_pad(_assign_trim($a->{'job'}));
			my $j = length $jid && ref $jobs->{$jid} eq 'HASH' ? $jobs->{$jid} : undef;
			push @rows, {
				job => $jid,
				state => ($a->{'state'} // 'queued'),
				(defined $a->{'corr'} && length "$a->{'corr'}" ? (corr => "$a->{'corr'}") : ()),
				($j ? (title => ($j->{'title'} // ''), job_status => ($j->{'status'} // '')) : ()),
			};
		}
		my $lr = $loit_of{$agent};
		my $since = $lr ? int($lr->{'since'} || 0) : 0;
		my $for_s = ($lr && $since > 0 && $now >= $since) ? ($now - $since) : undef;
		my $row = {
			agent => $agent,
			(defined $m->{'name'} && !ref $m->{'name'} && length "$m->{'name'}" ? (name => "$m->{'name'}") : ()),
			role => ($m->{'role'} // 'worker'),
			status => ($m->{'status'} // 'joined'),
			assignments => \@rows,
			last_seen => int($m->{'last_seen'} || 0),
		};
		if ($lr) {
			$row->{'loitering'} = 1;
			$row->{'loiter_since'} = $since if $since > 0;
			$row->{'loitering_for'} = $for_s if defined $for_s;
			$row->{'loitering_text'} = _team_lead_duration_text($for_s) if defined $for_s;
			$row->{'context_pct'} = $lr->{'context_pct'} if defined $lr->{'context_pct'};
			push @loitering, {
				agent => $agent,
				(defined $m->{'name'} && !ref $m->{'name'} && length "$m->{'name'}" ? (name => "$m->{'name'}") : ()),
				(defined $for_s ? (seconds => $for_s, text => _team_lead_duration_text($for_s)) : ()),
			};
		}
		if (!@{ $row->{'assignments'} }) {
			$row->{'waiting_for_job'} = 1;
			push @waiting, {
				agent => $agent,
				(defined $m->{'name'} && !ref $m->{'name'} && length "$m->{'name'}" ? (name => "$m->{'name'}") : ()),
				loitering => ($lr ? 1 : 0),
				(defined $for_s ? (seconds => $for_s, text => _team_lead_duration_text($for_s)) : ()),
			};
		}
		push @agents, $row;
	}
	my $leader = (defined $roster->{'leader'} && !ref $roster->{'leader'}) ? "$roster->{'leader'}" : '';
	my @lines;
	push @lines, "team lead status: team $team"
		. (length $leader ? " (leader $leader)" : '')
		. ': ' . scalar(@agents) . ' agent(s)';
	for my $r (@agents) {
		my $who = (defined $r->{'name'} && length $r->{'name'}) ? "$r->{'name'} ($r->{'agent'})" : $r->{'agent'};
		my @bits = ('[' . $r->{'status'} . ']');
		if (@{ $r->{'assignments'} }) {
			my @js = map {
				'job ' . $_->{'job'} . ' ' . ($_->{'state'} // 'queued')
					. (length($_->{'title'} // '') ? " ($_->{'title'})" : '')
			} @{ $r->{'assignments'} };
			push @bits, join('; ', @js);
		}
		if ($r->{'loitering'}) {
			push @bits, 'loitering'
				. (defined $r->{'loitering_text'} ? ' for ' . $r->{'loitering_text'} : ' (duration unknown)')
				. (defined $r->{'context_pct'} ? ' (context ' . $r->{'context_pct'} . '%)' : '');
		}
		elsif (!@{ $r->{'assignments'} }) {
			push @bits, 'no job, waiting for one';
		}
		if ($r->{'last_seen'}) {
			push @bits, 'last seen ' . _team_lead_duration_text($now - $r->{'last_seen'}) . ' ago';
		}
		push @lines, '  ' . $who . ' ' . join(' ', @bits);
	}
	if (@loitering) {
		push @lines, 'loitering: ' . join(', ', map {
			my $w = (defined $_->{'name'} && length $_->{'name'}) ? "$_->{'name'} ($_->{'agent'})" : $_->{'agent'};
			$w . (defined $_->{'text'} ? ' for ' . $_->{'text'} : '')
		} @loitering);
	}
	else {
		push @lines, 'loitering: none';
	}
	if (@waiting) {
		push @lines, 'waiting for a job: ' . join(', ', map {
			my $w = (defined $_->{'name'} && length $_->{'name'}) ? "$_->{'name'} ($_->{'agent'})" : $_->{'agent'};
			$w . ($_->{'loitering'} && defined $_->{'text'} ? ' (loitering ' . $_->{'text'} . ')' : '')
		} @waiting);
	}
	else {
		push @lines, 'waiting for a job: none';
	}
	return ({
		ok => 1, team => $team, leader => $leader,
		agents => \@agents, count => scalar(@agents),
		loitering => \@loitering, loitering_count => scalar(@loitering),
		waiting_for_job => \@waiting, waiting_count => scalar(@waiting),
		now => $now,
		text => join("\n", @lines) . "\n",
	}, '');
}

# The team id whose leader seat this agent holds, or '' when it leads none.
# Used for the survey exemption: a team lead does not write, so its reads stay
# open while it watches the peasantry and the job board for its team.
sub agent_team_agent_leads {
	my ($common, $agent) = @_;
	$agent = _assign_trim($agent);
	return '' unless length $agent;
	my $dir = agent_team_teams_dir($common);
	opendir(my $dh, $dir) or return '';
	my @names = sort grep { /^[A-Za-z0-9_.-]+\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $roster = agent_team_read_json("$dir/$name");
		next unless ref $roster eq 'HASH';
		my $lead = $roster->{'leader'};
		next unless defined $lead && !ref $lead && length "$lead";
		return ($roster->{'id'} // ($name =~ s/\.json$//r)) if "$lead" eq $agent;
	}
	return '';
}

1;
