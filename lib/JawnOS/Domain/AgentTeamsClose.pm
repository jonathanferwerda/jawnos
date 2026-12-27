package subs;

# AgentTeamsClose.pm - closing a team: one advisory shutdown note, every member
# marked done, queued/acked assignments terminated without a requeue, and each
# member's active claim released on the shared claim board. Continuation of
# AgentTeams.pm (both are package subs and share the AgentTeams helpers by name).
#
# Threads are not killed: the shutdown note is advisory per docs/agent-teams.md
# (Communication vs control). The claims and teams share agent-claims/.lock, so
# the claim release runs inside the same board lock as the roster update.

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
		my %member_set;
		my $mem = (ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
		for my $who (sort keys %$mem) {
			my $m = $mem->{$who};
			next unless ref $m eq 'HASH';
			$m->{'status'} = 'done';
			$m->{'last_seen'} = $now;
			my $agent = (defined $m->{'agent'} && !ref $m->{'agent'} && length $m->{'agent'}) ? "$m->{'agent'}" : $who;
			$member_set{$agent} = 1;
			$member_set{$who} = 1;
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
		agent_team_save($common, $roster);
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
		return { members_done => scalar(keys %$mem), assignments_closed => $closed, claims_released => \@released };
	});
	return (undef, $info->{'error'})
		if ref $info eq 'HASH' && defined $info->{'error'} && length $info->{'error'};
	return ({
		ok => 1,
		team => $id,
		closed_by => $from,
		members_done => ($info->{'members_done'} // 0),
		assignments_closed => ($info->{'assignments_closed'} // 0),
		claims_released => ($info->{'claims_released'} || []),
		note => { id => ($note->{'id'} // ''), type => 'shutdown' },
	}, '');
}

1;
