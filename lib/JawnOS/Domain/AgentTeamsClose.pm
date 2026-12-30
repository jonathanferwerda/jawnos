package subs;

# AgentTeamsClose.pm - closing a team: one advisory shutdown note, every member
# retired and every queued/acked assignment terminated without a requeue, each
# member's active claim released on the shared claim board, any peasant tied to
# the team returned to the idle pool, and the team roster removed so the team
# no longer remains on the board. Continuation of AgentTeams.pm (both are
# package subs and share the AgentTeams helpers by name).
#
# Threads are not killed unless the caller passes stop_threads => 1: then every
# live house coding thread on the team is stopped through coding_run_cancel and
# all member claims are returned. The preflight option reports the active
# threads, uncommitted worktrees and member claims for the Teams board dialog.
# The claims and teams share agent-claims/.lock, so the claim release runs
# inside the same board lock as the roster removal.

use strict;
use warnings;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

my %LIVE_RUN = map { $_ => 1 } qw(queued active thinking subagents awaiting_approval);

my $_tc_trim = sub {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return "$v";
};

# The member identities (roster keys and agent ids) plus each member row, for
# matching claims and listing threads.
my $_tc_members = sub {
	my ($roster) = @_;
	my (%member_set, @members);
	my $mem = (ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
	for my $who (sort keys %$mem) {
		my $m = $mem->{$who};
		next unless ref $m eq 'HASH';
		my $agent = (defined $m->{'agent'} && !ref $m->{'agent'} && length $m->{'agent'}) ? "$m->{'agent'}" : $who;
		$member_set{$who} = 1;
		$member_set{$agent} = 1;
		push @members, {
			who => $who,
			agent => $agent,
			role => ($m->{'role'} // 'worker'),
			thread => (defined $m->{'thread'} && !ref $m->{'thread'} ? "$m->{'thread'}" : ''),
			host => (defined $m->{'host'} && !ref $m->{'host'} ? "$m->{'host'}" : ''),
			status => (defined $m->{'status'} && !ref $m->{'status'} ? "$m->{'status'}" : ''),
		};
	}
	return (\%member_set, \@members);
};

my $_tc_agent_hit = sub {
	my ($member_set, $agent) = @_;
	return 0 unless defined $agent && !ref $agent && length $agent;
	return 1 if $member_set->{$agent};
	for my $m (keys %$member_set) {
		next unless length $m;
		return 1 if index($agent, "$m/") == 0;
	}
	return 0;
};

# The uncommitted or untracked paths in a worktree, empty when it is clean or
# not a git checkout. Runs outside the board lock and only when the dialog
# asks or a close with running/dirty work needs the protection list.
my $_tc_git_dirty = sub {
	my ($path) = @_;
	return [] unless defined $path && !ref $path && length $path && -d $path;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, 'git', '-C', $path, 'status', '--porcelain', '--untracked-files=normal') };
	return [] unless $pid;
	close $in;
	local $/;
	my $text = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	return [] unless (($? >> 8) == 0);
	my @files;
	for my $line (split /\r?\n/, $text) {
		next unless length $line;
		my $f = substr($line, 3);
		$f =~ s/^\s+|\s+$//g;
		$f = $1 if $f =~ /\s+->\s+(.+)$/;
		$f =~ s/^"|"$//g;
		push @files, $f if length $f;
	}
	return \@files;
};

# Live coding runs held by the team's current member threads.
my $_tc_active_runs = sub {
	my ($roster) = @_;
	my @out;
	my (undef, $members) = $_tc_members->($roster);
	my %seen;
	for my $m (@$members) {
		my $th = $m->{'thread'} // '';
		next unless length $th && !$seen{$th}++;
		my $cur = eval { &subs::coding_run_current($th) };
		next unless ref $cur eq 'HASH';
		my $st = lc($cur->{'state'} // '');
		my $run = $cur->{'run'} // 0;
		next unless $LIVE_RUN{$st} && defined $run && "$run" =~ /^\d+$/ && $run > 0;
		push @out, {
			agent => $m->{'agent'},
			thread => $th,
			run => int($run),
			state => $st,
			worktree => (defined $cur->{'worktree'} && !ref $cur->{'worktree'} ? "$cur->{'worktree'}" : ''),
		};
	}
	return \@out;
};

# What a close would stop or return: active coding threads, worktrees with
# uncommitted work and the member claims on the shared board.
my $_tc_preflight = sub {
	my ($common, $id) = @_;
	$id = $_tc_trim->($id);
	return (undef, 'team id required') unless length $id;
	my ($roster, $err) = agent_team_load($common, $id);
	return (undef, $err) if $err;
	my ($member_set, $members) = $_tc_members->($roster);
	my @active;
	my %wt_agents;
	my %seen_thread;
	for my $m (@$members) {
		my $th = $m->{'thread'} // '';
		next unless length $th && !$seen_thread{$th}++;
		my $cur = eval { &subs::coding_run_current($th) };
		next unless ref $cur eq 'HASH';
		my $st = lc($cur->{'state'} // '');
		my $run = $cur->{'run'} // 0;
		my $wt = (defined $cur->{'worktree'} && !ref $cur->{'worktree'}) ? "$cur->{'worktree'}" : '';
		if ($LIVE_RUN{$st} && defined $run && "$run" =~ /^\d+$/ && $run > 0) {
			push @active, {
				agent => $m->{'agent'},
				thread => $th,
				run => int($run),
				state => $st,
				worktree => $wt,
			};
			push @{ $wt_agents{$wt} }, $m->{'agent'} if length $wt;
		}
		elsif (length $wt) {
			push @{ $wt_agents{$wt} }, $m->{'agent'};
		}
	}
	my @claims;
	my $board = agent_team_board_dir($common);
	if (opendir(my $dh, $board)) {
		my @names = sort grep { /^\d+[.]json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			my $rec = agent_team_read_json("$board/$name");
			next unless ref $rec eq 'HASH';
			my $agent = (defined $rec->{'agent'} && !ref $rec->{'agent'}) ? "$rec->{'agent'}" : '';
			next unless $_tc_agent_hit->($member_set, $agent);
			my $cid = (defined $rec->{'id'} && !ref $rec->{'id'} && length $rec->{'id'})
				? "$rec->{'id'}" : ($name =~ s/[.]json$//r);
			my $wt = (defined $rec->{'worktree'} && !ref $rec->{'worktree'}) ? "$rec->{'worktree'}" : '';
			push @claims, {
				id => $cid,
				agent => $agent,
				task => (defined $rec->{'task'} && !ref $rec->{'task'}) ? "$rec->{'task'}" : '',
				worktree => $wt,
			};
			push @{ $wt_agents{$wt} }, $agent if length $wt;
		}
	}
	my @uncommitted;
	for my $wt (sort keys %wt_agents) {
		next unless length $wt && -d $wt;
		my $files = $_tc_git_dirty->($wt);
		next unless ref $files eq 'ARRAY' && @$files;
		my %ag = map { $_ => 1 } grep { defined $_ && length $_ } @{ $wt_agents{$wt} || [] };
		my @shown = @$files > 20 ? @{$files}[0 .. 19] : @$files;
		push @uncommitted, {
			path => $wt,
			count => scalar(@$files),
			files => \@shown,
			agents => [ sort keys %ag ],
		};
	}
	return ({
		ok => 1,
		team => $id,
		leader => ($roster->{'leader'} // ''),
		active_threads => \@active,
		uncommitted => \@uncommitted,
		claims => \@claims,
	}, '');
};

sub agent_team_close {
	my ($common, $id, %o) = @_;
	$id = $_tc_trim->($id);
	return (undef, 'team id required') unless length $id;
	return $_tc_preflight->($common, $id) if $o{'preflight'};
	my ($pre, $lerr) = agent_team_load($common, $id);
	return (undef, $lerr) if $lerr;
	my $from = (defined $o{'from'} && !ref $o{'from'} && length $o{'from'}) ? "$o{'from'}" : ($pre->{'leader'} // '');
	$from =~ s/^\s+|\s+$//g if defined $from;
	return (undef, 'from required') unless defined $from && length $from;
	my $text = (defined $o{'text'} && !ref $o{'text'} && length $o{'text'}) ? "$o{'text'}" : 'team closed';
	my $feedback_nudge = "Record any team-system feedback: agent_teams.pl feedback add --id $id --from <agent> --text \"...\".";
	$text .= " $feedback_nudge" unless index($text, 'agent_teams.pl feedback') >= 0;
	my $stop_threads = $o{'stop_threads'} ? 1 : 0;
	# Which member claims must stay while a live thread or dirty worktree still
	# owns them: the dialog's checkbox opts in to stopping the threads and
	# returning those claims.
	my %protect;
	if (!$stop_threads) {
		for my $r (@{ $_tc_active_runs->($pre) }) {
			$protect{$r->{'agent'}} = 1 if defined $r->{'agent'} && length $r->{'agent'};
		}
		my ($pf) = eval { $_tc_preflight->($common, $id) };
		if (ref $pf eq 'HASH') {
			my %dirty = map { $_->{'path'} => 1 } grep { ref $_ eq 'HASH' && length($_->{'path'} // '') } @{ $pf->{'uncommitted'} || [] };
			for my $c (@{ $pf->{'claims'} || [] }) {
				next unless ref $c eq 'HASH';
				my $wt = $c->{'worktree'} // '';
				$protect{$c->{'agent'}} = 1 if length $wt && $dirty{$wt};
			}
		}
	}
	# The advisory shutdown note goes to the other members (or all of them when
	# the closer is not a member, such as the board).
	my ($note, $serr) = agent_team_send($common, $id, $from, 'all', $text, type => 'shutdown', priority => 'high');
	return (undef, $serr) if $serr;
	my @stopped;
	if ($stop_threads) {
		for my $r (@{ $_tc_active_runs->($pre) }) {
			my $ok = eval { &subs::coding_run_cancel($r->{'run'}) };
			push @stopped, { %$r, stopped => ($ok ? 1 : 0) };
		}
	}
	my $now = time();
	my $board = agent_team_board_dir($common);
	my $info = agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return { error => ($err || "no team $id") } if $err || !$roster;
		my $tpath = agent_team_teams_dir($common) . "/$id.json";
		return { error => "could not remove team $id" } unless unlink $tpath;
		my ($member_set, $members) = $_tc_members->($roster);
		my @retired;
		for my $m (@$members) {
			push @retired, {
				agent => $m->{'agent'},
				role => $m->{'role'},
				thread => $m->{'thread'},
				host => $m->{'host'},
			};
		}
		my $closed = 0;
		my $as = (ref $roster->{'assignments'} eq 'HASH') ? $roster->{'assignments'} : {};
		for my $corr (sort keys %$as) {
			my $a = $as->{$corr};
			next unless ref $a eq 'HASH';
			my $st = lc($a->{'state'} // 'queued');
			next if $st eq 'replied' || $st eq 'error';
			$a->{'state'} = 'error';
			$a->{'lease_until'} = 0;
			$a->{'closed_at'} = $now;
			$a->{'closed_by'} = $from;
			$a->{'updated_at'} = $now;
			$closed++;
		}
		my (@released, @kept);
		if (opendir(my $dh, $board)) {
			my @names = sort grep { /^\d+[.]json$/ } readdir($dh);
			closedir $dh;
			for my $name (@names) {
				my $path = "$board/$name";
				my $rec = agent_team_read_json($path);
				next unless ref $rec eq 'HASH';
				my $agent = (defined $rec->{'agent'} && !ref $rec->{'agent'}) ? "$rec->{'agent'}" : '';
				next unless length $agent;
				next unless $_tc_agent_hit->($member_set, $agent);
				my $claim_id = (defined $rec->{'id'} && !ref $rec->{'id'} && length $rec->{'id'})
					? "$rec->{'id'}" : ($name =~ s/[.]json$//r);
				my $keep = 0;
				if (!$stop_threads) {
					for my $p (keys %protect) {
						next unless length $p;
						if ($agent eq $p || index($agent, "$p/") == 0) { $keep = 1; last; }
					}
				}
				my $row = {
					id => $claim_id,
					agent => $agent,
					task => (defined $rec->{'task'} && !ref $rec->{'task'}) ? "$rec->{'task'}" : '',
				};
				if ($keep) {
					push @kept, $row;
					next;
				}
				if (unlink $path) {
					push @released, $row;
				}
			}
		}
		# Any idle-pool record tied to this team returns to the pool idle so no
		# busy peasant points at a closed team - except a member whose claim
		# was KEPT above (live thread or dirty worktree): that agent has not
		# said goodbye and is not returned, so its peasant record stays busy
		# on the closed team for the lifecycle sweeps to retire once the
		# thread ends, instead of loitering as available while still holding
		# the claim (the stale-claim path that later resurrects its job).
		my %kept_agent = map { $_->{'agent'} => 1 } grep { ref $_ eq 'HASH' && length($_->{'agent'} // '') } @kept;
		my @peasants;
		my $pdir = "$board/peasants";
		if (-d $pdir && opendir(my $pdh, $pdir)) {
			my @pnames = sort grep { /[.]json$/ } readdir($pdh);
			closedir $pdh;
			for my $pname (@pnames) {
				my $ppath = "$pdir/$pname";
				my $rec = agent_team_read_json($ppath);
				next unless ref $rec eq 'HASH';
				next unless defined $rec->{'team_id'} && !ref $rec->{'team_id'} && "$rec->{'team_id'}" eq $id;
				my $who = (defined $rec->{'agent'} && !ref $rec->{'agent'}) ? "$rec->{'agent'}" : '';
				if (length $who && $kept_agent{$who}) {
					push @peasants, { agent => $who, kept => 1 };
					next;
				}
				$rec->{'status'} = 'idle';
				delete @{$rec}{qw(team_id reserved_at reserved_by reserved_until)};
				$rec->{'parked_at'} = $now;
				$rec->{'last_seen'} = $now;
				$rec->{'lease_ttl'} = int($rec->{'lease_ttl'} || 1800) || 1800;
				$rec->{'lease_until'} = $now + $rec->{'lease_ttl'};
				$rec->{'updated_at'} = $now;
				eval { agent_team_write_json_atomic($ppath, $rec) };
				push @peasants, { agent => $who } if length $who;
			}
		}
		return {
			members_done => scalar(@$members),
			members_retired => \@retired,
			assignments_closed => $closed,
			claims_released => \@released,
			claims_kept => \@kept,
			peasants_released => \@peasants,
			team_removed => 1,
		};
	});
	return (undef, $info->{'error'})
		if ref $info eq 'HASH' && defined $info->{'error'} && length $info->{'error'};
	return ({
		ok => 1,
		team => $id,
		closed_by => $from,
		team_removed => ($info->{'team_removed'} // 0),
		members_done => ($info->{'members_done'} // 0),
		members_retired => scalar(@{ $info->{'members_retired'} || [] }),
		retired => ($info->{'members_retired'} || []),
		assignments_closed => ($info->{'assignments_closed'} // 0),
		claims_released => ($info->{'claims_released'} || []),
		claims_kept => ($info->{'claims_kept'} || []),
		peasants_released => ($info->{'peasants_released'} || []),
		threads_stopped => \@stopped,
		stop_threads => $stop_threads,
		note => { id => ($note->{'id'} // ''), type => 'shutdown' },
	}, '');
}

1;
