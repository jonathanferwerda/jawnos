package subs;
# AgentTeams.pm - durable leader/worker teams on the shared claim/job board.
#
# Slice 1 (board job 00000032, epic 00000031, docs/agent-teams.md): named team
# roster, team addressing, correlated team mailboxes and assignment state.
# This module holds storage + rules and takes the git common dir ($common) so
# tests can run against a temp board with no git repo or subprocess; the thin
# scripts/agent_teams.pl wrapper resolves the real common dir and ARGV. Team
# roster and team messages share the claims board lock (agent-claims/.lock) so
# message ids and roster state stay consistent with agent_claim.pl.
#
# No wake/blocking-receive here (Slice 2) and no leader/worker verb or thread
# integration (Slice 3). Messages reuse the agent_claim.pl JSON shape and the
# messages/ directory; team fields are additive and old readers ignore them.

use strict;
use warnings;
use JSON::PP ();
use Fcntl qw(:flock);
use File::Path qw(make_path);

my $DIR_NAME      = 'agent-claims';
my $TEAMS_DIR     = 'teams';
my $MESSAGES_DIR  = 'messages';
my $LOCK_NAME     = '.lock';

my $JSON      = JSON::PP->new->utf8->canonical;
my $JSON_ONE  = JSON::PP->new->utf8->canonical;

my %TYPES = map { $_ => 1 } qw(join assign ack result ready error heartbeat shutdown);
my %STATUSES = map { $_ => 1 } qw(joined ready busy acked replied done lost);
my %ROLES = map { $_ => 1 } qw(leader worker);

# ---- paths / io -------------------------------------------------------------

sub agent_team_board_dir {
	my ($common) = @_;
	my $dir = "$common/$DIR_NAME";
	make_path($dir) unless -d $dir;
	return $dir;
}

sub agent_team_teams_dir {
	my ($common) = @_;
	my $dir = agent_team_board_dir($common) . "/$TEAMS_DIR";
	make_path($dir) unless -d $dir;
	return $dir;
}

sub agent_team_messages_dir {
	my ($common) = @_;
	my $dir = agent_team_board_dir($common) . "/$MESSAGES_DIR";
	make_path($dir) unless -d $dir;
	return $dir;
}

sub agent_team_with_lock {
	my ($common, $code) = @_;
	my $board = agent_team_board_dir($common);
	open(my $fh, '>>', "$board/$LOCK_NAME")
		or die "agent_teams: cannot open $board/$LOCK_NAME: $!";
	flock($fh, LOCK_EX) or die "agent_teams: cannot lock $board/$LOCK_NAME: $!";
	my @result = eval { $code->() };
	my $err = $@;
	close $fh;
	die $err if $err;
	return wantarray ? @result : $result[0];
}

sub agent_team_read_json {
	my ($path) = @_;
	return undef unless defined $path && -f $path;
	open(my $fh, '<', $path) or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	my $d = eval { $JSON_ONE->decode($text // '') };
	return ref $d eq 'HASH' ? $d : undef;
}

sub agent_team_write_json_atomic {
	my ($path, $data) = @_;
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>', $tmp) or die "agent_teams: cannot write $tmp: $!";
	print $fh $JSON->encode($data);
	close($fh) or do { unlink $tmp; die "agent_teams: cannot close $tmp: $!" };
	unless (rename($tmp, $path)) {
		unlink $tmp;
		die "agent_teams: cannot rename $tmp: $!";
	}
	return $path;
}

sub agent_team_next_numeric_id {
	my ($dir) = @_;
	my $max = 0;
	if (opendir(my $dh, $dir)) {
		for my $name (readdir($dh)) {
			next unless $name =~ /^(\d+)\.json$/;
			my $n = $1 + 0;
			$max = $n if $n > $max;
		}
		closedir $dh;
	}
	return sprintf('%08d', $max + 1);
}

sub agent_team_correlation_id {
	return sprintf('corr-%d-%06d', time(), int(rand(1_000_000)));
}

sub agent_team_valid_id {
	my ($id) = @_;
	return defined $id && $id =~ /^[A-Za-z0-9_.-]{1,64}$/ ? 1 : 0;
}

# ---- roster -----------------------------------------------------------------

sub agent_team_load {
	my ($common, $id) = @_;
	return (undef, 'team id required') unless agent_team_valid_id($id);
	my $path = agent_team_teams_dir($common) . "/$id.json";
	my $roster = agent_team_read_json($path);
	return (undef, "no team $id") unless $roster;
	$roster->{'members'} = {} unless ref $roster->{'members'} eq 'HASH';
	return ($roster, '');
}

sub agent_team_save {
	my ($common, $roster) = @_;
	$roster->{'updated_at'} = time();
	my $path = agent_team_teams_dir($common) . "/$roster->{'id'}.json";
	return agent_team_write_json_atomic($path, $roster);
}

sub agent_team_create {
	my ($common, %a) = @_;
	my $leader = $a{'leader'} // $a{'agent'} // '';
	return (undef, 'leader/agent required') unless length $leader;
	return agent_team_with_lock($common, sub {
		my $tdir = agent_team_teams_dir($common);
		my $id = $a{'id'};
		if (!defined $id || !length $id) {
			$id = agent_team_next_numeric_id($tdir);
		}
		return (undef, "invalid team id $id") unless agent_team_valid_id($id);
		my $path = "$tdir/$id.json";
		if (-f $path) {
			if ($a{'if_missing'}) {
				my $existing = agent_team_read_json($path);
				if (ref $existing eq 'HASH') {
					$existing->{'reused'} = JSON::PP::true;
					return ($existing, '');
				}
			}
			return (undef, "team $id already exists");
		}
		my $now = time();
		my $roster = {
			id         => $id,
			leader     => $leader,
			root_job   => $a{'root_job'} // $a{'job'} // undef,
			task       => $a{'task'} // undef,
			created_by => $a{'agent'} // $leader,
			created_at => $now,
			updated_at => $now,
			epoch      => 1,
			members    => {
				$leader => {
					agent => $leader, role => 'leader', status => 'joined',
					thread => $a{'thread'} // undef, host => $a{'host'} // undef,
					last_seen => $now,
				},
			},
			assignments => {},
		};
		agent_team_write_json_atomic($path, $roster);
		return ($roster, '');
	});
}

# Remove an empty team from the Teams board. A team with members is refused so a
# person cannot drop working agents by deleting their lane; return them first.
sub agent_team_delete {
	my ($common, $id) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return (undef, 'team id required') unless length $id;
	return (undef, "invalid team id $id") unless agent_team_valid_id($id);
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my $members = (ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
		my @names = grep { defined $_ && length $_ } keys %{$members};
		return (undef, "team $id has members; return them first") if @names;
		my $path = agent_team_teams_dir($common) . "/$id.json";
		unlink $path or return (undef, "could not delete team $id");
		return ($roster, '');
	});
}

sub agent_team_add_member {
	my ($common, $id, $agent, %a) = @_;
	return (undef, 'agent required') unless defined $agent && length $agent;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my $now = time();
		my $role = $a{'role'} // 'worker';
		$role = 'worker' unless $ROLES{$role};
		if (my $m = $roster->{'members'}{$agent}) {
			$m->{'role'}   = $role if $a{'set_role'};
			$m->{'status'} = $a{'status'} if defined $a{'status'} && $STATUSES{$a{'status'}};
			$m->{'thread'} = $a{'thread'} if exists $a{'thread'};
			$m->{'host'}   = $a{'host'} if exists $a{'host'};
			for my $k (qw(character model model_reason model_source work_profile)) {
				$m->{$k} = $a{$k} if exists $a{$k};
			}
			$m->{'last_seen'} = $now;
		} else {
			$roster->{'members'}{$agent} = {
				agent => $agent, role => $role,
				status => (defined $a{'status'} && $STATUSES{$a{'status'}}) ? $a{'status'} : 'joined',
				thread => $a{'thread'} // undef, host => $a{'host'} // undef,
				last_seen => $now,
			};
			for my $k (qw(character model model_reason model_source work_profile)) {
				$roster->{'members'}{$agent}{$k} = $a{$k} if exists $a{$k}; 
			}
		}
		agent_team_save($common, $roster);
		return ($roster, '');
	});
}

# Text of the high-priority "worker joined; you are the leader" note. Shared
# by `add --notify` (the owner adds a helper around a running job) and `join`
# (an agent from any runtime adds itself), so the leader sees the same assign
# address and wait command either way.
sub agent_team_join_note_text {
	my ($id, $roster, $worker, %o) = @_;
	my $lead = $roster->{'leader'} // '';
	my $job = $roster->{'root_job'} ? " for job $roster->{root_job}" : '';
	my @where;
	push @where, 'thread ' . $o{'thread'} if defined $o{'thread'} && length $o{'thread'};
	push @where, 'host ' . $o{'host'} if defined $o{'host'} && length $o{'host'};
	my $where = @where ? ' (' . join(', ', @where) . ')' : '';
	return "team $id: worker $worker joined$where. You are the leader ($lead) of team $id$job. "
		. "Delegate a disjoint slice: agent_teams.pl send --id $id --from $lead --to team:$id/$worker --type assign --corr <corr> --text \"...\"; "
		. "collect ack/result with: agent_teams.pl wait --id $id --agent $lead; "
		. "heartbeat and lease/reap recover a lost worker. Addresses: leader, all, team:$id, team:$id/<agent>.";
}

# Self-join: any runtime (Zed MCP, opencode, a Coding thread, a third-party
# IDE) adds its acting agent to an existing team and notifies the leader once.
# An existing member is refreshed without a second note; host defaults to the
# caller's host and the caller supplies a unique agent id via --agent or
# JAWNOS_AGENT. Returns the roster, added/already and the join note.
sub agent_team_join {
	my ($common, $id, $agent, %a) = @_;
	return (undef, 'agent required') unless defined $agent && length $agent;
	return (undef, 'team id required') unless agent_team_valid_id($id);
	my ($roster, $err, $added);
	($roster, $err, $added) = agent_team_with_lock($common, sub {
		my ($r, $e) = agent_team_load($common, $id);
		return (undef, $e) if $e;
		my $now = time();
		my $is_new = $r->{'members'}{$agent} ? 0 : 1;
		my $role = $a{'role'} // 'worker';
		$role = 'worker' unless $ROLES{$role};
		if (my $m = $r->{'members'}{$agent}) {
			$m->{'thread'} = $a{'thread'} if exists $a{'thread'};
			$m->{'host'}   = $a{'host'}   if exists $a{'host'};
			$m->{'status'} = $a{'status'} if defined $a{'status'} && $STATUSES{$a{'status'}};
			$m->{'last_seen'} = $now;
		} else {
			$r->{'members'}{$agent} = {
				agent => $agent, role => $role,
				status => (defined $a{'status'} && $STATUSES{$a{'status'}}) ? $a{'status'} : 'joined',
				thread => $a{'thread'} // undef, host => $a{'host'} // undef,
				last_seen => $now,
			};
		}
		agent_team_save($common, $r);
		return ($r, '', $is_new);
	});
	return (undef, $err) if $err;
	my $notify = exists $a{'notify'} ? ($a{'notify'} ? 1 : 0) : 1;
	my $lead = $roster->{'leader'} // '';
	my ($note, $notice) = (undef, '');
	if ($notify && $added) {
		if (!length $lead) {
			$notice = 'no leader to notify';
		} elsif ($lead eq $agent) {
			$notice = 'leader joined the team';
		} else {
			my $text = agent_team_join_note_text($id, $roster, $agent,
				thread => $a{'thread'}, host => $a{'host'});
			my ($m, $se) = agent_team_send($common, $id, $agent, 'leader', $text,
				type => 'join', priority => 'high',
				worktree => $a{'worktree'}, branch => $a{'branch'});
			if ($se) { $notice = $se; } else { $note = $m; }
		}
	}
	return ({
		team     => $roster,
		member   => $agent,
		added    => ($added ? 1 : 0),
		already  => ($added ? 0 : 1),
		notified => $note,
		notice   => $notice,
	}, '');
}

sub agent_team_remove_member {
	my ($common, $id, $agent) = @_;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		return (undef, "$agent is not in team $id") unless $roster->{'members'}{$agent};
		delete $roster->{'members'}{$agent};
		my $notice = '';
		if (($roster->{'leader'} // '') eq $agent) {
			my @rest = sort keys %{ $roster->{'members'} };
			if (@rest) {
				my $new = $rest[0];
				$roster->{'leader'} = $new;
				$roster->{'members'}{$new}{'role'} = 'leader';
				$notice = "leadership transferred to $new";
			} else {
				$roster->{'leader'} = '';
				$notice = 'team has no members or leader';
			}
		}
		agent_team_save($common, $roster);
		return ($roster, $notice);
	});
}

sub agent_team_set_leader {
	my ($common, $id, $agent) = @_;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		return (undef, "$agent is not in team $id") unless $roster->{'members'}{$agent};
		my $old = $roster->{'leader'};
		if (defined $old && length $old && $old ne $agent && $roster->{'members'}{$old}) {
			$roster->{'members'}{$old}{'role'} = 'worker';
		}
		$roster->{'leader'} = $agent;
		$roster->{'members'}{$agent}{'role'} = 'leader';
		$roster->{'members'}{$agent}{'last_seen'} = time();
		agent_team_save($common, $roster);
		return ($roster, '');
	});
}

sub agent_team_set_member_status {
	my ($common, $id, $agent, $status) = @_;
	return (undef, "unknown status $status") unless $STATUSES{$status};
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my $m = $roster->{'members'}{$agent};
		return (undef, "$agent is not in team $id") unless $m;
		$m->{'status'} = $status;
		$m->{'last_seen'} = time();
		agent_team_save($common, $roster);
		return ($roster, '');
	});
}

sub agent_team_list {
	my ($common) = @_;
	return agent_team_with_lock($common, sub {
		my $tdir = agent_team_teams_dir($common);
		my @out;
		opendir(my $dh, $tdir) or return \@out;
		for my $name (sort readdir($dh)) {
			next unless $name =~ /^([A-Za-z0-9_.-]+)\.json$/;
			my $r = agent_team_read_json("$tdir/$name");
			next unless $r;
			push @out, {
				id       => $r->{'id'},
				leader   => $r->{'leader'},
				root_job => $r->{'root_job'},
				task     => $r->{'task'},
				members  => scalar(keys %{ $r->{'members'} || {} }),
				updated_at => $r->{'updated_at'},
			};
		}
		closedir $dh;
		return \@out;
	});
}

# ---- addressing -------------------------------------------------------------

sub agent_team_address_parse {
	my ($addr) = @_;
	$addr = '' unless defined $addr;
	$addr =~ s/^\s+|\s+$//g;
	return { kind => 'all', raw => $addr } if $addr eq 'all';
	return { kind => 'leader', raw => $addr } if $addr eq 'leader';
	if ($addr =~ m{^team:([^/]+?)(?:/(.+))?$}) {
		my ($id, $member) = ($1, $2);
		if (defined $member && length $member) {
			return { kind => 'member', team => $id, agent => $member, raw => $addr };
		}
		return { kind => 'team', team => $id, raw => $addr };
	}
	return { kind => 'direct', agent => $addr, raw => $addr };
}

sub agent_team_recipients {
	my ($parsed, $roster, $sender) = @_;
	my @agents;
	my $kind = $parsed->{'kind'} // 'direct';
	if ($kind eq 'all') {
		@agents = keys %{ ($roster && $roster->{'members'}) || {} };
	} elsif ($kind eq 'team') {
		my $id = $parsed->{'team'};
		if ($roster && (!$roster->{'id'} || $roster->{'id'} eq $id)) {
			@agents = keys %{ $roster->{'members'} || {} };
		}
	} elsif ($kind eq 'member') {
		my $id = $parsed->{'team'};
		if ($roster && (!$roster->{'id'} || $roster->{'id'} eq $id)) {
			my $a = $parsed->{'agent'};
			@agents = ($a) if $roster->{'members'}{$a};
		}
	} elsif ($kind eq 'leader') {
		if ($roster && defined $roster->{'leader'} && length $roster->{'leader'}) {
			@agents = ($roster->{'leader'});
		}
	} else {
		@agents = ($parsed->{'agent'}) if defined $parsed->{'agent'} && length $parsed->{'agent'};
	}
	my %seen;
	# The leader address names the leader even when the leader is the sender:
	# the dynamic-join note an active leader sends when it adds a helper has to
	# reach that same leader, and reap's lost-worker note names the leader too.
	my $keep_sender = ($kind eq 'leader') ? 1 : 0;
	return grep { defined $_ && length $_ && !$seen{$_}++ && ($keep_sender || !defined $sender || $_ ne $sender) } @agents;
}

# ---- messages / correlation / assignment state -----------------------------

sub agent_team_message_types { return sort keys %TYPES; }

sub agent_team_message_validate {
	my ($m) = @_;
	return (0, 'message must be a hash') unless ref $m eq 'HASH';
	my $from = $m->{'from'};
	my $to   = $m->{'to'};
	my $type = $m->{'type'};
	return (0, 'from required') unless defined $from && length $from;
	return (0, 'to required')   unless defined $to && length $to;
	return (0, 'type required') unless defined $type && length $type;
	return (0, "unknown team message type $type") unless $TYPES{$type};
	return (0, 'team_id required for team messages') unless defined $m->{'team_id'} && length $m->{'team_id'};
	if ($type eq 'assign') {
		# correlation is auto-assigned by send(); a caller may supply one.
	} elsif ($type eq 'result' || $type eq 'ack' || $type eq 'error') {
		my $corr = $m->{'correlation_id'} // $m->{'reply_to'};
		return (0, "$type requires correlation_id or reply_to") unless defined $corr && length $corr;
	}
	return (1, '');
}

# assignment state machine: queued -> acked -> replied; error from any active.
sub agent_team_assignment_transition {
	my ($state, $event) = @_;
	$state = 'queued' unless defined $state && length $state;
	my %next = (
		queued  => { ack => 'acked', result => 'replied', error => 'error', assign => 'queued' },
		acked   => { result => 'replied', error => 'error', ack => 'acked' },
		replied => { result => 'replied', ack => 'replied' },
		error   => { result => 'error', ack => 'error', error => 'error' },
	);
	my $row = $next{$state} or return undef;
	return $row->{$event};
}

sub agent_team_send {
	my ($common, $id, $from, $to, $text, %o) = @_;
	return (undef, 'from required') unless defined $from && length $from;
	return (undef, 'to required')   unless defined $to && length $to;
	return (undef, 'text required') unless defined $text && length $text;
	my $type = $o{'type'} // 'note';
	$type = 'assign' unless $TYPES{$type};  # free team text is an assign? no: default to a protocol note
	$type = $o{'type'} if $TYPES{ $o{'type'} // '' };
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my $parsed = agent_team_address_parse($to);
		my @recipients = agent_team_recipients($parsed, $roster, $from);
		# A direct address that is not a team/leader/all target still sends even
		# if the recipient is not a roster member (cross-agent heads-up); team
		# and leader addresses resolve to roster members only.
		if (!@recipients && ($parsed->{'kind'} eq 'direct')) {
			@recipients = ($parsed->{'agent'});
		}
		my $mdir = agent_team_messages_dir($common);
		my $mid = agent_team_next_numeric_id($mdir);
		my $now = time();
		my $corr = $o{'correlation_id'} // $o{'reply_to'};
		if (!defined $corr || !length $corr) {
			$corr = agent_team_correlation_id() if $type eq 'assign';
		}
		my $reply_to = $o{'reply_to'};
		my $m = {
			id        => $mid,
			from      => $from,
			to        => $to,
			text      => $text,
			priority  => $o{'priority'} // 'normal',
			time      => $now,
			team_id   => $id,
			type      => $type,
			to_agents => \@recipients,
		};
		$m->{'correlation_id'} = $corr if defined $corr && length $corr;
		$m->{'reply_to'} = $reply_to if defined $reply_to && length $reply_to;
		$m->{'worktree'} = $o{'worktree'} if defined $o{'worktree'} && length $o{'worktree'};
		$m->{'branch'}   = $o{'branch'}   if defined $o{'branch'}   && length $o{'branch'};
		my ($ok, $verr) = agent_team_message_validate($m);
		return (undef, $verr) unless $ok;
		agent_team_write_json_atomic("$mdir/$mid.json", $m);

		# roster bookkeeping: sender seen; assignment correlation/state.
		my $sender_member = $roster->{'members'}{$from};
		if ($sender_member) {
			$sender_member->{'last_seen'} = $now;
			if ($type eq 'ready') { $sender_member->{'status'} = 'ready'; }
			elsif ($type eq 'heartbeat') { $sender_member->{'last_seen'} = $now; }
			elsif ($type eq 'shutdown') { $sender_member->{'status'} = 'done'; }
		}
		$roster->{'assignments'} = {} unless ref $roster->{'assignments'} eq 'HASH';
		if ($type eq 'assign' && defined $corr) {
			my $worker = @recipients ? $recipients[0] : undef;
			$roster->{'assignments'}{$corr} = {
				corr => $corr, state => 'queued', worker => $worker,
				message_id => $mid, created_at => $now, updated_at => $now,
				attempts => 1, lease_ttl => agent_team_lease_ttl(), lease_until => $now + agent_team_lease_ttl(),
			};
			if ($worker && $roster->{'members'}{$worker}) {
				$roster->{'members'}{$worker}{'status'} = 'busy';
			}
		} elsif ($type eq 'ack' && defined $corr) {
			if (my $a = $roster->{'assignments'}{$corr}) {
				my $next = agent_team_assignment_transition($a->{'state'}, 'ack');
				if (defined $next) { $a->{'state'} = $next; $a->{'updated_at'} = $now; $a->{'ack_message_id'} = $mid; }
			}
		} elsif (($type eq 'result' || $type eq 'error') && defined $corr) {
			my $ev = $type eq 'result' ? 'result' : 'error';
			if (my $a = $roster->{'assignments'}{$corr}) {
				my $next = agent_team_assignment_transition($a->{'state'}, $ev);
				if (defined $next) {
					$a->{'state'} = $next; $a->{'updated_at'} = $now;
					$a->{'result_message_id'} = $mid;
					$a->{'result'} = $text if $type eq 'result';
				}
			}
			if ($from && $roster->{'members'}{$from}) {
				$roster->{'members'}{$from}{'status'} = $type eq 'result' ? 'done' : 'lost';
			}
		}
		agent_team_save($common, $roster);
		return ($m, '');
	});
}

sub agent_team_receive {
	my ($common, $id, $agent, %o) = @_;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return ([], $err) if $err;
		my $mdir = agent_team_messages_dir($common);
		my @out;
		my $since = $o{'since_id'};
		$since = 0 unless defined $since && $since =~ /^\d+$/;
		opendir(my $dh, $mdir) or return (\@out, '');
		my @files = sort grep { /^\d+\.json$/ } readdir($dh);
		closedir $dh;
		for my $name (@files) {
			my ($mid) = $name =~ /^(\d+)\.json$/;
			next if $mid + 0 <= $since + 0;
			my $m = agent_team_read_json("$mdir/$name");
			next unless $m && ($m->{'team_id'} // '') eq $id;
			next if defined $agent && length $agent && ($m->{'from'} // '') eq $agent && !$o{'include_sent'};
			if (defined $agent && length $agent) {
				my $to_agents = $m->{'to_agents'};
				my $hit = 0;
				if (ref $to_agents eq 'ARRAY' && @$to_agents) {
					$hit = 1 if grep { $_ eq $agent } @$to_agents;
				} else {
					my $parsed = agent_team_address_parse($m->{'to'});
					my @r = agent_team_recipients($parsed, $roster, $m->{'from'});
					$hit = 1 if grep { $_ eq $agent } @r;
				}
				next unless $hit;
			}
			push @out, $m;
		}
		@out = sort { ($a->{'time'}//0) <=> ($b->{'time'}//0) || ($a->{'id'}//'') cmp ($b->{'id'}//'') } @out;
		return (\@out, '');
	});
}

sub agent_team_lease_ttl { return 300; }

sub agent_team_scan_mail {
	my ($common, $id, $agent, %o) = @_;
	my $mdir = agent_team_messages_dir($common);
	my $since = $o{'since_id'};
	$since = 0 unless defined $since && $since =~ /^\d+$/;
	my @out;
	opendir(my $dh, $mdir) or return @out;
	my @files = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	my $roster;
	for my $name (@files) {
		my ($mid) = $name =~ /^(\d+)\.json$/;
		next if $mid + 0 <= $since + 0;
		my $m = agent_team_read_json("$mdir/$name");
		next unless $m && ($m->{'team_id'} // '') eq $id;
		next if defined $agent && length $agent && ($m->{'from'} // '') eq $agent && !$o{'include_sent'};
		if (defined $agent && length $agent) {
			my $to_agents = $m->{'to_agents'};
			my $hit = 0;
			if (ref $to_agents eq 'ARRAY' && @$to_agents) {
				$hit = 1 if grep { $_ eq $agent } @$to_agents;
			} else {
				$roster //= (agent_team_load($common, $id))[0];
				my $parsed = agent_team_address_parse($m->{'to'});
				my @r = agent_team_recipients($parsed, $roster, $m->{'from'});
				$hit = 1 if grep { $_ eq $agent } @r;
			}
			next unless $hit;
		}
		push @out, $m;
	}
	@out = sort { ($a->{'time'}//0) <=> ($b->{'time'}//0) || ($a->{'id'}//'') cmp ($b->{'id'}//'') } @out;
	return @out;
}

sub agent_team_wait_mail {
	my ($common, $id, $agent, $timeout, %o) = @_;
	$timeout = 0 unless defined $timeout && $timeout =~ /^\d+/;
	$timeout = int($timeout);
	my $deadline = time() + $timeout;
	my @found;
	while (1) {
		@found = agent_team_scan_mail($common, $id, $agent, %o);
		last if @found;
		last if time() >= $deadline;
		sleep 1;
	}
	return (\@found, '');
}

# Other rostered agents that joined the team: every member except the waiting
# agent, with a live status (joined/ready/busy/acked/replied); a done or lost
# member no longer counts.
sub agent_team_joined_others {
	my ($roster, $self) = @_;
	my $members = (ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
	my @out;
	for my $a (sort keys %$members) {
		next if defined $self && length $self && $a eq $self;
		my $m = $members->{$a};
		next unless ref $m eq 'HASH';
		my $st = lc($m->{'status'} // 'joined');
		next if $st eq 'done' || $st eq 'lost';
		push @out, {
			agent     => $a,
			role      => ($m->{'role'} // 'worker'),
			status    => $st,
			thread    => ($m->{'thread'} // ''),
			host      => ($m->{'host'} // ''),
			last_seen => ($m->{'last_seen'} // 0),
		};
	}
	return \@out;
}

# Poll the roster until at least $want other agents have joined, sleeping
# between reads without the board lock (like agent_team_wait_mail). Returns as
# soon as the count is met or the timeout elapses: ready is true only when the
# count is met, pending is how many more are needed.
sub agent_team_wait_members {
	my ($common, $id, $agent, $want, $timeout) = @_;
	$want = (defined $want && "$want" =~ /^\d+$/) ? int($want) : 0;
	$timeout = (defined $timeout && "$timeout" =~ /^\d+/) ? int($timeout) : 0;
	my $started = time();
	my $deadline = $started + $timeout;
	my ($roster, $err, $others);
	while (1) {
		($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		$others = agent_team_joined_others($roster, $agent);
		last if scalar(@$others) >= $want;
		last if time() >= $deadline;
		sleep 1;
	}
	my $n = scalar(@$others);
	return ({
		team    => $id,
		agent   => $agent,
		leader  => ($roster->{'leader'} // ''),
		want    => $want,
		joined  => $n,
		pending => ($n >= $want ? 0 : $want - $n),
		ready   => ($n >= $want ? JSON::PP::true : JSON::PP::false),
		members => $others,
		waited  => time() - $started,
	}, '');
}

sub agent_team_heartbeat {
	my ($common, $id, $agent, %o) = @_;
	return (undef, 'agent required') unless defined $agent && length $agent;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my $now = time();
		my $m = $roster->{'members'}{$agent};
		return (undef, "$agent is not in team $id") unless $m;
		$m->{'last_seen'} = $now;
		$m->{'status'} = $o{'status'} if defined $o{'status'} && length $o{'status'};
		my $corr = $o{'correlation_id'};
		if ($corr && ref $roster->{'assignments'} eq 'HASH' && (my $a = $roster->{'assignments'}{$corr})) {
			$a->{'lease_until'} = $now + agent_team_lease_ttl();
			$a->{'updated_at'} = $now;
			$a->{'worker'} = $agent unless defined $a->{'worker'} && length $a->{'worker'};
		}
		agent_team_save($common, $roster);
		return ($roster, '');
	});
}

sub agent_team_reap_expired {
	my ($common, %o) = @_;
	my $from = $o{'agent'} // 'reaper';
	return agent_team_with_lock($common, sub {
		my $now = time();
		my $ttl = agent_team_lease_ttl();
		my $tdir = agent_team_teams_dir($common);
		my @ids = $o{'id'} ? ($o{'id'}) : do {
			my @d;
			if (opendir(my $dh, $tdir)) { @d = map { /^([A-Za-z0-9_.-]+)\.json$/ ? $1 : () } readdir($dh); closedir $dh; }
			sort @d;
		};
		my @reaped;
		for my $tid (@ids) {
			my ($roster, $err) = agent_team_load($common, $tid);
			next if $err || !$roster;
			my $as = $roster->{'assignments'};
			next unless ref $as eq 'HASH';
			my $dirty = 0;
			for my $corr (keys %$as) {
				my $a = $as->{$corr};
				next unless ref $a eq 'HASH';
				my $state = $a->{'state'} // '';
				next if $state eq 'replied' || $state eq 'error';
				my $worker = $a->{'worker'};
				next unless defined $worker && length $worker;
				my $expired = 0;
				if ($a->{'lease_until'} && $a->{'lease_until'} =~ /^\d+(?:\.\d+)?$/) {
					next if $a->{'lease_until'} == 0;
					$expired = 1 if $a->{'lease_until'} < $now;
				} else {
					my $base = $a->{'updated_at'} || $a->{'created_at'} || 0;
					$expired = 1 if $base && ($now - $base) > $ttl;
				}
				next unless $expired;

				my $leader = $roster->{'leader'};
				my @to = $leader ? agent_team_recipients({ kind => 'leader' }, $roster, $from) : ();
				@to = ($leader) if !@to && $leader;
				my $mdir = agent_team_messages_dir($common);
				my $mid = agent_team_next_numeric_id($mdir);
				my $text = "worker $worker lost after lease expiry; slice $corr requeued";
				my $note = {
					id => $mid, from => $from, to => 'leader', text => $text,
					priority => 'high', time => $now, team_id => $tid, type => 'error',
					correlation_id => $corr, to_agents => \@to,
				};
				agent_team_write_json_atomic("$mdir/$mid.json", $note);

				if ($roster->{'members'}{$worker}) {
					$roster->{'members'}{$worker}{'status'} = 'lost';
					$roster->{'members'}{$worker}{'last_seen'} = $now;
				}
				$a->{'last_worker'} = $worker;
				$a->{'worker'} = undef;
				$a->{'state'} = 'queued';
				$a->{'attempts'} = ($a->{'attempts'} || 1) + 1;
				$a->{'lease_until'} = 0;
				$a->{'updated_at'} = $now;
				$a->{'reap_count'} = ($a->{'reap_count'} || 0) + 1;
				$a->{'last_notify_id'} = $mid;
				$a->{'last_reaped_at'} = $now;
				$dirty = 1;
				push @reaped, { team => $tid, corr => $corr, worker => $worker, notify_id => $mid };
			}
			agent_team_save($common, $roster) if $dirty;
		}
		return (\@reaped, '');
	});
}

1;
