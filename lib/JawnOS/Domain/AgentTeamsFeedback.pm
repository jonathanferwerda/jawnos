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
# not a second transport: no message is sent. A record is open until it is
# marked addressed or dismissed; promoting it posts one ordinary board job
# through scripts/agent_jobs.pl and links the job id on the record.

use strict;
use warnings;
use JSON::PP ();
use File::Path qw(make_path);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

my $FEEDBACK_DIR = 'team-feedback';
my %KINDS = map { $_ => 1 } qw(suggestion bug praise workflow);
my %STATUSES = map { $_ => 1 } qw(open addressed dismissed);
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
sub agent_team_feedback_statuses { return sort keys %STATUSES; }

sub _team_feedback_kind {
	my ($v) = @_;
	my $k = lc _team_feedback_trim($v);
	$k = 'suggestion' if !length $k || $k eq 'idea';
	$k = 'bug' if $k eq 'issue' || $k eq 'defect';
	return '' unless $KINDS{$k};
	return $k;
}

sub _team_feedback_status {
	my ($v) = @_;
	my $s = lc _team_feedback_trim($v);
	$s = 'addressed' if $s eq 'done' || $s eq 'resolved' || $s eq 'fixed';
	$s = 'dismissed' if $s eq 'declined' || $s eq 'rejected';
	return '' unless $STATUSES{$s};
	return $s;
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
		status => 'open',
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
# status, since (epoch seconds) and limit (default 100, never unbounded).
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
	my $status_raw = _team_feedback_trim($o{'status'});
	my $status = '';
	if (length $status_raw) {
		$status = _team_feedback_status($status_raw);
		return ([], "unknown feedback status $status_raw (want " . join(', ', sort keys %STATUSES) . ')')
			unless length $status;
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
		next if length $status && ($row->{'status'} // 'open') ne $status;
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

# Mark one recommendation triaged: open, addressed or dismissed. An optional job
# id links the board job that addresses it. Raises the board lock, rewrites the
# record atomically and refuses an unknown feedback id or status.
sub agent_team_feedback_status {
	my ($common, $fid, %o) = @_;
	return (undef, 'common dir required') unless defined $common && !ref $common && length $common;
	$fid = _team_feedback_trim($fid);
	$fid = _team_feedback_trim($o{'feedback'}) unless length $fid;
	$fid = agent_team_pad_id($fid) if $fid =~ /^\d+$/;
	return (undef, 'feedback id required') unless length $fid;
	return (undef, "invalid feedback id $fid") unless $fid =~ /^\d{1,16}$/;
	my $status_raw = _team_feedback_trim($o{'status'});
	my $status = _team_feedback_status($status_raw);
	return (undef, "unknown feedback status $status_raw (want " . join(', ', sort keys %STATUSES) . ')')
		unless length $status;
	my $from = _team_feedback_trim($o{'from'});
	my $job = _team_feedback_trim($o{'job'});
	if (length $job) {
		$job = agent_team_pad_id($job) if $job =~ /^\d+$/;
		return (undef, "invalid job id $job") unless $job =~ /^[A-Za-z0-9_.-]{1,64}$/;
	}
	return agent_team_with_lock($common, sub {
		my $fdir = agent_team_feedback_dir($common);
		my $path = "$fdir/$fid.json";
		my $rec = agent_team_read_json($path);
		return (undef, "no feedback $fid") unless ref $rec eq 'HASH';
		my $now = time();
		$rec->{'status'} = $status;
		$rec->{'status_at'} = $now;
		$rec->{'updated_at'} = $now;
		$rec->{'status_by'} = $from if length $from;
		$rec->{'job'} = $job if length $job;
		agent_team_write_json_atomic($path, $rec);
		return ($rec, '');
	});
}

sub _team_feedback_job_title {
	my ($rec) = @_;
	my $text = _team_feedback_trim($rec->{'text'});
	$text =~ s/\s+/ /g;
	my $id = _team_feedback_trim($rec->{'id'});
	my $title = 'Team feedback' . (length $id ? " #$id" : '') . ': ' . $text;
	$title = substr($title, 0, 117) . '...' if length $title > 120;
	return $title;
}

sub _team_feedback_job_body {
	my ($rec) = @_;
	my @lines;
	my $id = _team_feedback_trim($rec->{'id'});
	push @lines, 'Team-system recommendation recorded as team feedback' . (length $id ? " #$id" : '') . '.';
	push @lines, '';
	push @lines, 'Feedback: ' . _team_feedback_trim($rec->{'text'}) if length _team_feedback_trim($rec->{'text'});
	my @meta;
	push @meta, 'team ' . _team_feedback_trim($rec->{'team'}) if length _team_feedback_trim($rec->{'team'});
	push @meta, 'root job ' . _team_feedback_trim($rec->{'root_job'}) if length _team_feedback_trim($rec->{'root_job'});
	push @meta, 'from ' . _team_feedback_trim($rec->{'from'}) if length _team_feedback_trim($rec->{'from'});
	push @meta, 'role ' . _team_feedback_trim($rec->{'role'}) if length _team_feedback_trim($rec->{'role'});
	push @meta, 'kind ' . _team_feedback_trim($rec->{'kind'}) if length _team_feedback_trim($rec->{'kind'});
	if (@meta) { push @lines, ''; push @lines, 'Source: ' . join(', ', @meta); }
	return join("\n", @lines);
}

# Post the feedback as an ordinary board job through scripts/agent_jobs.pl.
# The job board script stays the only writer; GIT_DIR/GIT_WORK_TREE keep it
# pointed at the checkout even from a Manager worker, and AGENT_JOBS_COMMON
# redirects the board root for the CLI tests.
sub _team_feedback_post_job {
	my ($rec, %o) = @_;
	my $common = $o{'common'};
	my $root = _team_feedback_trim($o{'root'});
	if (!length $root && defined $common && !ref $common && length $common) {
		my $c = $common;
		($root = $c) =~ s{/[.]git$}{};
		$root = '' if $root eq $common;
	}
	return (undef, 'job board root required to promote feedback') unless length $root;
	my $script = "$root/scripts/agent_jobs.pl";
	return (undef, "cannot find $script") unless -f $script;
	my $kind = _team_feedback_kind($rec->{'kind'});
	$kind = 'suggestion' unless length $kind;
	my $agent = _team_feedback_trim($o{'from'});
	$agent = 'owner' unless length $agent;
	my @argv = ($^X, $script, 'post', '--json',
		'--title', _team_feedback_job_title($rec),
		'--body', _team_feedback_job_body($rec),
		'--label', 'team-feedback', '--label', $kind,
		'--agent', $agent);
	my $err = gensym;
	my ($in, $out);
	my $pid;
	{
		local %ENV = %ENV;
		delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
		if (defined $common && !ref $common && length $common) {
			$ENV{'AGENT_JOBS_COMMON'} = $common;
			if (-d "$common/objects" || -f "$common/HEAD") {
				$ENV{'GIT_DIR'} = $common;
				$ENV{'GIT_WORK_TREE'} = $root;
			}
		}
		$pid = eval { open3($in, $out, $err, @argv) };
	}
	return (undef, 'could not start agent_jobs.pl') unless $pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	my $rc = $? >> 8;
	my $ans = eval { JSON::PP->new->utf8->decode($stdout) };
	if ($rc != 0 || ref $ans ne 'HASH' || !$ans->{'ok'} || ref $ans->{'job'} ne 'HASH') {
		$stderr =~ s/\s+$//;
		return (undef, length($stderr) ? $stderr : (length($stdout) ? $stdout : 'could not post the feedback job'));
	}
	return ({ ok => 1, id => ($ans->{'job'}{'id'} // ''), job => $ans->{'job'}, similar => $ans->{'similar'} }, '');
}

# Optionally queue the promoted job on the feedback's team (or an explicit
# queue_team) through agent_team_queue_job, which is idempotent. A queue
# failure never undoes the posted job or the addressed status: it comes back as
# queue_error beside the job id.
sub _team_feedback_queue_result {
	my ($common, $rec, $job, $from, %o) = @_;
	return () unless $o{'queue'};
	my $team = _team_feedback_trim($o{'queue_team'});
	$team = _team_feedback_trim($rec->{'team'}) unless length $team;
	return (queue_error => 'feedback has no team to queue on') unless length $team;
	my $lib = __FILE__;
	$lib =~ s{[^/]+$}{AgentTeamsAssign.pm};
	require $lib if !defined &agent_team_queue_job && -f $lib;
	return (queue_team => $team, queue_error => 'the team queue is not available')
		unless defined &agent_team_queue_job;
	my $by = length $from ? $from : _team_feedback_trim($rec->{'from'});
	$by = 'owner' unless length $by;
	my ($q, $qe) = eval { agent_team_queue_job($common, $team, $job, from => $by) };
	$qe = $@ if (!defined $qe || !length "$qe") && $@;
	if ($qe || ref $q ne 'HASH' || !$q->{'ok'}) {
		return (queue_team => $team, queue_error => (defined $qe && length "$qe" ? "$qe" : 'could not queue the job on the team'));
	}
	return (queued => 1, queue_team => $team);
}

# Turn one recommendation into a board job and mark it addressed with the job
# id linked. A record that already has a job returns that job without posting
# a second one. `job_post` may be injected for tests; otherwise agent_jobs.pl
# runs as the only job writer. With `queue => 1` the job is also queued on the
# feedback's team (or `queue_team`) and the answer carries queued/queue_team or
# queue_error.
sub agent_team_feedback_promote {
	my ($common, $fid, %o) = @_;
	return (undef, 'common dir required') unless defined $common && !ref $common && length $common;
	$fid = _team_feedback_trim($fid);
	$fid = _team_feedback_trim($o{'feedback'}) unless length $fid;
	$fid = agent_team_pad_id($fid) if $fid =~ /^\d+$/;
	return (undef, 'feedback id required') unless length $fid;
	return (undef, "invalid feedback id $fid") unless $fid =~ /^\d{1,16}$/;
	my $fdir = agent_team_feedback_dir($common);
	my $rec = agent_team_read_json("$fdir/$fid.json");
	return (undef, "no feedback $fid") unless ref $rec eq 'HASH';
	if (defined $rec->{'job'} && !ref $rec->{'job'} && length "$rec->{'job'}") {
		my %q = _team_feedback_queue_result($common, $rec, "$rec->{'job'}", _team_feedback_trim($o{'from'}), %o);
		return ({
			ok => 1, job => "$rec->{'job'}", feedback => $rec,
			created => 0, existing => JSON::PP::true, %q,
		}, '');
	}
	my $post_opt = $o{'job_post'};
	my ($ans, $perr);
	if (ref $post_opt eq 'CODE') {
		$ans = eval { $post_opt->($rec, %o) };
		$perr = $@ if $@;
	} else {
		($ans, $perr) = _team_feedback_post_job($rec, %o);
	}
	return (undef, $perr) if $perr;
	if (ref $ans ne 'HASH' || !$ans->{'ok'}) {
		return (undef, (ref $ans eq 'HASH' && $ans->{'error'}) ? $ans->{'error'} : 'could not post the feedback job');
	}
	my $job = $ans->{'id'} // (ref $ans->{'job'} eq 'HASH' ? $ans->{'job'}{'id'} : undef);
	$job = agent_team_pad_id($job) if defined $job && !ref $job && $job =~ /^\d+$/;
	return (undef, 'the job board did not return a job id') unless defined $job && !ref $job && length "$job";
	my $from = _team_feedback_trim($o{'from'});
	my ($updated, $uerr) = agent_team_with_lock($common, sub {
		my $path = "$fdir/$fid.json";
		my $r = agent_team_read_json($path);
		return (undef, "no feedback $fid") unless ref $r eq 'HASH';
		my $now = time();
		$r->{'status'} = 'addressed';
		$r->{'status_at'} = $now;
		$r->{'status_by'} = $from if length $from;
		$r->{'job'} = "$job";
		$r->{'job_at'} = $now;
		$r->{'updated_at'} = $now;
		agent_team_write_json_atomic($path, $r);
		return ($r, '');
	});
	return (undef, $uerr) if $uerr;
	my %q = _team_feedback_queue_result($common, $updated, "$job", $from, %o);
	return ({
		ok => 1, job => "$job", feedback => $updated,
		created => 1,
		(ref $ans->{'similar'} eq 'ARRAY' ? (similar => $ans->{'similar'}) : ()),
		%q,
	}, '');
}

1;
