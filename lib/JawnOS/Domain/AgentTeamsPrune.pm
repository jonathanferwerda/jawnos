package subs;

# AgentTeamsPrune.pm - TTL/prune for team rosters, team mailbox messages and
# stale delivered ids. Continuation of AgentTeams.pm (both are package subs and
# share the AgentTeams helpers by name).
#
# Rules: an abandoned team roster (no live member: joined/ready/busy/acked/
# replied, and no queued/acked assignment) older than teams_days is removed;
# team messages (records carrying a team_id) older than messages_days are
# removed; a delivered-id entry whose message file is gone is removed. Dry run
# reports the same counts without deleting anything.

use strict;
use warnings;

my $TEAM_FILE = qr/^([A-Za-z0-9_.-]+)[.]json$/;
my %LIVE_MEMBER = map { $_ => 1 } qw(joined ready busy acked replied);

sub agent_team_prune {
	my ($common, %o) = @_;
	return (undef, 'common dir required')
		unless defined $common && !ref $common && length $common;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $m_days = (defined $o{'messages_days'} && !ref $o{'messages_days'} && "$o{'messages_days'}" =~ /^\d+$/)
		? int($o{'messages_days'}) : 14;
	my $t_days = (defined $o{'teams_days'} && !ref $o{'teams_days'} && "$o{'teams_days'}" =~ /^\d+$/)
		? int($o{'teams_days'}) : 30;
	my $dry = $o{'dry_run'} ? 1 : 0;
	my $m_cut = $now - $m_days * 86400;
	my $t_cut = $now - $t_days * 86400;
	my $board = agent_team_board_dir($common);
	my $tdir = agent_team_teams_dir($common);
	my $mdir = agent_team_messages_dir($common);
	my $ddir = "$board/delivered";
	my $info = agent_team_with_lock($common, sub {
		my (@teams, @msgs, @del);
		my $del_removed = 0;
		# 1. old abandoned team rosters
		if (opendir(my $dh, $tdir)) {
			my @names = sort grep { /$TEAM_FILE/ } readdir($dh);
			closedir $dh;
			for my $name (@names) {
				my ($id) = $name =~ $TEAM_FILE;
				next unless defined $id && length $id;
				my $r = agent_team_read_json("$tdir/$name");
				next unless ref $r eq 'HASH';
				my $upd = int($r->{'updated_at'} || $r->{'created_at'} || 0);
				next if $upd && $upd > $t_cut;
				my $mem = (ref $r->{'members'} eq 'HASH') ? $r->{'members'} : {};
				my $live = 0;
				for my $who (keys %$mem) {
					my $m = $mem->{$who};
					next unless ref $m eq 'HASH';
					my $st = lc($m->{'status'} // 'joined');
					if ($LIVE_MEMBER{$st}) { $live = 1; last; }
				}
				next if $live;
				my $as = (ref $r->{'assignments'} eq 'HASH') ? $r->{'assignments'} : {};
				my $active = 0;
				for my $corr (keys %$as) {
					my $a = $as->{$corr};
					next unless ref $a eq 'HASH';
					my $st = lc($a->{'state'} // 'queued');
					if ($st eq 'queued' || $st eq 'acked') { $active = 1; last; }
				}
				next if $active;
				push @teams, $id;
				unlink "$tdir/$name" unless $dry;
			}
		}
		# 2. old team messages (records that carry a team_id); keep the ids that
		#    remain after this prune for the delivered check below.
		my (%all_msg_ids, %remaining);
		if (opendir(my $dh, $mdir)) {
			my @names = sort grep { /^(\d+)[.]json$/ } readdir($dh);
			closedir $dh;
			for my $name (@names) {
				my ($mid) = $name =~ /^(\d+)[.]json$/;
				next unless defined $mid;
				$all_msg_ids{$mid} = 1;
				my $m = agent_team_read_json("$mdir/$name");
				next unless ref $m eq 'HASH';
				my $tid = (defined $m->{'team_id'} && !ref $m->{'team_id'}) ? "$m->{'team_id'}" : '';
				my $when = int($m->{'time'} || $m->{'created_at'} || 0);
				if (length $tid && $when > 0 && $when < $m_cut) {
					push @msgs, $mid;
					unlink "$mdir/$name" unless $dry;
				}
				else {
					$remaining{$mid} = 1;
				}
			}
		}
		# 3. delivered ids whose message file is gone (or is pruned above)
		if (opendir(my $dh, $ddir)) {
			my @names = sort grep { /[.]json$/ } readdir($dh);
			closedir $dh;
			for my $name (@names) {
				my $path = "$ddir/$name";
				my $ids = agent_team_read_json($path);
				next unless ref $ids eq 'HASH';
				my (%keep, @remove);
				for my $id (keys %$ids) {
					next unless defined $id && $id =~ /^\d+$/;
					if ($all_msg_ids{$id} && $remaining{$id}) { $keep{$id} = 1; }
					else { push @remove, $id; }
				}
				next unless @remove;
				$del_removed += scalar(@remove);
				push @del, { file => $name, ids => [ sort @remove ] };
				next if $dry;
				if (%keep) {
					agent_team_write_json_atomic($path, { map { ($_ => 1) } sort keys %keep });
				}
				else {
					unlink $path;
				}
			}
		}
		return {
			teams => [ sort @teams ],
			messages => [ sort @msgs ],
			delivered => \@del,
			delivered_removed => $del_removed,
		};
	});
	my $ans = {
		ok => 1,
		dry_run => $dry,
		now => $now,
		messages_days => $m_days,
		teams_days => $t_days,
		teams_removed => scalar(@{ $info->{'teams'} || [] }),
		messages_removed => scalar(@{ $info->{'messages'} || [] }),
		delivered_removed => ($info->{'delivered_removed'} // 0),
		teams => ($info->{'teams'} || []),
		messages => ($info->{'messages'} || []),
		delivered => ($info->{'delivered'} || []),
	};
	return ($ans, '');
}

1;
