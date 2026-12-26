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
	return length($job) >= 8 ? $job : sprintf('%08d', $job);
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
	my ($m, $serr) = agent_team_send($common, $id, $from, "team:$id/$worker", $body,
		type => 'assign', priority => 'high', correlation_id => $corr);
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
