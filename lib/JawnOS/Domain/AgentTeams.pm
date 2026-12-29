#!/usr/bin/perl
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

my %TYPES = map { $_ => 1 } qw(join assign ack result ready error heartbeat shutdown note reply);
my %STATUSES = map { $_ => 1 } qw(joined ready busy acked replied affirmed dismissed done lost standby);
my %ROLES = map { $_ => 1 } qw(leader worker);
my %REPLY_STATUS = map { $_ => 1 } qw(ack affirm dismiss);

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

# The warranty stamped on a new team message, in seconds from its write time.
# ClaimMessages.pm owns the default; this local copy keeps AgentTeams.pm usable
# on its own (scripts/agent_teams.pl requires it without the house boot).
sub agent_team_message_warranty {
	my ($time, $given) = @_;
	my $sec;
	if (defined $given && !ref $given && "$given" =~ /^-?\d+$/) { $sec = int($given); }
	else {
		my $env = $ENV{'JAWNOS_CLAIM_MESSAGE_WARRANTY'};
		$sec = (defined $env && $env =~ /^-?\d+$/) ? int($env) : 14 * 86400;
	}
	return 0 if $sec <= 0;
	return int($time) + $sec;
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

# Stat-keyed decode cache for repeated scans (the 1s team-wait mailbox
# poll): a file is opened/decoded once per (mtime,size) signature per
# process. Local copy of ClaimMessages' claim_message_read_cached — this
# module stays standalone for the agent_teams.pl CLI, which loads no
# ClaimMessages. Returns the cached hash; callers must not mutate it
# (copy first if they need to annotate).
my %AGENT_TEAM_READ_CACHE;
sub agent_team_read_cached {
	my ($path) = @_;
	return undef unless defined $path && !ref $path && length $path;
	my @st = stat($path);
	return undef unless @st;
	my $sig = "$st[9]:$st[7]";
	my $ent = $AGENT_TEAM_READ_CACHE{$path};
	return $ent->[1] if $ent && $ent->[0] eq $sig;
	my $d = agent_team_read_json($path);
	%AGENT_TEAM_READ_CACHE = () if keys %AGENT_TEAM_READ_CACHE >= 4096;
	$AGENT_TEAM_READ_CACHE{$path} = [$sig, $d];
	return $d;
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

sub agent_team_pad_id {
	my ($id) = @_;
	$id = '' unless defined $id;
	return sprintf('%08d', $id) if $id =~ /^\d+$/;
	return $id;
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
	for my $a (sort keys %{ $roster->{'members'} }) {
		my $m = $roster->{'members'}{$a};
		next unless ref $m eq 'HASH';
		next if defined $m->{'name'} && !ref $m->{'name'} && length "$m->{'name'}";
		my $n = eval { &subs::agent_name_for($common, $a) } // '';
		$m->{'name'} = $n if defined $n && length $n;
	}
	return ($roster, '');
}

# The worker's human-readable name (AgentNames.pm): an explicit name is
# registered for the agent, otherwise its existing name is used.
sub _team_name_for {
	my ($common, $agent, $want) = @_;
	if (defined $want && !ref $want && length "$want") {
		my ($rec, $err) = &subs::agent_name_set($common, $agent, "$want", no_park => 1);
		return ('', $err) if $err;
		return ($rec->{'name'}, '');
	}
	my $name = eval { &subs::agent_name_for($common, $agent) } // '';
	return (defined $name ? $name : '', '');
}

# Resolve one address token to an agent id: an exact roster member, then a
# roster member's human name (case-insensitive), then the name registry. Returns
# '' when the token matches nobody on the roster or registry.
sub _team_resolve_token {
	my ($common, $roster, $token) = @_;
	return '' unless defined $token && !ref $token && length "$token";
	my $members = (ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
	return "$token" if $members->{"$token"};
	my $key = eval { &subs::agent_name_key("$token") } // '';
	return '' unless length $key;
	for my $a (sort keys %$members) {
		my $m = $members->{$a};
		next unless ref $m eq 'HASH';
		my $mn = $m->{'name'} // '';
		my $mk = length $mn ? (eval { &subs::agent_name_key($mn) } // lc $mn) : '';
		return $a if length $mk && $mk eq $key;
	}
	my $resolved = eval { &subs::agent_name_resolve($common, "$token") } // '';
	return $resolved if defined $resolved && length $resolved;
	return '';
}

sub agent_team_save {
	my ($common, $roster) = @_;
	$roster->{'updated_at'} = time();
	my $path = agent_team_teams_dir($common) . "/$roster->{'id'}.json";
	return agent_team_write_json_atomic($path, $roster);
}

sub agent_team_create {
	my ($common, %a) = @_;
	my $leader = (defined $a{'leader'} && !ref $a{'leader'}) ? "$a{'leader'}" : '';
	$leader = (defined $a{'agent'} && !ref $a{'agent'}) ? "$a{'agent'}" : '' unless length $leader;
	$leader =~ s/^\s+|\s+$//g;
	# A team may be created with no leader (a leaderless board lane); an agent
	# takes the lead later with agent_team_set_leader / the team leader verb.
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
		my $lead_name = '';
		$lead_name = eval { &subs::agent_name_for($common, $leader) } // '' if length $leader;
		my $members = {};
		if (length $leader) {
			$members->{$leader} = {
				agent => $leader, role => 'leader', status => 'joined',
				thread => $a{'thread'} // undef, host => $a{'host'} // undef,
				(defined $lead_name && length $lead_name ? (name => $lead_name) : ()),
				last_seen => $now,
			};
		}
		my $roster = {
			id         => $id,
			leader     => $leader,
			root_job   => $a{'root_job'} // $a{'job'} // undef,
			task       => $a{'task'} // undef,
			created_by => $a{'agent'} // $leader,
			created_at => $now,
			updated_at => $now,
			epoch      => 1,
			members    => $members,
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
		my ($mname, $nerr) = _team_name_for($common, $agent, $a{'name'});
		return (undef, $nerr) if $nerr;
		if (my $m = $roster->{'members'}{$agent}) {
			$m->{'role'}   = $role if $a{'set_role'};
			$m->{'status'} = $a{'status'} if defined $a{'status'} && $STATUSES{$a{'status'}};
			$m->{'thread'} = $a{'thread'} if exists $a{'thread'};
			$m->{'host'}   = $a{'host'} if exists $a{'host'};
			$m->{'name'}   = $mname if defined $mname && length $mname;
			for my $k (qw(character model model_reason model_source work_profile)) {
				$m->{$k} = $a{$k} if exists $a{$k};
			}
			$m->{'last_seen'} = $now;
		} else {
			$roster->{'members'}{$agent} = {
				agent => $agent, role => $role,
				status => (defined $a{'status'} && $STATUSES{$a{'status'}}) ? $a{'status'} : 'joined',
				thread => $a{'thread'} // undef, host => $a{'host'} // undef,
				(defined $mname && length $mname ? (name => $mname) : ()),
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
	my $wm = (ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH' && ref $roster->{'members'}{$worker} eq 'HASH')
		? ($roster->{'members'}{$worker}{'name'} // '') : '';
	my $wdisp = (defined $wm && !ref $wm && length "$wm") ? "$wm ($worker)" : $worker;
	my @where;
	push @where, 'thread ' . $o{'thread'} if defined $o{'thread'} && length $o{'thread'};
	push @where, 'host ' . $o{'host'} if defined $o{'host'} && length $o{'host'};
	my $where = @where ? ' (' . join(', ', @where) . ')' : '';
	return "team $id: worker $wdisp joined$where. You are the leader ($lead) of team $id$job. "
		. "Delegate a disjoint slice: agent_teams.pl send --id $id --from $lead --to team:$id/$worker --type assign --corr <corr> --text \"...\"; "
		. "collect ack/result with: agent_teams.pl wait --id $id --agent $lead; "
		. "heartbeat and lease/reap recover a lost worker. Addresses: leader, all, team:$id, team:$id/<agent>. "
		. "When the team finishes, leave recommendations for the team system: agent_teams.pl feedback add --id $id --from <agent> --text \"...\".";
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
		my ($mname, $nerr) = _team_name_for($common, $agent, $a{'name'});
		return (undef, $nerr, 0) if $nerr;
		if (my $m = $r->{'members'}{$agent}) {
			$m->{'thread'} = $a{'thread'} if exists $a{'thread'};
			$m->{'host'}   = $a{'host'}   if exists $a{'host'};
			$m->{'status'} = $a{'status'} if defined $a{'status'} && $STATUSES{$a{'status'}};
			$m->{'name'}   = $mname if defined $mname && length $mname;
			$m->{'last_seen'} = $now;
		} else {
			$r->{'members'}{$agent} = {
				agent => $agent, role => $role,
				status => (defined $a{'status'} && $STATUSES{$a{'status'}}) ? $a{'status'} : 'joined',
				thread => $a{'thread'} // undef, host => $a{'host'} // undef,
				(defined $mname && length $mname ? (name => $mname) : ()),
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
	# An explicit join ("join team db") picks up the first queued job waiting on
	# the team as an assignment to this agent. Automatic peasantry roadmap joins
	# go through agent_peasant_take, not here, and only join the roster because
	# the worker is already on its own job.
	my ($pickup, $pickup_err) = ({ ok => 1, picked => 0 }, '');
	my $assign_lib = __FILE__;
	$assign_lib =~ s{[^/]+$}{AgentTeamsAssign.pm};
	require $assign_lib if !defined &agent_team_pickup_job && -f $assign_lib;
	if (defined &agent_team_pickup_job) {
		($pickup, $pickup_err) = eval { agent_team_pickup_job($common, $id, $agent,
			(defined $a{'from'} && !ref $a{'from'} && length "$a{'from'}" ? (from => "$a{'from'}") : ())) };
		$pickup_err = "$@" if $@ && !length($pickup_err // '');
		$pickup = { ok => 1, picked => 0 } unless ref $pickup eq 'HASH';
	}
	my ($fresh) = eval { agent_team_load($common, $id) };
	$roster = $fresh if ref $fresh eq 'HASH';
	my %ans = (
		team     => $roster,
		member   => $agent,
		added    => ($added ? 1 : 0),
		already  => ($added ? 0 : 1),
		notified => $note,
		notice   => $notice,
		picked   => ($pickup->{'picked'} ? 1 : 0),
	);
	if ($pickup->{'picked'}) {
		$ans{'job'} = $pickup->{'job'} // '';
		$ans{'corr'} = $pickup->{'corr'} // '';
		$ans{'correlation_id'} = $pickup->{'correlation_id'} // ($pickup->{'corr'} // '');
		$ans{'assignment'} = $pickup->{'assignment'} if ref $pickup->{'assignment'} eq 'HASH';
	}
	elsif (length($pickup_err // '') || length($pickup->{'error'} // '')) {
		$ans{'pickup_error'} = length($pickup_err // '') ? $pickup_err : $pickup->{'error'};
	}
	return (\%ans, '');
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
			$roster->{'leader'} = '';
			my @rest = sort keys %{ $roster->{'members'} };
			$notice = @rest ? 'leader seat dropped' : 'team has no members or leader';
		}
		agent_team_save($common, $roster);
		return ($roster, $notice);
	});
}

# A roster member seen longer ago than this is retired from its team. The
# Teams board and the lifecycle sweep use one hour so a closed or crashed
# agent thread stops showing as a running member.
sub agent_team_stale_secs { return 3600; }

# Retire roster members whose last_seen is older than max_age (default one
# hour) from the team (and from one team when id is given). A retired member
# is removed from the roster; when the leader itself goes stale the leader seat
# drops (leader clears) like any other membership rather than being handed to
# another member. Returns (\@retired, '') where each row is
# { team, agent, role, last_seen }.
sub agent_team_retire_stale {
	my ($common, %o) = @_;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/)
		? int($o{'now'}) : time();
	my $max_age = (defined $o{'max_age'} && !ref $o{'max_age'} && "$o{'max_age'}" =~ /^\d+$/)
		? int($o{'max_age'})
		: (defined $o{'stale_secs'} && !ref $o{'stale_secs'} && "$o{'stale_secs'}" =~ /^\d+$/)
			? int($o{'stale_secs'}) : agent_team_stale_secs();
	return agent_team_with_lock($common, sub {
		my $tdir = agent_team_teams_dir($common);
		my @ids;
		if (defined $o{'id'} && !ref $o{'id'} && length "$o{'id'}") {
			my $one = "$o{'id'}";
			return ([], "invalid team id $one") unless agent_team_valid_id($one);
			@ids = ($one);
		}
		else {
			opendir(my $dh, $tdir) or return ([], '');
			@ids = sort map { /^([A-Za-z0-9_.-]+)[.]json$/ ? $1 : () } readdir($dh);
			closedir $dh;
		}
		my @retired;
		for my $tid (@ids) {
			my $roster = agent_team_read_json("$tdir/$tid.json");
			next unless ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH';
			my @gone;
			for my $who (sort keys %{ $roster->{'members'} }) {
				my $m = $roster->{'members'}{$who};
				next unless ref $m eq 'HASH';
				my $seen = $m->{'last_seen'};
				next unless defined $seen && !ref $seen && "$seen" =~ /^\d+(?:[.]\d+)?$/;
				next unless ($now - int($seen)) > $max_age;
				push @gone, $who;
			}
			next unless @gone;
			for my $who (@gone) {
				my $m = $roster->{'members'}{$who};
				push @retired, {
					team => $tid,
					agent => $who,
					role => (ref $m eq 'HASH' ? ($m->{'role'} // 'worker') : 'worker'),
					last_seen => (ref $m eq 'HASH' ? int($m->{'last_seen'} || 0) : 0),
				};
				delete $roster->{'members'}{$who};
			}
			my $lead = $roster->{'leader'} // '';
			if (length $lead && !$roster->{'members'}{$lead}) {
				$roster->{'leader'} = '';
			}
			agent_team_save($common, $roster);
		}
		return (\@retired, '');
	});
}

sub agent_team_set_leader {
	my ($common, $id, $agent, %a) = @_;
	$agent = (defined $agent && !ref $agent) ? "$agent" : '';
	$agent =~ s/^\s+|\s+$//g;
	return (undef, 'agent required') unless length $agent;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my $now = time();
		my $m = $roster->{'members'}{$agent};
		unless (ref $m eq 'HASH') {
			my $name = eval { &subs::agent_name_for($common, $agent) } // '';
			$m = {
				agent => $agent, role => 'leader', status => 'joined',
				thread => $a{'thread'} // undef, host => $a{'host'} // undef,
				(defined $name && length $name ? (name => $name) : ()),
				last_seen => $now,
			};
			$roster->{'members'}{$agent} = $m;
		}
		my $old = $roster->{'leader'};
		if (defined $old && length $old && $old ne $agent && ref $roster->{'members'}{$old} eq 'HASH') {
			$roster->{'members'}{$old}{'role'} = 'worker';
		}
		$roster->{'leader'} = $agent;
		$m->{'role'} = 'leader';
		$m->{'last_seen'} = $now;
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

# Agents on a roster that are in standby: a member whose status is 'standby'
# (team status --id T --member A --status standby, set when a leader finishes
# its turn waiting for team mail). Returns { agent => [ { team, role }, ... ] };
# an unreadable roster is skipped, never thrown.
sub agent_team_standby_agents {
	my ($common) = @_;
	my %out;
	my $teams = eval { agent_team_list($common) };
	$teams = [] unless ref $teams eq 'ARRAY';
	for my $t (@$teams) {
		next unless ref $t eq 'HASH';
		my $id = $t->{'id'} // '';
		next unless length $id;
		my ($r) = eval { agent_team_load($common, $id) };
		next unless ref $r eq 'HASH' && ref $r->{'members'} eq 'HASH';
		for my $a (sort keys %{ $r->{'members'} }) {
			my $m = $r->{'members'}{$a};
			next unless ref $m eq 'HASH';
			next unless lc($m->{'status'} // '') eq 'standby';
			push @{ $out{$a} }, { team => $id, role => ($m->{'role'} // 'worker') };
		}
	}
	return \%out;
}

# End an agent's standby: every roster member for the agent that is in standby
# goes back to 'joined' (the wake tick started its run). Returns how many
# rosters changed.
sub agent_team_standby_clear {
	my ($common, $agent) = @_;
	return 0 unless defined $agent && length $agent;
	my $on = agent_team_standby_agents($common);
	my $rows = ref $on eq 'HASH' ? ($on->{$agent} || []) : [];
	my $n = 0;
	for my $row (@$rows) {
		next unless ref $row eq 'HASH' && length($row->{'team'} // '');
		my ($r) = eval { agent_team_set_member_status($common, $row->{'team'}, $agent, 'joined') };
		$n++ if $r;
	}
	return $n;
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

# A reply status (ack/affirm/dismiss) with the word forms a person or agent
# may type normalised to the three canonical values; '' when not a status.
sub agent_team_reply_status {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	my $s = lc "$v";
	$s =~ s/^\s+|\s+$//g;
	return 'ack' if $s eq 'ack' || $s eq 'acknowledge' || $s eq 'acknowledged';
	return 'affirm' if $s eq 'affirm' || $s eq 'affirmed' || $s eq 'accept' || $s eq 'accepted' || $s eq 'approve' || $s eq 'approved' || $s eq 'yes';
	return 'dismiss' if $s eq 'dismiss' || $s eq 'dismissed' || $s eq 'decline' || $s eq 'declined' || $s eq 'reject' || $s eq 'rejected' || $s eq 'no';
	return '';
}

# Every recipient of a team message except the replying agent, resolved from
# the stored to_agents and the sender, for a reply-all.
sub agent_team_reply_recipients {
	my ($parent, $self) = @_;
	return [] unless ref $parent eq 'HASH';
	my @out;
	my %seen;
	my $push = sub {
		my ($a) = @_;
		return unless defined $a && !ref $a && length "$a";
		my $v = "$a";
		$v =~ s/^\s+|\s+$//g;
		return unless length $v;
		return if $v eq 'all' || $v eq 'leader' || $v =~ m{^team:};
		return if defined $self && length $self && $v eq $self;
		return if $seen{$v}++;
		push @out, $v;
	};
	$push->($parent->{'from'});
	for my $a (@{ ref $parent->{'to_agents'} eq 'ARRAY' ? $parent->{'to_agents'} : [] }) { $push->($a); }
	return \@out;
}

sub agent_team_recipients {
	my ($parsed, $roster, $sender, $common) = @_;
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
			if (defined $a && $a eq 'leader') {
				@agents = ($roster->{'leader'}) if defined $roster->{'leader'} && length $roster->{'leader'};
			}
			else {
				my $resolved = _team_resolve_token($common, $roster, $a);
				$resolved = $a if (!defined $resolved || !length $resolved) && defined $a;
				@agents = ($resolved) if defined $resolved && length $resolved && $roster->{'members'}{$resolved};
			}
		}
	} elsif ($kind eq 'leader') {
		if ($roster && defined $roster->{'leader'} && length $roster->{'leader'}) {
			@agents = ($roster->{'leader'});
		}
	} else {
		my $a = $parsed->{'agent'};
		if (defined $a && length $a) {
			my $resolved = _team_resolve_token($common, $roster, $a);
			$resolved = $a unless defined $resolved && length $resolved;
			@agents = ($resolved) if length $resolved;
		}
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
	} elsif ($type eq 'reply') {
		return (0, 'reply requires reply_to') unless defined $m->{'reply_to'} && length $m->{'reply_to'};
	}
	return (1, '');
}

# assignment state machine: queued -> acked -> replied; error from any active.
# affrm/dismiss come from a reply status and are terminal (never reaped).
sub agent_team_assignment_transition {
	my ($state, $event) = @_;
	$state = 'queued' unless defined $state && length $state;
	my %next = (
		queued   => { ack => 'acked', result => 'replied', error => 'error', assign => 'queued', affirm => 'affirmed', dismiss => 'dismissed' },
		acked    => { result => 'replied', error => 'error', ack => 'acked', affirm => 'affirmed', dismiss => 'dismissed' },
		replied  => { result => 'replied', ack => 'replied', affirm => 'affirmed', dismiss => 'dismissed' },
		affirmed => { result => 'affirmed', ack => 'affirmed', affirm => 'affirmed', dismiss => 'affirmed' },
		dismissed => { result => 'dismissed', ack => 'dismissed', affirm => 'dismissed', dismiss => 'dismissed' },
		error   => { result => 'error', ack => 'error', error => 'error', affirm => 'error', dismiss => 'error' },
	);
	my $row = $next{$state} or return undef;
	return $row->{$event};
}

# Best-effort real time push for a team message: the same agent_message frame
# the claim board sends, so an open Claims pane and any listener see the note
# without waiting for the 3 s poll. Silent when no websocket worker is present.
sub agent_team_push_message {
	my ($common, $m) = @_; 
	return 0 unless ref $m eq 'HASH';
	my $mod = __FILE__;
	$mod =~ s{[^/]+$}{ClaimMessages.pm};
	return 0 unless -f $mod;
	unless (defined &subs::claim_message_push) {
		my $ok = eval { require $mod; 1 };
		return 0 unless $ok;
	}
	my $frame = {
		agent_message => {
			id => ($m->{'id'} // ''),
			team_id => ($m->{'team_id'} // ''),
			from => ($m->{'from'} // ''),
			to => ($m->{'to'} // ''),
			type => ($m->{'type'} // ''),
			priority => ($m->{'priority'} // 'normal'),
			status => ($m->{'status'} // ''),
			reply_to => ($m->{'reply_to'} // ''),
			text => substr(($m->{'text'} // ''), 0, 160),
			time => ($m->{'time'} // time()),
		},
		agent_claims => 'changed',
	};
	my $ok = eval { &subs::claim_message_push($common, '', $frame) ? 1 : 0 };
	return $ok ? 1 : 0;
}

sub agent_team_send {
	my ($common, $id, $from, $to, $text, %o) = @_;
	return (undef, 'from required') unless defined $from && length $from;
	return (undef, 'text required') unless defined $text && length $text;	my $type = $o{'type'} // 'note';
	if (defined $o{'type'} && length $o{'type'} && !$TYPES{$type}) {
		return (undef, "unknown team message type $type (want " . join(', ', sort keys %TYPES) . ')');
	}
	$type = 'note' unless $TYPES{$type};
	my $status = agent_team_reply_status($o{'status'});
	if (defined $o{'status'} && !ref $o{'status'} && length "$o{'status'}" && !length $status) {
		return (undef, 'status must be ack, affirm or dismiss');
	}
	# Cross-team: `team:<other>[/<member>]` names the other team's mailbox, so
	# the message lands in that roster's inbox (team_id = other) and records the
	# sending team as from_team.
	my $owner_id = $id;
	my $from_team = '';
	if (defined $to && $to =~ m{^team:([^/]+)}) {
		my $target = $1;
		if (defined $target && length $target && $target ne $id) {
			$owner_id = $target;
			$from_team = $id;
		}
	}
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $owner_id);
		return (undef, $err) if $err;
		my $parsed = agent_team_address_parse($to);
		my @recipients = agent_team_recipients($parsed, $roster, $from, $common);
		# A direct address that is not a team/leader/all target still sends even
		# if the recipient is not a roster member (cross-agent heads-up); team
		# and leader addresses resolve to roster members only. A human name is
		# resolved through the roster and the name registry first.
		if (!@recipients && ($parsed->{'kind'} eq 'direct')) {
			my $who = $parsed->{'agent'};
			my $res = _team_resolve_token($common, $roster, $who);
			$who = $res if defined $res && length $res;
			@recipients = ($who) if defined $who && length $who;
		}
		my $mdir = agent_team_messages_dir($common);
		my $mid = agent_team_next_numeric_id($mdir);
		my $now = time();
		my $corr = $o{'correlation_id'} // $o{'reply_to'};
		if (!defined $corr || !length $corr) {
			$corr = agent_team_correlation_id() if $type eq 'assign';
		}
		my $reply_to = $o{'reply_to'};
		my $parent;
		if ($type eq 'reply' || $o{'reply_all'}) {
			my $pid = defined $reply_to && length $reply_to ? "$reply_to" : '';
			$pid =~ s/^\#//;
			$pid =~ s/^\s+|\s+$//g;
			$pid = agent_team_pad_id($pid) if $pid =~ /^\d+$/;
			return (undef, 'reply wants --reply-to <message id>') unless length $pid;
			$parent = agent_team_read_json("$mdir/$pid.json");
			return (undef, "no message $pid to reply to") unless ref $parent eq 'HASH';
			$reply_to = $pid;
			$type = 'reply' if !defined $o{'type'} || !length $o{'type'};
			$corr = $parent->{'correlation_id'} if (!defined $corr || !length $corr) && defined $parent->{'correlation_id'};
			if (!$o{'reply_all'} && (!defined $to || !length $to)) {
				$to = $parent->{'from'} // '';
				@recipients = ($to) if length $to;
			}
		}
		if ($o{'reply_all'}) {
			my $list = agent_team_reply_recipients($parent, $from);
			@recipients = @$list if @$list;
			my @agents = ( $parent->{'from'} // '' );
			push @agents, @recipients;
			my %seen;
			@agents = grep { defined $_ && length $_ && !$seen{$_}++ && $_ ne $from } @agents;
			@recipients = @agents;
			$to = @agents ? join(',', @agents) : ($parent->{'from'} // '');
			$type = 'reply' if $type eq 'note';
		}
		return (undef, 'to required') unless defined $to && length $to;
		if ($type eq 'reply' && (!defined $reply_to || !length $reply_to)) {
			return (undef, 'reply requires reply_to');
		}
		my $warranty = $o{'no_warranty'} ? 0 : agent_team_message_warranty($now, $o{'warranty'});
		my $m = {
			id        => $mid,
			from      => $from,
			to        => $to,
			text      => $text,
			priority  => $o{'priority'} // 'normal',
			time      => $now,
			warranty  => $warranty,
			team_id   => $owner_id,
			type      => $type,
			to_agents => \@recipients,
		};
		$m->{'from_team'} = $from_team if length $from_team;
		$m->{'correlation_id'} = $corr if defined $corr && length $corr;
		$m->{'reply_to'} = $reply_to if defined $reply_to && length $reply_to;
		$m->{'status'} = $status if length $status;
		$m->{'worktree'} = $o{'worktree'} if defined $o{'worktree'} && length $o{'worktree'};
		$m->{'branch'}   = $o{'branch'}   if defined $o{'branch'}   && length $o{'branch'};
		$m->{'job'} = $o{'job'} if defined $o{'job'} && !ref $o{'job'} && length $o{'job'};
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
		if (length $status && defined $corr && length $corr) {
			if (my $a = $roster->{'assignments'}{$corr}) {
				my $next = agent_team_assignment_transition($a->{'state'}, $status);
				if (defined $next) {
					$a->{'state'} = $next;
					$a->{'updated_at'} = $now;
					$a->{'status_message_id'} = $mid;
					$a->{'status'} = $status;
				}
			}
		}
		if ($type eq 'assign' && defined $corr) {
			my $worker = @recipients ? $recipients[0] : undef;
			$roster->{'assignments'}{$corr} = {
				corr => $corr, state => 'queued', worker => $worker,
				message_id => $mid, created_at => $now, updated_at => $now,
				attempts => 1, lease_ttl => agent_team_lease_ttl(), lease_until => $now + agent_team_lease_ttl(),
				(defined $o{'job'} && !ref $o{'job'} && length $o{'job'} ? (job => $o{'job'}) : ()),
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
		agent_team_push_message($common, $m);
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
					my @r = agent_team_recipients($parsed, $roster, $m->{'from'}, $common);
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
		# Stat-keyed decode cache above: the wait loop rescans this directory
		# every second, so an unchanged message file is decoded once per
		# process, not once per scan. The hash is read-only here; results
		# below are copies.
		my $m = agent_team_read_cached("$mdir/$name");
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
				my @r = agent_team_recipients($parsed, $roster, $m->{'from'}, $common);
				$hit = 1 if grep { $_ eq $agent } @r;
			}
			next unless $hit;
		}
		push @out, { %$m };   # copy: $m is the shared decode-cache entry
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
		my $n = eval { &subs::agent_name_for($common, $agent) } // '';
		$m->{'name'} = $n if defined $n && length $n;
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
				next if $state eq 'replied' || $state eq 'error' || $state eq 'affirmed' || $state eq 'dismissed';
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
					warranty => agent_team_message_warranty($now),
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
