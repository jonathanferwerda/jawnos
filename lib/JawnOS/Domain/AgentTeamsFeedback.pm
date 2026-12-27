package subs;

# AgentTeamsFeedback.pm - team-system feedback: recommendations from agents
# about how the team layer could work better. Continuation of AgentTeams.pm
# (both are package subs and share the AgentTeams helpers by name).
#
# Records live under <git-common-dir>/agent-claims/team-feedback/<id>.json on
# the shared claims board lock, beside rosters, messages and the peasantry. An
# agent leaves one with `agent_teams.pl feedback add --from A --text "..."` (or
# the Coding `team` verb / Zed `jawnos_team` tool); the Teams pill lists them
# and the daily prune drops old ones. This is a durable recommendation store,
# not a second transport: no message is sent and no board job is posted.

use strict;
use warnings;
use JSON::PP ();
use File::Path qw(make_path);

my $FEEDBACK_DIR = 'team-feedback';
my %KINDS = map { $_ => 1 } qw(suggestion bug praise workflow);
my $MAX_TEXT = 4000;
my $DEFAULT_LIST_LIMIT = 100;

sub _team_feedback_trim {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	my $s = "$v";
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub agent_team_feedback_kinds { return sort keys %KINDS; }

sub _team_feedback_kind {
	my ($v) = @_;
	my $k = lc _team_feedback_trim($v);
	$k = 'suggestion' if !length $k || $k eq 'idea';
	$k = 'bug' if $k eq 'issue' || $k eq 'defect';
	return '' unless $KINDS{$k};
	return $k;
}

sub agent_team_feedback_dir {
	my ($common) = @_;
	my $dir = agent_team_board_dir($common) . "/$FEEDBACK_DIR";
	make_path($dir) unless -d $dir;
	return $dir;
}

# Record one recommendation. `from` and `text` are required; `team` (optional)
# is validated against the roster and carries its root job and the author's
# role when known. Exact repeats (same author, team and text) return the stored
# record with duplicate:true instead of writing a second copy.
sub agent_team_feedback_add {
	my ($common, %a) = @_;
	return (undef, 'common dir required') unless defined $common && !ref $common && length $common;
	my $from = _team_feedback_trim($a{'from'});
	my $text = _team_feedback_trim($a{'text'});
	return (undef, 'from required') unless length $from;
	return (undef, 'text required') unless length $text;
	return (undef, 'feedback text is too long (max ' . $MAX_TEXT . ' chars)')
		if length $text > $MAX_TEXT;
	my $kind_raw = _team_feedback_trim($a{'kind'});
	my $kind = _team_feedback_kind($kind_raw);
	return (undef, "unknown feedback kind $kind_raw (want " . join(', ', sort keys %KINDS) . ')')
		unless length $kind;
	my $team = _team_feedback_trim($a{'team'});
	$team = '' unless length $team;
	my %record = (
		from => $from,
		text => $text,
		kind => $kind,
	);
	if (length $team) {
		return (undef, "invalid team id $team") unless agent_team_valid_id($team);
		my ($roster, $err) = agent_team_load($common, $team);
		return (undef, $err) if $err;
		$record{'team'} = $team;
		my $m = (ref $roster->{'members'} eq 'HASH') ? $roster->{'members'}{$from} : undef;
		if (ref $m eq 'HASH') {
			my $role = _team_feedback_trim($m->{'role'});
			$record{'role'} = $role if length $role;
		}
		my $rj = $roster->{'root_job'};
		$record{'root_job'} = "$rj" if defined $rj && !ref $rj && length "$rj";
	}
	return agent_team_with_lock($common, sub {
		my $fdir = agent_team_feedback_dir($common);
		if (opendir(my $dh, $fdir)) {
			my @names = sort grep { /^\d+[.]json$/ } readdir($dh);
			closedir $dh;
			for my $name (@names) {
				my $old = agent_team_read_json("$fdir/$name");
				next unless ref $old eq 'HASH';
				next unless ($old->{'from'} // '') eq $from && ($old->{'text'} // '') eq $text;
				next unless ($old->{'team'} // '') eq $team;
				my %copy = %$old;
				$copy{'duplicate'} = JSON::PP::true;
				return (\%copy, '');
			}
		}
		my $id = agent_team_next_numeric_id($fdir);
		my $now = time();
		my $rec = {
			id => $id,
			%record,
			created_at => $now,
			updated_at => $now,
		};
		agent_team_write_json_atomic("$fdir/$id.json", $rec);
		return ($rec, '');
	});
}

# Read the recommendations, newest first. Optional filters: team, from, kind,
# since (epoch seconds) and limit (default 100, never unbounded).
sub agent_team_feedback_list {
	my ($common, %o) = @_;
	return ([], 'common dir required') unless defined $common && !ref $common && length $common;
	my $team = _team_feedback_trim($o{'team'});
	my $from = _team_feedback_trim($o{'from'});
	my $kind_raw = _team_feedback_trim($o{'kind'});
	my $kind = '';
	if (length $kind_raw) {
		$kind = _team_feedback_kind($kind_raw);
		return ([], "unknown feedback kind $kind_raw (want " . join(', ', sort keys %KINDS) . ')')
			unless length $kind;
	}
	my $since = (defined $o{'since'} && !ref $o{'since'} && "$o{'since'}" =~ /^\d+$/) ? int($o{'since'}) : 0;
	my $limit = (defined $o{'limit'} && !ref $o{'limit'} && "$o{'limit'}" =~ /^\d+$/ && int($o{'limit'}) > 0)
		? int($o{'limit'}) : $DEFAULT_LIST_LIMIT;
	my $fdir = agent_team_feedback_dir($common);
	my @rows;
	opendir(my $dh, $fdir) or return ([], '');
	my @names = sort grep { /^\d+[.]json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $row = agent_team_read_json("$fdir/$name");
		next unless ref $row eq 'HASH';
		next if length $team && ($row->{'team'} // '') ne $team;
		next if length $from && ($row->{'from'} // '') ne $from;
		next if length $kind && ($row->{'kind'} // 'suggestion') ne $kind;
		next if $since > 0 && int($row->{'created_at'} // 0) < $since;
		push @rows, $row;
	}
	@rows = sort {
		int($b->{'created_at'} || 0) <=> int($a->{'created_at'} || 0)
			|| (($b->{'id'} // '') cmp ($a->{'id'} // ''))
	} @rows;
	@rows = @rows[0 .. $limit - 1] if @rows > $limit;
	return (\@rows, '');
}

1;
