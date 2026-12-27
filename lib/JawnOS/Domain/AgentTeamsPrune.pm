package subs;

# AgentTeamsPrune.pm - TTL/prune for team rosters, team mailbox messages and
# stale delivered ids. Continuation of AgentTeams.pm (both are package subs and
# share the AgentTeams helpers by name).
#
# Rules: an abandoned team roster (no live member: joined/ready/busy/acked/
# replied, and no queued/acked assignment) older than teams_days is removed;
# every claim or team message older than messages_days or past its own
# warranty is removed; a targeted message whose recipients are all dead (no
# live claim or live team member) is removed after dead_grace; a delivered-id
# entry whose message file is gone is removed. Dry run reports the same counts
# without deleting anything.

use strict;
use warnings;

my $TEAM_FILE = qr/^([A-Za-z0-9_.-]+)[.]json$/;
my %LIVE_MEMBER = map { $_ => 1 } qw(joined ready busy acked replied);

sub _prune_agent_match {
	my ($target, $agent) = @_;
	return 0 unless defined $target && !ref $target && defined $agent && !ref $agent;
	my ($t, $a) = ("$target", "$agent");
	$t =~ s/^\s+|\s+$//g;
	$a =~ s/^\s+|\s+$//g;
	return 0 unless length $t && length $a;
	return 1 if $t eq $a;
	my $tb = $t =~ m{^([^/]+)/} ? $1 : $t;
	my $ab = $a =~ m{^([^/]+)/} ? $1 : $a;
	return 0 unless $tb eq $ab;
	return 0 unless $tb =~ m{^mcp:} || $tb eq 'coding-agent';
	return ($t !~ m{/} || $a !~ m{/}) ? 1 : 0;
}

# A claim is live while its worktree exists, it is inside the hard TTL and
# (when it carries a pulse or lease) its pulse is inside the lease. Mirrors
# ClaimPulse.pm's rule without requiring the house boot.
sub _prune_claim_live {
	my ($c, $now, $ttl) = @_;
	return 0 unless ref $c eq 'HASH';
	my $wt = $c->{'worktree'};
	return 0 if defined $wt && length $wt && !-d $wt;
	my $updated = int($c->{'updated'} // $c->{'started'} // 0);
	return 0 if $updated > 0 && ($now - $updated) >= $ttl;
	my $has_lease = exists $c->{'pulse'} || exists $c->{'lease_ttl'};
	if ($has_lease) {
		my $phase = (defined $c->{'phase'} && $c->{'phase'} =~ /^(?:working|landing|blocked|review)$/)
			? $c->{'phase'} : 'working';
		my $lease = (defined $c->{'lease_ttl'} && $c->{'lease_ttl'} =~ /^\d+$/ && $c->{'lease_ttl'} > 0)
			? int($c->{'lease_ttl'}) : ($phase eq 'working' ? 1800 : 3600);
		my $pulse = $c->{'pulse'};
		my $at = (defined $pulse && $pulse =~ /^\d+$/) ? int($pulse) : $updated;
		return 0 if $at > 0 && ($now - $at) >= $lease;
	}
	return 1;
}

# The live recipients on the board: claim ids, tasks and agents, plus the
# members of any team whose status is still live.
sub _prune_live_recipients {
	my ($board, $now, $ttl) = @_;
	my %live = ( ids => {}, tasks => {}, agents => {} );
	if (opendir(my $dh, $board)) {
		my @names = sort grep { /^\d+[.]json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			my $c = agent_team_read_json("$board/$name");
			next unless ref $c eq 'HASH';
			next unless _prune_claim_live($c, $now, $ttl);
			my $cid = (defined $c->{'id'} && !ref $c->{'id'} && length "$c->{'id'}")
				? "$c->{'id'}" : do { (my $n = $name) =~ s/[.]json$//; $n };
			$live{'ids'}{$cid} = 1;
			my $nid = $cid;
			$nid =~ s/^0+(?=\d)//;
			$live{'ids'}{$nid} = 1;
			$live{'tasks'}{"$c->{'task'}"} = 1 if defined $c->{'task'} && !ref $c->{'task'} && length "$c->{'task'}";
			$live{'agents'}{"$c->{'agent'}"} = 1 if defined $c->{'agent'} && !ref $c->{'agent'} && length "$c->{'agent'}";
		}
	}
	my $tdir = "$board/teams";
	if (opendir(my $dh, $tdir)) {
		my @names = sort grep { /^[A-Za-z0-9_.-]+[.]json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			my $r = agent_team_read_json("$tdir/$name");
			next unless ref $r eq 'HASH' && ref $r->{'members'} eq 'HASH';
			for my $who (keys %{ $r->{'members'} }) {
				next unless defined $who && length $who;
				my $m = $r->{'members'}{$who};
				my $st = ref $m eq 'HASH' ? lc($m->{'status'} // 'joined') : 'joined';
				$live{'agents'}{"$who"} = 1 if $LIVE_MEMBER{$st};
			}
		}
	}
	return \%live;
}

# True when a targeted, non-emergency note has no live recipient left and is
# past the dead grace. Broadcasts (all/emergency) and team-owned notes without
# explicit recipients are left to the warranty and age rules.
sub _prune_dead_recipient {
	my ($m, $live, $now, $grace) = @_;
	return 0 unless ref $m eq 'HASH' && ref $live eq 'HASH';
	my $prio = lc($m->{'priority'} // 'normal');
	return 0 if $prio eq 'emergency';
	my $when = int($m->{'time'} || $m->{'created_at'} || 0);
	return 0 if $when <= 0 || ($now - $when) < $grace;
	my @tokens;
	my $add = sub {
		my ($v) = @_;
		return unless defined $v && !ref $v;
		my $tok = "$v";
		$tok =~ s/^\s+|\s+$//g;
		return unless length $tok;
		return if $tok eq 'all' || $tok eq 'leader' || $tok =~ m{^team:};
		push @tokens, $tok;
	};
	if (defined $m->{'to'} && !ref $m->{'to'}) { $add->($_) for split /,/, "$m->{'to'}"; }
	$add->($_) for @{ ref $m->{'to_claims'} eq 'ARRAY' ? $m->{'to_claims'} : [] };
	$add->($_) for @{ ref $m->{'to_agents'} eq 'ARRAY' ? $m->{'to_agents'} : [] };
	return 0 if !@tokens && defined $m->{'team_id'} && length "$m->{'team_id'}";
	return 0 unless @tokens;
	for my $tok (@tokens) {
		$tok =~ s/^#//;
		if ($tok =~ /^\d+$/) {
			my $pad = sprintf('%08d', $tok);
			return 0 if $live->{'ids'}{$tok} || $live->{'ids'}{$pad};
		}
		return 0 if $live->{'tasks'}{$tok};
		for my $a (keys %{ $live->{'agents'} || {} }) {
			return 0 if _prune_agent_match($tok, $a);
		}
	}
	return 1;
}

sub agent_team_prune {
	my ($common, %o) = @_;
	return (undef, 'common dir required')
		unless defined $common && !ref $common && length $common;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $m_days = (defined $o{'messages_days'} && !ref $o{'messages_days'} && "$o{'messages_days'}" =~ /^\d+$/)
		? int($o{'messages_days'}) : 14;
	my $t_days = (defined $o{'teams_days'} && !ref $o{'teams_days'} && "$o{'teams_days'}" =~ /^\d+$/)
		? int($o{'teams_days'}) : 30;
	my $dead_grace = (defined $o{'dead_grace'} && !ref $o{'dead_grace'} && "$o{'dead_grace'}" =~ /^\d+$/)
		? int($o{'dead_grace'}) : 3600;
	my $claim_ttl = (defined $o{'claim_ttl'} && !ref $o{'claim_ttl'} && "$o{'claim_ttl'}" =~ /^\d+$/)
		? int($o{'claim_ttl'}) : 12 * 3600;
	my $f_days = (defined $o{'feedback_days'} && !ref $o{'feedback_days'} && "$o{'feedback_days'}" =~ /^\d+$/)
		? int($o{'feedback_days'}) : 90;
	my $dry = $o{'dry_run'} ? 1 : 0;
	my $m_cut = $now - $m_days * 86400;
	my $t_cut = $now - $t_days * 86400;
	my $f_cut = $now - $f_days * 86400;
	my $board = agent_team_board_dir($common);
	my $tdir = agent_team_teams_dir($common);
	my $mdir = agent_team_messages_dir($common);
	my $ddir = "$board/delivered";
	my $info = agent_team_with_lock($common, sub {
		my (@teams, @msgs, @del, @feedback);
		my $del_removed = 0;
		my $live = _prune_live_recipients($board, $now, $claim_ttl);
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
		# 2. messages past their warranty, older than messages_days, or with no
		#    live recipient; keep the ids that remain for the delivered check.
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
				my $when = int($m->{'time'} || $m->{'created_at'} || 0);
				my $warranty = (defined $m->{'warranty'} && !ref $m->{'warranty'} && "$m->{'warranty'}" =~ /^\d+$/)
					? int($m->{'warranty'}) : 0;
				my $expired = ($warranty > 0 && $warranty < $now) ? 1 : 0;
				my $aged = ($when > 0 && $when < $m_cut) ? 1 : 0;
				my $dead = (!$expired && !$aged) ? _prune_dead_recipient($m, $live, $now, $dead_grace) : 0;
				if ($expired || $aged || $dead) {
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
		my $fdir = "$board/team-feedback";
		if (opendir(my $dh, $fdir)) {
			my @names = sort grep { /^\d+[.]json$/ } readdir($dh);
			closedir $dh;
			for my $name (@names) {
				my $row = agent_team_read_json("$fdir/$name");
				next unless ref $row eq 'HASH';
				my $when = int($row->{'created_at'} || $row->{'updated_at'} || 0);
				next unless $when > 0 && $when < $f_cut;
				my $fid = (defined $row->{'id'} && !ref $row->{'id'} && length "$row->{'id'}")
					? "$row->{'id'}" : do { (my $n = $name) =~ s/[.]json$//; $n };
				push @feedback, $fid;
				unlink "$fdir/$name" unless $dry;
			}
		}
		return {
			teams => [ sort @teams ],
			messages => [ sort @msgs ],
			delivered => \@del,
			delivered_removed => $del_removed,
			feedback => [ sort @feedback ],
		};
	});
	my $ans = {
		ok => 1,
		dry_run => $dry,
		now => $now,
		messages_days => $m_days,
		teams_days => $t_days,
		feedback_days => $f_days,
		teams_removed => scalar(@{ $info->{'teams'} || [] }),
		messages_removed => scalar(@{ $info->{'messages'} || [] }),
		delivered_removed => ($info->{'delivered_removed'} // 0),
		feedback_removed => scalar(@{ $info->{'feedback'} || [] }),
		teams => ($info->{'teams'} || []),
		messages => ($info->{'messages'} || []),
		delivered => ($info->{'delivered'} || []),
		feedback => ($info->{'feedback'} || []),
	};
	return ($ans, '');
}

1;
