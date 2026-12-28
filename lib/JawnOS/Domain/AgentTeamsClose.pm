package subs;

# AgentTeamsClose.pm - closing a team: one advisory shutdown note, every member
# retired and every queued/acked assignment terminated without a requeue, each
# member's active claim released on the shared claim board, any peasant tied to
# the team returned to the idle pool, and the team roster removed so the team
# no longer remains on the board. Continuation of AgentTeams.pm (both are
# package subs and share the AgentTeams helpers by name).
#
# Threads are not killed: the shutdown note is advisory per docs/agent-teams.md
# (Communication vs control). The claims and teams share agent-claims/.lock, so
# the claim release runs inside the same board lock as the roster removal.

use strict;
use warnings;

sub agent_team_close {
	my ($common, $id, %o) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return (undef, 'team id required') unless length $id;
	my ($pre, $lerr) = agent_team_load($common, $id);
	return (undef, $lerr) if $lerr;
	my $from = (defined $o{'from'} && !ref $o{'from'} && length $o{'from'}) ? "$o{'from'}" : ($pre->{'leader'} // '');
	$from =~ s/^\s+|\s+$//g if defined $from;
	return (undef, 'from required') unless defined $from && length $from;
	my $text = (defined $o{'text'} && !ref $o{'text'} && length $o{'text'}) ? "$o{'text'}" : 'team closed';
	my $feedback_nudge = "Record any team-system feedback: agent_teams.pl feedback add --id $id --from <agent> --text \"...\".";
	$text .= " $feedback_nudge" unless index($text, 'agent_teams.pl feedback') >= 0;
	# The advisory shutdown note goes to the other members (or all of them when
	# the closer is not a member, such as the board). No threads are stopped.
	my ($note, $serr) = agent_team_send($common, $id, $from, 'all', $text, type => 'shutdown', priority => 'high');
	return (undef, $serr) if $serr;
	my $now = time();
	my $board = agent_team_board_dir($common);
	my $info = agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return { error => ($err || "no team $id") } if $err || !$roster;
		my $tpath = agent_team_teams_dir($common) . "/$id.json";
		return { error => "could not remove team $id" } unless unlink $tpath;
		my %member_set;
		my @retired;
		my $mem = (ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
		for my $who (sort keys %$mem) {
			my $m = $mem->{$who};
			next unless ref $m eq 'HASH';
			$m->{'status'} = 'done';
			$m->{'last_seen'} = $now;
			my $agent = (defined $m->{'agent'} && !ref $m->{'agent'} && length $m->{'agent'}) ? "$m->{'agent'}" : $who;
			$member_set{$agent} = 1;
			$member_set{$who} = 1;
			push @retired, {
				agent => $agent,
				role  => ($m->{'role'} // 'worker'),
				thread => $m->{'thread'},
				host   => $m->{'host'},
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
		# Release each member's active claim (exact agent or a scoped member/...
		# identity); other agents' claims in the same board are left alone.
		my @released;
		if (opendir(my $dh, $board)) {
			my @names = sort grep { /^\d+[.]json$/ } readdir($dh);
			closedir $dh;
			for my $name (@names) {
				my $path = "$board/$name";
				my $rec = agent_team_read_json($path);
				next unless ref $rec eq 'HASH';
				my $agent = (defined $rec->{'agent'} && !ref $rec->{'agent'}) ? "$rec->{'agent'}" : '';
				next unless length $agent;
				my $hit = $member_set{$agent} ? 1 : 0;
				if (!$hit) {
					for my $m (keys %member_set) {
						next unless length $m;
						if (index($agent, "$m/") == 0) { $hit = 1; last; }
					}
				}
				next unless $hit;
				my $claim_id = (defined $rec->{'id'} && !ref $rec->{'id'} && length $rec->{'id'})
					? "$rec->{'id'}" : ($name =~ s/[.]json$//r);
				if (unlink $path) {
					push @released, {
						id => $claim_id,
						agent => $agent,
						task => (defined $rec->{'task'} && !ref $rec->{'task'}) ? "$rec->{'task'}" : '',
					};
				}
			}
		}
		# Any idle-pool record tied to this team returns to the pool idle so no
		# busy peasant points at a closed team.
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
			members_done => scalar(keys %$mem),
			members_retired => \@retired,
			assignments_closed => $closed,
			claims_released => \@released,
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
		peasants_released => ($info->{'peasants_released'} || []),
		note => { id => ($note->{'id'} // ''), type => 'shutdown' },
	}, '');
}

1;
