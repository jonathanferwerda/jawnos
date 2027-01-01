#!/usr/bin/perl
# agent_teams.pl - durable leader/worker teams on the shared claim/job board.
#
# Thin CLI over lib/JawnOS/Domain/AgentTeams.pm (storage + rules). Teams and
# team messages live under <git-common-dir>/agent-claims/ (teams/ and
# messages/) and share the claims board lock with agent_claim.pl. Slice 1:
# roster, addressing, correlated mailboxes, assignment state. No wake/blocking
# receive (Slice 2) and no Coding verb/thread integration (Slice 3).
#
#   perl scripts/agent_teams.pl create --leader lead-1 --root-job 00000032 --json
#   perl scripts/agent_teams.pl add --id 00000001 --agent worker-1 --json
#   perl scripts/agent_teams.pl roster --id 00000001 --json
#   perl scripts/agent_teams.pl send --id 00000001 --from lead-1 \
#        --to team:00000001/worker-1 --text "do the roster slice" --json
#   perl scripts/agent_teams.pl receive --id 00000001 --agent worker-1 --json
#   perl scripts/agent_teams.pl ack --id 00000001 --from worker-1 --corr C --json
#   perl scripts/agent_teams.pl result --id 00000001 --from worker-1 --corr C --text "done" --json
#
# Exit: 0 ok - 1 not found/refused - 2 usage or not in git.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Basename qw(basename);
use File::Path qw(make_path);
use FindBin;
use JSON::PP ();
use Sys::Hostname qw(hostname);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Getopt::Long qw(GetOptions);

my $JSON = JSON::PP->new->utf8->canonical;

# Team names and messages are arbitrary text (em dashes, CJK, emoji).
# Give both output streams a UTF-8 layer so a character string is encoded on
# the way out instead of warning "Wide character in print". JSON printed to
# stdout uses $JSON_OUT, which returns characters for the layer to encode.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
my $JSON_OUT = JSON::PP->new->canonical;

my $cmd = 'list';
if (@ARGV && $ARGV[0] !~ /^-/) {
	$cmd = shift @ARGV;
}

my ($prune_messages_days, $prune_teams_days, $prune_feedback_days, $prune_dry_run);
{
	my @keep;
	for (my $i = 0; $i < @ARGV; $i++) {
		my $a = $ARGV[$i];
		if ($a eq '--messages-days' && defined $ARGV[$i + 1]) { $prune_messages_days = $ARGV[++$i]; next; }
		if ($a =~ /^--messages-days=(.*)$/) { $prune_messages_days = $1; next; }
		if ($a eq '--teams-days' && defined $ARGV[$i + 1]) { $prune_teams_days = $ARGV[++$i]; next; }
		if ($a =~ /^--teams-days=(.*)$/) { $prune_teams_days = $1; next; }
		if ($a eq '--feedback-days' && defined $ARGV[$i + 1]) { $prune_feedback_days = $ARGV[++$i]; next; }
		if ($a =~ /^--feedback-days=(.*)$/) { $prune_feedback_days = $1; next; }
		if ($a eq '--dry-run') { $prune_dry_run = 1; next; }
		push @keep, $a;
	}
	@ARGV = @keep;
}

my %opt = (
	agent => undef, id => undef, to => undef, from => undef, text => undef,
	type => undef, priority => undef, 'correlation-id' => undef, 'reply-to' => undef,
	'root-job' => undef, task => undef, role => undef, thread => undef, host => undef,
	status => undef, 'since-id' => undef, leader => undef, all => 0, json => 0, help => 0,
	notify => undef, wait => undef, timeout => undef, if_missing => 0, joins => undef,
	character => undef, model => undef, 'model-reason' => undef, capabilities => undef,
	note => undef, ttl => undef, 'reply-all' => 0, status => undef,
	kind => undef, limit => undef, feedback => undef, job => undef, queue => 0, stale => undef,
	name => undef, prune => 0, force => 0, context => undef,
	member => undef, turns => undef, minutes => undef, reason => undef, 'max-grants' => undef,
);
GetOptions(
	'agent=s'          => \$opt{'agent'},
	'id=s'             => \$opt{'id'},
	'to=s'             => \$opt{'to'},
	'from=s'           => \$opt{'from'},
	'text=s'           => \$opt{'text'},
	'type=s'           => \$opt{'type'},
	'priority=s'       => \$opt{'priority'},
	'correlation-id=s' => \$opt{'correlation-id'},
	'reply-to=s'       => \$opt{'reply-to'},
	'root-job=s'       => \$opt{'root-job'},
	'task=s'           => \$opt{'task'},
	'role=s'           => \$opt{'role'},
	'thread=s'         => \$opt{'thread'},
	'host=s'           => \$opt{'host'},
	'status=s'         => \$opt{'status'},
	'since-id=s'       => \$opt{'since-id'},
	'leader=s'         => \$opt{'leader'},
	'all'              => \$opt{'all'},
	'json'             => \$opt{'json'},
	'help|h'           => \$opt{'help'},
	'character=s'      => \$opt{'character'},
	'model=s'          => \$opt{'model'},
	'model-reason=s'   => \$opt{'model_reason'},
	'capabilities=s'   => \$opt{'capabilities'},
	'note=s'           => \$opt{'note'},
	'ttl=i'            => \$opt{'ttl'},
	'notify!'          => \$opt{'notify'},
	'reply-all'        => \$opt{'reply-all'},
	'wait=i'           => \$opt{'wait'},
	'timeout=i'        => \$opt{'timeout'},
	'joins=i'          => \$opt{'joins'},
	'if-missing'       => \$opt{'if_missing'},
	'kind=s'           => \$opt{'kind'},
	'limit=i'          => \$opt{'limit'},
	'feedback=s'       => \$opt{'feedback'},
	'job=s'            => \$opt{'job'},
	'queue!'           => \$opt{'queue'},
	'stale=i'          => \$opt{'stale'},
	'name=s'           => \$opt{'name'},
	'prune'            => \$opt{'prune'},
	'force'            => \$opt{'force'},
	'context=i'        => \$opt{'context'},
	'member=s'         => \$opt{'member'},
	'turns=i'          => \$opt{'turns'},
	'minutes=i'        => \$opt{'minutes'},
	'reason=s'         => \$opt{'reason'},
	'max-grants=i'     => \$opt{'max-grants'},
) or usage(2);

usage(0) if $opt{'help'};

my @KNOWN = qw(name create join add remove leader status roster list send reply receive ack result close close-team wait heartbeat reap retire prune peasant feedback lead-cycle leader-cycle cycle board grant);
unless (grep { $_ eq $cmd } @KNOWN) {
	fail(2, "unknown command '$cmd' (want @KNOWN)");
}

sub fail {
	my ($code, $msg) = @_;
	$msg =~ s/\n$//;
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::false, error => $msg }), "\n";
	} else {
		print STDERR "agent_teams: $msg\n";
	}
	exit $code;
}

sub usage {
	my ($code) = @_;
	print <<'USAGE';
agent_teams.pl - durable leader/worker teams on the claim/job board

  create  [--leader A] [--id T] [--if-missing] [--root-job J] [--task T] [--agent A] [--json]   # leader optional; none creates a leaderless team
  name    [--agent A] [--name NAME] [--prune [--force]] [--json]   # give this agent a unique human-readable name, list active names, or prune inactive names
  join    --id T [--agent A] [--role worker|leader] [--thread N] [--host H]
          [--notify|--no-notify] [--json]     # self-join an existing team (any runtime)
  add     --id T --agent A [--role worker|leader] [--thread N] [--host H]
          [--leader A] [--notify] [--json]
  remove  --id T --agent A [--json]
  leader  --id T [--agent A]            # make A (default: this agent) the leader; adds them if absent
  status  --id T --agent A --status S [--json]
  roster  --id T [--json]
  list    [--json]
  send    --id T --from A --to ADDR --text "..." [--type T] [--priority P] [--job J]
          [--correlation-id C] [--reply-to R] [--reply-all] [--status ack|affirm|dismiss] [--json]
  grant   --id T --from LEADER --member M [--turns N] [--minutes N] [--reason TEXT] [--max-grants N] [--no-notify] [--json]   # leader extends a member's survey budget
  reply   --id T --from A --reply-to MSGID --text "..." [--all]
          [--status ack|affirm|dismiss] [--priority P] [--to ADDR] [--json]
  receive --id T --agent A [--since-id N] [--all] [--wait SECS] [--json]
  wait    --id T --agent A [--wait SECS|--timeout SECS] [--joins N] [--since-id N] [--all] [--json]
  ack     --id T --from A --corr C [--to leader] [--json]
  result  --id T --from A --corr C --text "..." [--to leader] [--json]
  heartbeat --id T --agent A [--status S] [--correlation-id C] [--json]
  reap    [--id T] [--from A] [--json]   # requeue expired leases, notify leaders
  retire  [--id T] [--stale SECS] [--json]   # retire members unseen > 1h (IDE/mcp > 7m unless running a command; or SECS)
  close   --id T --from A [--text "..."] [--json]   # graceful shutdown message
  close-team --id T --from A [--text "..."] [--json]   # close team: remove team, retire members, release claims
  prune   [--messages-days N] [--teams-days N] [--feedback-days N] [--dry-run] [--json]   # team/mailbox/feedback TTL prune
  feedback [add] --from A [--id T] --text "..." [--kind suggestion|bug|praise|workflow] [--json]
  feedback list [--id T] [--from A] [--kind K] [--status open|addressed|dismissed] [--limit N] [--json]
  feedback status --feedback ID --status open|addressed|dismissed [--from A] [--job J] [--json]
  feedback promote --feedback ID [--from A] [--queue] [--json]   # post a board job, mark addressed; --queue also queues it on the feedback's team
  lead-cycle --id T [--from A] [--limit N] [--json]   # leader cycle: ready team slices -> loitering members, published/advertised on the team job board
  board list [--id T] [--job J] [--all] [--json]   # advertised team job slices (available by default)
  board post --id T --job J [--from A] [--no-notify] [--json]   # advertise one open job on the team board
  board publish --id T [--from A] [--no-notify] [--json]   # publish every ready team slice on the board
  board advertise --id T [--from A] [--all] [--json]   # message the team's waiting members about available board jobs
  board grab [--id T] [--job J] --agent A [--json]   # an idle agent grabs an available board job itself
  board withdraw --id T --job J [--json]   # take a job off the team board

Peasantry (idle pool, lease capped at 1800s):
  peasant register --agent A [--character C] [--model M] [--thread N] [--host H] [--ttl SECS] [--json]
  peasant await    --agent A [--character C] [--model M] [--wait SECS] [--context PCT] [--json]
  peasant loiter   --agent A [--context PCT] [--json]
  peasant context  --agent A [--context PCT] [--limit PCT] [--json]
  peasant list     [--status S] [--id TEAM] [--agent A] [--json]
  peasant take     --agent A --id TEAM [--from ACTOR] [--leader L] [--no-notify] [--json]
  peasant move     --agent A --id TEAM|peasantry [--from ACTOR] [--leader L] [--no-notify] [--json]
  peasant return   --agent A [--id TEAM] [--ttl SECS] [--json]
  peasant heartbeat --agent A [--ttl SECS] [--json]
  peasant reap     [--from ACTOR] [--json]
  peasant remove   --agent A [--json]

Addresses: team:<id>, team:<id>/<agent>, leader, all, or a direct agent/claim/task.
Teams and messages persist under <git-common-dir>/agent-claims/ (teams/, messages/).
Peasants persist under <git-common-dir>/agent-claims/peasants/.
Team feedback persists under <git-common-dir>/agent-claims/team-feedback/.
USAGE
	exit $code;
}

sub git_run {
	my @args = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, 'git', @args) };
	return (127, '') unless $pid;
	close $in;
	local $/;
	my $text = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	my $code = $? >> 8;
	$text =~ s/\s+$//;
	return ($code, $text, $e);
}

sub repo {
	my ($rc, $root) = git_run('rev-parse', '--show-toplevel');
	fail(2, 'not inside a git worktree') if $rc != 0 || !length $root;
	my ($crc, $common) = git_run('rev-parse', '--path-format=absolute', '--git-common-dir');
	if ($crc != 0 || $common !~ m{^/}) {
		($crc, $common) = git_run('rev-parse', '--git-common-dir');
		$common = abs_path($common) if $crc == 0 && defined $common && length $common && $common !~ m{^/};
	}
	fail(2, 'cannot find the git common dir') if $crc != 0 || !defined $common || !length $common;
	return (abs_path($root), abs_path($common));
}

sub default_agent {
	return $ENV{'JAWNOS_AGENT'} if defined $ENV{'JAWNOS_AGENT'} && length $ENV{'JAWNOS_AGENT'};
	my $user = $ENV{'USER'} || $ENV{'LOGNAME'} || 'agent';
	my $host = eval { hostname() } || 'host';
	return "$user\@$host";
}

sub current_branch {
	my ($rc, $branch) = git_run('rev-parse', '--abbrev-ref', 'HEAD');
	return '' if $rc != 0 || !defined $branch || $branch eq 'HEAD';
	return $branch;
}

my ($root, $common) = repo();
# Test seam: the board root is normally the worktree git common dir; tests
# redirect it to an isolated temp board with AGENT_TEAMS_COMMON so the CLI runs
# end-to-end without touching the real claim board.
if (defined $ENV{'AGENT_TEAMS_COMMON'} && length $ENV{'AGENT_TEAMS_COMMON'} && -d $ENV{'AGENT_TEAMS_COMMON'}) {
	$common = abs_path($ENV{'AGENT_TEAMS_COMMON'});
}
my $lib = "$root/lib/JawnOS/Domain/AgentTeams.pm";
fail(2, "cannot load $lib") unless -f $lib;
require $lib;
my $close_lib = "$root/lib/JawnOS/Domain/AgentTeamsClose.pm";
require $close_lib if -f $close_lib;
my $prune_lib = "$root/lib/JawnOS/Domain/AgentTeamsPrune.pm";
require $prune_lib if -f $prune_lib;
my $feedback_lib = "$root/lib/JawnOS/Domain/AgentTeamsFeedback.pm";
require $feedback_lib if -f $feedback_lib;
my $names_lib = "$root/lib/JawnOS/Domain/AgentNames.pm";
require $names_lib if -f $names_lib;

my $agent = $opt{'agent'} // $opt{'from'} // default_agent();
my $branch = current_branch();

sub emit {
	my ($payload, $text) = @_;
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, %$payload }), "\n";
	} else {
		print "$text\n";
	}
}

my $id = $opt{'id'};

if ($cmd eq 'name') {
	fail(2, 'cannot load agent names (lib/JawnOS/Domain/AgentNames.pm)') unless defined &subs::agent_name_set;
	my $peasant_lib = "$root/lib/JawnOS/Domain/Peasantry.pm";
	require $peasant_lib if -f $peasant_lib && !defined &subs::agent_peasant_park_named;
	my $who = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
	my $want = $opt{'name'};
	my $rec_pair = sub {
		my ($sugg) = @_;
		my $rec = (ref $sugg eq 'HASH' && ref $sugg->{'recommended'} eq 'HASH') ? $sugg->{'recommended'} : {};
		my $f = (defined $rec->{'female'} && !ref $rec->{'female'}) ? "$rec->{'female'}" : '';
		my $m = (defined $rec->{'male'} && !ref $rec->{'male'}) ? "$rec->{'male'}" : '';
		return ($f, $m);
	};
	my $rec_text = sub {
		my ($f, $m) = @_;
		my @parts;
		push @parts, "$f (female)" if defined $f && length $f;
		push @parts, "$m (male)" if defined $m && length $m;
		return @parts ? 'recommended names: ' . join(', ', @parts) : '';
	};
	my $want_prune = $opt{'prune'} || (@ARGV && $ARGV[0] eq 'prune');
	if ($want_prune) {
		fail(2, 'name prune cannot be combined with --name') if defined $want && !ref $want && length "$want";
		my ($removed, $err) = subs::agent_name_prune($common, force => ($opt{'force'} ? 1 : 0));
		fail(1, $err) if $err;
		my @gone = @{ ref $removed eq 'ARRAY' ? $removed : [] };
		emit({ removed => \@gone, count => scalar(@gone) },
			'pruned ' . scalar(@gone) . ' inactive name(s)' . (@gone ? ': ' . join(', ', @gone) : ''));
	}
	elsif (defined $want && !ref $want && length "$want") {
		my ($rec, $err) = subs::agent_name_set($common, $who, "$want");
		if ($err) {
			my $rows = eval { subs::agent_name_list($common) } || [];
			my $active = @$rows ? join(', ', map { "$_->{'name'} ($_->{'agent'})" } @$rows) : '(none)';
			my $sugg = eval { subs::agent_name_suggestions($common, seed => $who) } || {};
			my $rec_txt = $rec_text->($rec_pair->($sugg));
			fail(1, "$err; active names: $active" . (length $rec_txt ? "; $rec_txt" : ''));
		}
		my $rows = eval { subs::agent_name_list($common) } || [];
		my @rows_out = map { { name => $_->{'name'}, agent => $_->{'agent'}, active => $_->{'active'} } } @$rows;
		my $rec_out = { name => $rec->{'name'}, agent => $rec->{'agent'} };
		$rec_out->{'taken_from'} = $rec->{'taken_from'} if defined $rec->{'taken_from'};
		my $active = @$rows ? join(', ', map { "$_->{'name'} ($_->{'agent'})" } @$rows) : '(none)';
		my $sugg = eval { subs::agent_name_suggestions($common, seed => $who) } || {};
		my ($rec_f, $rec_m) = $rec_pair->($sugg);
		my $rec_txt = $rec_text->($rec_f, $rec_m);
		emit({ agent => $who, name => $rec->{'name'}, record => $rec_out, names => \@rows_out,
			recommended_names => { female => $rec_f, male => $rec_m } },
			"agent $who name=$rec->{'name'}; active names: $active"
			. (length $rec_txt ? "; $rec_txt" : ''));
	}
	else {
		my $rec = eval { subs::agent_name_record($common, $who) };
		my $rows = eval { subs::agent_name_list($common) } || [];
		my $mine = ref $rec eq 'HASH' ? ($rec->{'name'} // '') : '';
		my @rows_out = map { { name => $_->{'name'}, agent => $_->{'agent'}, active => $_->{'active'} } } @$rows;
		my $active = @$rows ? join(', ', map { "$_->{'name'} ($_->{'agent'})" } @$rows) : '(none)';
		my $sugg = eval { subs::agent_name_suggestions($common, seed => $who) } || {};
		my ($rec_f, $rec_m) = $rec_pair->($sugg);
		my $rec_txt = $rec_text->($rec_f, $rec_m);
		emit({ agent => $who, name => $mine, (ref $rec eq 'HASH' ? (record => { name => $mine, agent => ($rec->{'agent'} // $who) }) : ()), names => \@rows_out,
			recommended_names => { female => $rec_f, male => $rec_m } },
			"agent $who name=" . (length $mine ? $mine : '(none)') . "; active names: $active"
			. (length $rec_txt ? "; $rec_txt" : ''));
	}
}
elsif ($cmd eq 'create') {
	my $actor = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'}
		: defined $opt{'from'} && length $opt{'from'} ? $opt{'from'} : '';
	my $leader = defined $opt{'leader'} && length $opt{'leader'} ? $opt{'leader'} : $actor;
	my %cargs = (
		id => $id, if_missing => $opt{'if_missing'},
		root_job => $opt{'root-job'}, task => $opt{'task'},
		thread => $opt{'thread'}, host => $opt{'host'});
	$cargs{'leader'} = $leader if length $leader;
	$cargs{'agent'}  = $actor  if length $actor;
	$cargs{'name'}   = $opt{'name'} if defined $opt{'name'} && length $opt{'name'};
	my ($r, $err) = subs::agent_team_create($common, %cargs);
	fail(1, $err) if $err;
	my $reused = delete $r->{'reused'} ? 1 : 0;
	my $lead_disp = (defined $r->{'leader'} && length $r->{'leader'}) ? $r->{'leader'} : '(none)';
	my $alts = ref $r->{'alternatives'} eq 'ARRAY' ? $r->{'alternatives'} : [];
	my $alts_txt = @$alts ? '; alternatives: ' . join(', ', @$alts) : '';
	emit({ team => $r, created => ($reused ? 0 : 1), existing => $reused,
			(@$alts ? (alternatives => $alts) : ()) },
		$reused
			? "team $r->{id} already exists leader=$lead_disp members=" . scalar(keys %{ $r->{'members'} || {} })
			: "team $r->{id} created leader=$lead_disp members=" . scalar(keys %{ $r->{members} || {} }) . $alts_txt);
}
elsif ($cmd eq 'join') {
	fail(2, '--id required') unless $id;
	my $who = $opt{'agent'} // $opt{'from'} // default_agent();
	my $host = defined $opt{'host'} && length $opt{'host'} ? $opt{'host'} : eval { hostname() };
	my $notify = defined $opt{'notify'} ? ($opt{'notify'} ? 1 : 0) : 1;
	my ($res, $err) = subs::agent_team_join($common, $id, $who,
		role => $opt{'role'}, thread => $opt{'thread'}, host => $host,
		status => $opt{'status'}, notify => $notify,
		(defined $opt{'name'} && length $opt{'name'} ? (name => $opt{'name'}) : ()),
		worktree => $root, branch => $branch);
	fail(1, $err) if $err;
	my $note = $res->{'notified'};
	my $picked = ($res->{'picked'} && length($res->{'job'} // '')) ? "; picked up job $res->{'job'}" : '';
	emit($res, "team $id member $who " . ($res->{'already'} ? 'already joined' : 'joined')
		. ($note ? "; leader notified message $note->{id}" : '')
		. ($res->{'notice'} ? "; $res->{'notice'}" : '')
		. $picked
		. ($res->{'pickup_error'} ? "; pickup: $res->{'pickup_error'}" : ''));
}
elsif ($cmd eq 'add') {
	fail(2, '--id and --agent required') unless $id && $opt{'agent'};
	my $worker = $opt{'agent'};
	my $actor  = $opt{'from'} // default_agent();
	my ($r, $err) = subs::agent_team_add_member($common, $id, $worker,
		role => $opt{'role'}, thread => $opt{'thread'}, host => $opt{'host'}, status => $opt{'status'},
		(defined $opt{'name'} && length $opt{'name'} ? (name => $opt{'name'}) : ()));
	fail(1, $err) if $err;

	# Dynamic leader promotion: the owner adds a helper around a running job
	# and names the active first agent with --leader. Make that agent leader if
	# no leader is designated yet (or confirm them); an existing different
	# leader is not demoted, transfer stays an explicit `leader` command.
	my $promoted = 0;
	my $want_leader = $opt{'leader'};
	if (defined $want_leader && length $want_leader) {
		my $cur = defined $r->{'leader'} ? $r->{'leader'} : '';
		if ($cur eq '' || $cur eq $want_leader) {
			if (!$r->{'members'}{$want_leader}) {
				my ($r2, $e2) = subs::agent_team_add_member($common, $id, $want_leader, role => 'leader');
				fail(1, $e2) if $e2;
				$r = $r2;
			}
			my ($r3, $e3) = subs::agent_team_set_leader($common, $id, $want_leader);
			fail(1, $e3) if $e3;
			$r = $r3;
			$promoted = 1;
		}
	}

	# "A worker joined; you are the leader": one high-priority join note to the
	# current leader, delivered once through the existing claim-message
	# piggyback/delivered path on the leader's next tool result.
	my ($note, $note_err);
	if ($opt{'notify'}) {
		my $lead = $r->{'leader'};
		if (!defined $lead || !length $lead) {
			$note_err = 'no leader to notify (pass --leader A)';
		} else {
			my $text = subs::agent_team_join_note_text($id, $r, $worker,
				thread => $opt{'thread'}, host => $opt{'host'});
			my ($m, $se) = subs::agent_team_send($common, $id, $actor, 'leader', $text,
				type => 'join', priority => 'high', worktree => $root, branch => $branch);
			fail(1, $se) if $se;
			$note = $m;
		}
	}

	my $out = "team $id member $worker added (" . ($opt{'role'} // 'worker') . ")"
		. ($promoted ? "; leader=$want_leader" : '')
		. ($note ? "; leader $r->{leader} notified message $note->{id}" : '')
		. ($note_err ? "; $note_err" : '');
	emit({ team => $r, notified => $note, notice => $note_err }, $out);
}
elsif ($cmd eq 'remove') {
	fail(2, '--id and --agent required') unless $id && $opt{'agent'};
	my ($r, $notice) = subs::agent_team_remove_member($common, $id, $opt{'agent'});
	fail(1, $notice) if !$r && $notice;
	emit({ team => $r, notice => $notice }, "team $id member $opt{agent} removed" . ($notice ? " - $notice" : ''));
}
elsif ($cmd eq 'leader') {
	fail(2, '--id required') unless $id;
	my $who = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : $agent;
	my ($r, $err) = subs::agent_team_set_leader($common, $id, $who,
		thread => $opt{'thread'}, host => $opt{'host'},
		(defined $opt{'name'} && length $opt{'name'} ? (name => $opt{'name'}) : ()));
	fail(1, $err) if $err;
	emit({ team => $r }, "team $id leader=$who");
}
elsif ($cmd eq 'status') {
	fail(2, '--id, --agent and --status required') unless $id && $opt{'agent'} && $opt{'status'};
	my ($r, $err) = subs::agent_team_set_member_status($common, $id, $opt{'agent'}, $opt{'status'});
	fail(1, $err) if $err;
	emit({ team => $r }, "team $id member $opt{agent} status=$opt{status}");
}
elsif ($cmd eq 'roster') {
	fail(2, '--id required') unless $id;
	my ($retired) = subs::agent_team_retire_stale($common, id => $id);
	my ($r, $err) = subs::agent_team_load($common, $id);
	fail(1, $err) if $err;
	my $assign_lib = "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";
	require $assign_lib if -f $assign_lib && !defined &subs::agent_team_loitering_members;
	my $peas_lib = "$root/lib/JawnOS/Domain/Peasantry.pm";
	require $peas_lib if -f $peas_lib && !defined &subs::agent_peasant_load;
	my ($loit) = eval { subs::agent_team_loitering_members($common, $id) };
	my @loiter = map { $_->{'agent'} } @{ (ref $loit eq 'HASH' ? ($loit->{'loitering'} || []) : []) };
	my $lead = (defined $r->{'leader'} && length $r->{'leader'}) ? $r->{'leader'} : '(none)';
	emit({ team => $r, retired => ($retired || []), loitering => \@loiter },
		"team $id leader=$lead members=" . join(',', sort keys %{ $r->{'members'} })
		. (@loiter ? ' loitering=' . join(',', @loiter) : ''));
}
elsif ($cmd eq 'list') {
	my $teams = subs::agent_team_list($common);
	emit({ teams => $teams }, 'teams: ' . scalar(@$teams));
}
elsif ($cmd eq 'peasant') {
	my $peasant_lib = "$root/lib/JawnOS/Domain/Peasantry.pm";
	fail(2, "cannot load $peasant_lib") unless -f $peasant_lib;
	require $peasant_lib;
	my $op = @ARGV ? shift @ARGV : 'list';
	$op = 'list' unless defined $op && length $op;
	if ($op eq 'register' || $op eq 'park') {
		my $who = $opt{'agent'} // default_agent();
		my ($r, $err) = subs::agent_peasant_register($common,
			agent => $who, thread => $opt{'thread'}, host => $opt{'host'},
			character => $opt{'character'}, model => $opt{'model'},
			model_reason => $opt{'model_reason'}, capabilities => $opt{'capabilities'},
			note => $opt{'note'}, ttl => $opt{'ttl'},
			(defined $opt{'name'} && length $opt{'name'} ? (name => $opt{'name'}) : ()));
		fail(1, $err) if $err;
		emit({ peasant => $r }, "peasant " . (length($r->{'name'} // '') ? "$r->{'name'} ($r->{'agent'})" : $r->{'agent'}) . " parked in the peasantry lease_until=$r->{lease_until} (max " . subs::agent_peasant_max_lease() . "s)");
	}
	elsif ($op eq 'await' || $op eq 'park_and_wait') {
		my $who = $opt{'agent'} // default_agent();
		my $secs = $opt{'wait'} // $opt{'timeout'} // 300;
		my ($res, $err) = subs::agent_peasant_await($common, $who,
			agent => $who, thread => $opt{'thread'}, host => $opt{'host'},
			character => $opt{'character'}, model => $opt{'model'},
			model_reason => $opt{'model_reason'}, capabilities => $opt{'capabilities'},
			note => $opt{'note'}, ttl => $opt{'ttl'}, wait => $secs,
			(defined $opt{'context'} ? (context_pct => $opt{'context'}) : ()),
			(defined $opt{'name'} && length $opt{'name'} ? (name => $opt{'name'}) : ()));
		fail(1, $err) if $err;
		my $assign_lib = "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";
		require $assign_lib if -f $assign_lib && !defined &subs::agent_team_waiting_reminder;
		if (defined &subs::agent_team_waiting_reminder && ref $res eq 'HASH'
			&& !$res->{'conscripted'} && !$res->{'stop'} && !$res->{'off_lease'}) {
			my ($rem) = subs::agent_team_waiting_reminder($common, $who);
			$res->{'waiting_reminder'} = $rem if ref $rem eq 'HASH';
		}
		my $msg = $res->{'stop'}
			? "peasant $who stops loitering: " . ($res->{'reason'} // 'context full')
			: $res->{'off_lease'}
			? "peasant $who off lease: " . ($res->{'reason'} // 'lease_expired')
			: $res->{'conscripted'} ? "peasant $who conscripted into team " . ($res->{'team_id'} // '?')
			: (($res->{'woken'} // '') eq 'board')
				? "peasant $who sees " . ($res->{'jobs_count'} // 0) . ' job(s) on the team job board - grab one: agent_teams.pl board grab --agent ' . $who
			: "peasant $who loitering (waited " . ($res->{'waited'} // 0) . "s)";
		emit($res, $msg);
	}
	elsif ($op eq 'loiter') {
		my $who = $opt{'agent'} // default_agent();
		my ($res, $err) = subs::agent_peasant_loiter_mark($common, $who,
			(defined $opt{'context'} ? (context_pct => $opt{'context'}) : ()));
		fail(1, $err) if $err;
		my $assign_lib = "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";
		require $assign_lib if -f $assign_lib && !defined &subs::agent_team_waiting_reminder;
		if (defined &subs::agent_team_waiting_reminder) {
			my ($rem) = subs::agent_team_waiting_reminder($common, $who);
			$res->{'waiting_reminder'} = $rem if ref $rem eq 'HASH';
		}
		my $p = $res->{'peasant'} || {};
		emit($res, 'peasant ' . (length($p->{'name'} // '') ? "$p->{'name'} ($p->{'agent'})" : $who)
			. ' loitering' . ($res->{'team_id'} ? ' (team ' . $res->{'team_id'} . ')' : ''));
	}
	elsif ($op eq 'context' || $op eq 'loop') {
		my $who = $opt{'agent'} // default_agent();
		my ($res, $err) = subs::agent_peasant_loop_next($common, $who,
			(defined $opt{'context'} ? (context_pct => $opt{'context'}) : ()),
			(defined $opt{'thread'} && length $opt{'thread'} ? (conversation => $opt{'thread'}) : ()),
			(defined $opt{'limit'} ? (limit => $opt{'limit'}) : ()));
		fail(1, $err) if $err;
		emit($res, "peasant $who context=" . (defined $res->{'context_pct'} ? $res->{'context_pct'} . '%' : 'unknown')
			. ' limit=' . ($res->{'context_limit'} // 70) . '% loop=' . ($res->{'loop'} ? 'continue' : 'stop')
			. (length($res->{'reason'} // '') ? " ($res->{'reason'})" : ''));
	}
	elsif ($op eq 'list') {
		my ($rows, $err) = subs::agent_peasant_list($common,
			status => $opt{'status'}, team => $id, agent => $opt{'agent'});
		fail(1, $err) if $err;
		my @lines;
		for my $r (@$rows) {
			my @bits = (length($r->{'name'} // '') ? "$r->{name} ($r->{agent})" : $r->{'agent'}, '[' . ($r->{'status'} // 'idle') . ']');
			push @bits, 'character=' . $r->{'character'} if defined $r->{'character'} && length $r->{'character'};
			push @bits, 'model=' . $r->{'model'} if defined $r->{'model'} && length $r->{'model'};
			push @bits, 'team=' . $r->{'team_id'} if defined $r->{'team_id'} && length $r->{'team_id'};
			push @bits, 'loitering' if $r->{'loitering'};
			push @bits, 'context=' . $r->{'context_pct'} . '%' if defined $r->{'context_pct'};
			push @bits, 'lease_until=' . ($r->{'lease_until'} // 0);
			push @lines, '  ' . join(' ', @bits);
		}
		emit({ peasants => $rows }, 'peasants: ' . scalar(@$rows) . (@lines ? "\n" . join("\n", @lines) : ''));
	}
	elsif ($op eq 'take' || $op eq 'conscript') {
		fail(2, 'peasant take wants --agent and --id TEAM') unless $opt{'agent'} && $id;
		my $actor = $opt{'from'} // default_agent();
		my $notify = defined $opt{'notify'} ? ($opt{'notify'} ? 1 : 0) : 1;
		my ($res, $err) = subs::agent_peasant_take($common, $opt{'agent'}, $id,
			from => $actor, leader => $opt{'leader'}, notify => $notify,
			role => $opt{'role'}, status => $opt{'status'}, thread => $opt{'thread'}, host => $opt{'host'},
			worktree => $root, branch => $branch);
		fail(1, $err) if $err;
		my $p = $res->{'peasant'} || {};
		my $team = $res->{'team'} || {};
		my $note = $res->{'notified'};
		emit({ peasant => $p, team => $res->{'team'}, notified => $note, notice => $res->{'notice'} },
			"peasant $p->{agent} conscripted into team $id leader=" . ($team->{'leader'} // '')
			. ($note ? " leader notified message $note->{id}" : '')
			. ($res->{'notice'} ? "; $res->{'notice'}" : ''));
	}
	elsif ($op eq 'move' || $op eq 'reassign') {
		my $target = defined $opt{'to'} && length $opt{'to'} ? $opt{'to'} : $id;
		fail(2, 'peasant move wants --agent and --id TEAM|peasantry') unless $opt{'agent'} && defined $target && length $target;
		my $actor = $opt{'from'} // default_agent();
		my $notify = defined $opt{'notify'} ? ($opt{'notify'} ? 1 : 0) : 1;
		my ($res, $err) = subs::agent_peasant_move($common, $opt{'agent'}, $target,
			from => $actor, leader => $opt{'leader'}, notify => $notify,
			role => $opt{'role'}, status => $opt{'status'}, thread => $opt{'thread'}, host => $opt{'host'},
			worktree => $root, branch => $branch);
		fail(1, $err) if $err;
		my $team = $res->{'team'} || {};
		my $note = $res->{'notified'};
		my $from_team = $res->{'from_team'} // '';
		my $to_pool = ($target =~ /^(?:peasantry|pool|idle)$/i) ? 1 : 0;
		my $where = $to_pool ? 'the peasantry' : "team $target";
		emit({ peasant => $res->{'peasant'}, team => $res->{'team'}, from_team => $res->{'from_team'}, notified => $note, notice => $res->{'notice'} },
			"peasant $opt{agent} moved" . (length $from_team ? " from team $from_team" : '')
			. " to $where"
			. (!$to_pool && $team->{'leader'} ? " leader=" . $team->{'leader'} : '')
			. ($note ? " leader notified message $note->{id}" : '')
			. ($res->{'notice'} ? "; $res->{'notice'}" : ''));
	}
	elsif ($op eq 'return' || $op eq 'yield') {
		fail(2, 'peasant return wants --agent') unless $opt{'agent'};
		my ($res, $err) = subs::agent_peasant_return($common, $opt{'agent'},
			team => $id, ttl => $opt{'ttl'},
			(defined $opt{'thread'} ? (thread => $opt{'thread'}) : ()),
			(defined $opt{'host'} ? (host => $opt{'host'}) : ()),
			(defined $opt{'character'} ? (character => $opt{'character'}) : ()),
			(defined $opt{'model'} ? (model => $opt{'model'}) : ()));
		fail(1, $err) if $err;
		my $p = $res->{'peasant'} || {};
		emit({ peasant => $p, notice => $res->{'notice'} },
			"peasant $p->{agent} returned to the peasantry" . ($res->{'notice'} ? " - $res->{'notice'}" : ''));
	}
	elsif ($op eq 'heartbeat' || $op eq 'ping') {
		fail(2, 'peasant heartbeat wants --agent') unless $opt{'agent'};
		my ($r, $err) = subs::agent_peasant_heartbeat($common, $opt{'agent'}, ttl => $opt{'ttl'});
		fail(1, $err) if $err;
		emit({ peasant => $r }, "peasant $r->{agent} heartbeat lease_until=" . ($r->{'lease_until'} // 0));
	}
	elsif ($op eq 'reap') {
		my ($expired, $err) = subs::agent_peasant_reap_expired($common, from => ($opt{'from'} // default_agent()));
		fail(1, $err) if $err;
		emit({ reaped => $expired }, 'reaped ' . scalar(@$expired) . ' expired peasant(s)');
	}
	elsif ($op eq 'remove' || $op eq 'dismiss') {
		fail(2, 'peasant remove wants --agent') unless $opt{'agent'};
		my ($r, $err) = subs::agent_peasant_remove($common, $opt{'agent'});
		fail(1, $err) if $err;
		emit({ peasant => $r }, "peasant $r->{agent} removed from the peasantry");
	}
	else {
		fail(2, "unknown peasant command '$op' (want register, await, loiter, context, list, take, move, return, heartbeat, reap, remove)");
	}
}
elsif ($cmd eq 'grant') {
	fail(2, '--id, --from and --member required') unless $id && $opt{'from'} && defined $opt{'member'} && length $opt{'member'};
	my $turns = $opt{'turns'};
	my $minutes = $opt{'minutes'};
	if (!defined $turns && !defined $minutes) { $turns = 10; $minutes = 10; }
	my ($res, $err) = subs::agent_team_survey_grant($common,
		team => $id, from => $opt{'from'}, member => $opt{'member'},
		turns => $turns, minutes => $minutes, reason => $opt{'reason'},
		max_grants => $opt{'max-grants'},
		notify => (defined $opt{'notify'} ? ($opt{'notify'} ? 1 : 0) : 1));
	fail(1, $err) if $err;
	my $g = $res->{'grant'};
	emit($res, "grant $g->{'id'} team=$id member=$g->{'agent'} +$g->{'turns'} turns / +$g->{'minutes'} min"
		. (defined $res->{'message_id'} ? " (message $res->{'message_id'})" : ''));
}
elsif ($cmd eq 'send' || $cmd eq 'reply' || $cmd eq 'ack' || $cmd eq 'result' || $cmd eq 'close') {
	fail(2, '--id, --from and --to/--corr/--text required') unless $id && $opt{'from'};
	my $from = $opt{'from'};
	my ($to, $text, $type, $corr, $reply_to);
	if ($cmd eq 'send') {
		fail(2, '--to and --text required') unless $opt{'to'} && defined $opt{'text'};
		$to = $opt{'to'}; $text = $opt{'text'};
		$type = (defined $opt{'type'} && length $opt{'type'}) ? $opt{'type'} : 'note';
		$corr = $opt{'correlation-id'}; $reply_to = $opt{'reply-to'};
	} elsif ($cmd eq 'reply') {
		my $parent_id = $opt{'reply-to'} // $opt{'correlation-id'};
		fail(2, '--reply-to required for reply') unless defined $parent_id && length $parent_id;
		fail(2, '--text required for reply') unless defined $opt{'text'} && length $opt{'text'};
		$to = $opt{'to'} // ''; $text = $opt{'text'}; $type = 'reply';
		$corr = $opt{'correlation-id'}; $reply_to = $parent_id;
	} elsif ($cmd eq 'ack') {
		my $c = $opt{'correlation-id'} // $opt{'reply-to'};
		fail(2, '--corr required for ack') unless defined $c && length $c;
		$to = $opt{'to'} // 'leader'; $text = $opt{'text'} // "ack $c"; $type = 'ack';
		$corr = $c; $reply_to = $c;
	} elsif ($cmd eq 'result') {
		my $c = $opt{'correlation-id'} // $opt{'reply-to'};
		fail(2, '--corr and --text required for result') unless defined $c && length $c && defined $opt{'text'};
		$to = $opt{'to'} // 'leader'; $text = $opt{'text'}; $type = 'result';
		$corr = $c; $reply_to = $c;
	} else { # close
		$to = $opt{'to'} // 'leader'; $text = $opt{'text'} // 'shutdown'; $type = 'shutdown';
		$corr = $opt{'correlation-id'}; $reply_to = $opt{'reply-to'};
	}
	my ($m, $err) = subs::agent_team_send($common, $id, $from, $to, $text,
		type => $type, priority => $opt{'priority'}, correlation_id => $corr, reply_to => $reply_to,
		status => $opt{'status'}, reply_all => ($opt{'reply-all'} || $opt{'all'}) ? 1 : 0,
		worktree => $root, branch => $branch,
		(defined $opt{'job'} && length $opt{'job'} && ($cmd eq 'send') ? (job => $opt{'job'}) : ()));
	fail(1, $err) if $err;
	my $returned;
	if (($type eq 'result' || $type eq 'shutdown') && defined $from && length $from) {
		my $peasant_lib = "$root/lib/JawnOS/Domain/Peasantry.pm";
		if (-f $peasant_lib) {
			require $peasant_lib unless defined &subs::agent_peasant_return;
			my $pr = subs::agent_peasant_load($common, $from);
			if (ref $pr eq 'HASH' && ($pr->{'status'} // '') eq 'busy' && ($pr->{'team_id'} // '') eq $id) {
				my ($r, $e) = subs::agent_peasant_return($common, $from, team => $id);
				$returned = $r if ref $r eq 'HASH' && !$e;
			}
		}
	}
	emit({ message => $m, (defined $returned ? (returned => $returned) : ()) },
		"message $m->{id} $from -> $to type=$type" . ($m->{correlation_id} ? " corr=$m->{correlation_id}" : '')
		. ($m->{status} ? " status=$m->{status}" : ''));
}
elsif ($cmd eq 'receive' || $cmd eq 'wait') {
	fail(2, '--id and --agent required') unless $id && $opt{'agent'};
	if (defined $opt{'joins'}) {
		my $secs = $opt{'wait'} // $opt{'timeout'};
		$secs = 30 if $cmd eq 'wait' && (!defined $secs || $secs <= 0);
		$secs = 0 if !defined $secs || $secs < 0;
		my ($res, $err) = subs::agent_team_wait_members($common, $id, $opt{'agent'},
			int($opt{'joins'}), int($secs));
		fail(1, $err) if $err;
		my $names = join(', ', map { $_->{'agent'} } @{ $res->{'members'} || [] });
		emit($res, "team $id joined " . $res->{'joined'} . '/' . $res->{'want'} . ' other member(s)'
			. ($res->{'ready'} ? ' - ready' : ' - waiting for ' . $res->{'pending'})
			. (length $names ? " ($names)" : ''));
	}
	else {
		my $secs = $opt{'wait'} // $opt{'timeout'};
		$secs = 30 if $cmd eq 'wait' && (!defined $secs || $secs <= 0);
		my ($msgs, $err);
		if (defined $secs && $secs > 0) {
			($msgs, $err) = subs::agent_team_wait_mail($common, $id, $opt{'agent'}, int($secs),
				since_id => $opt{'since-id'}, include_sent => $opt{'all'});
		} else {
			($msgs, $err) = subs::agent_team_receive($common, $id, $opt{'agent'},
				since_id => $opt{'since-id'}, include_sent => $opt{'all'});
		}
		fail(1, $err) if $err;
		emit({ messages => $msgs, waited => (defined $secs && $secs > 0 ? int($secs) : 0) },
			'messages: ' . scalar(@$msgs));
	}
}
elsif ($cmd eq 'heartbeat') {
	fail(2, '--id and --agent required') unless $id && $opt{'agent'};
	my ($r, $err) = subs::agent_team_heartbeat($common, $id, $opt{'agent'},
		status => $opt{'status'}, correlation_id => $opt{'correlation-id'});
	fail(1, $err) if $err;
	emit({ team => $r }, "team $id heartbeat $opt{agent}" . ($opt{'status'} ? " status=$opt{status}" : ''));
}
elsif ($cmd eq 'reap') {
	my $notifier = $opt{'from'} // $opt{'agent'} // default_agent();
	my ($reaped, $err) = subs::agent_team_reap_expired($common, id => $id, agent => $notifier);
	fail(1, $err) if $err;
	my $n = scalar(@$reaped);
	emit({ reaped => $reaped }, "reaped $n expired assignment(s)");
}
elsif ($cmd eq 'retire') {
	my ($retired, $err) = subs::agent_team_retire_stale($common,
		(defined $id && length $id ? (id => $id) : ()),
		(defined $opt{'stale'} && $opt{'stale'} > 0 ? (max_age => int($opt{'stale'})) : ()));
	fail(1, $err) if $err;
	my $n = scalar(@{ $retired || [] });
	emit({ retired => ($retired || []), count => $n }, "retired $n stale team member(s)");
}
elsif ($cmd eq 'close-team') {
	fail(2, '--id and --from required') unless $id && $opt{'from'};
	my ($res, $err) = subs::agent_team_close($common, $id,
		from => $opt{'from'},
		(defined $opt{'text'} && length $opt{'text'} ? (text => $opt{'text'}) : ()));
	fail(1, $err) if $err;
	my %out = %$res; delete $out{'ok'};
	emit(\%out, "team $id closed by " . ($res->{'closed_by'} // $opt{'from'})
		. ": removed=" . ($res->{'team_removed'} // 0)
		. " retired=" . ($res->{'members_retired'} // 0)
		. " assignments=" . ($res->{'assignments_closed'} // 0)
		. " claims=" . scalar(@{ $res->{'claims_released'} || [] })
		. " peasants=" . scalar(@{ $res->{'peasants_released'} || [] }));
}
elsif ($cmd eq 'prune') {
	my ($res, $err) = subs::agent_team_prune($common,
		(defined $prune_messages_days && $prune_messages_days =~ /^\d+$/ ? (messages_days => int($prune_messages_days)) : ()),
		(defined $prune_teams_days && $prune_teams_days =~ /^\d+$/ ? (teams_days => int($prune_teams_days)) : ()),
		(defined $prune_feedback_days && $prune_feedback_days =~ /^\d+$/ ? (feedback_days => int($prune_feedback_days)) : ()),
		($prune_dry_run ? (dry_run => 1) : ()));
	fail(1, $err) if $err;
	my %out = %$res; delete $out{'ok'};
	emit(\%out, "pruned " . ($res->{'teams_removed'} // 0) . " team(s), "
		. ($res->{'messages_removed'} // 0) . " message(s), "
		. ($res->{'delivered_removed'} // 0) . " delivered id(s), "
		. ($res->{'feedback_removed'} // 0) . " feedback record(s)" . ($res->{'dry_run'} ? ' (dry run)' : ''));
}
elsif ($cmd eq 'feedback') {
	my $op = @ARGV ? lc shift(@ARGV) : '';
	$op = (defined $opt{'text'} && !ref $opt{'text'} && length $opt{'text'}) ? 'add' : 'list' unless length $op;
	if ($op eq 'add' || $op eq 'submit' || $op eq 'note') {
		my $who = $opt{'from'} // $opt{'agent'} // default_agent();
		my ($rec, $err) = subs::agent_team_feedback_add($common,
			from => $who, text => $opt{'text'}, kind => $opt{'kind'},
			(defined $id && length $id ? (team => $id) : ()));
		fail(1, $err) if $err;
		my $label = $rec->{'duplicate'} ? 'already recorded as' : 'recorded as';
		emit({ feedback => $rec }, "team feedback $label $rec->{id} from $rec->{from}"
			. (length($rec->{'team'} // '') ? " team=$rec->{'team'}" : '')
			. ($rec->{'kind'} ? " kind=$rec->{'kind'}" : ''));
	}
elsif ($op eq 'list') {
		my ($rows, $err) = subs::agent_team_feedback_list($common,
			team => $id, from => $opt{'from'}, kind => $opt{'kind'},
			status => $opt{'status'}, limit => $opt{'limit'});
		fail(1, $err) if $err;
		my @lines = map {
			'  ' . ($_->{'id'} // '') . ' [' . ($_->{'kind'} // 'suggestion') . '] '
				. ($_->{'from'} // '') . (length($_->{'team'} // '') ? ' team=' . $_->{'team'} : '')
				. ': ' . ($_->{'text'} // '')
		} @$rows;
		emit({ feedback => $rows, count => scalar(@$rows) },
			'team feedback: ' . scalar(@$rows) . (@lines ? "\n" . join("\n", @lines) : ''));
	}
	elsif ($op eq 'status' || $op eq 'set') {
		my $fid = $opt{'feedback'} // (@ARGV ? shift(@ARGV) : undef);
		my $who = $opt{'from'} // $opt{'agent'} // default_agent();
		my ($rec, $err) = subs::agent_team_feedback_status($common, $fid,
			status => $opt{'status'}, from => $who, job => $opt{'job'});
		fail(1, $err) if $err;
		emit({ feedback => $rec }, "feedback $rec->{'id'} status=$rec->{'status'}"
			. (length($rec->{'job'} // '') ? " job=$rec->{'job'}" : ''));
	}
	elsif ($op eq 'promote' || $op eq 'job') {
		my $fid = $opt{'feedback'} // (@ARGV ? shift(@ARGV) : undef);
		my $who = $opt{'from'} // $opt{'agent'} // default_agent();
		my ($res, $err) = subs::agent_team_feedback_promote($common, $fid,
			common => $common, root => $root, from => $who, queue => ($opt{'queue'} ? 1 : 0));
		fail(1, $err) if $err;
		my $rec = $res->{'feedback'} || {};
		emit({ feedback => $rec, job => $res->{'job'}, created => ($res->{'created'} || 0) + 0,
			($res->{'existing'} ? (existing => JSON::PP::true) : ()),
			(ref $res->{'similar'} eq 'ARRAY' ? (similar => $res->{'similar'}) : ()),
			($res->{'queued'} ? (queued => 1) : ()),
			(length($res->{'queue_team'} // '') ? (queue_team => $res->{'queue_team'}) : ()),
			(length($res->{'queue_error'} // '') ? (queue_error => $res->{'queue_error'}) : ()) },
			'feedback ' . ($rec->{'id'} // $fid) . ' -> job ' . $res->{'job'}
			. ($res->{'existing'} ? ' (already linked)' : '') . ' status=' . ($rec->{'status'} // 'addressed')
			. ($res->{'queued'} ? ' queued on team ' . $res->{'queue_team'} : '')
			. (length($res->{'queue_error'} // '') ? ' queue error: ' . $res->{'queue_error'} : ''));
	}
	else {
		fail(2, "unknown feedback command '$op' (want add, list, status, promote)");
	}
}
elsif ($cmd eq 'board') {
	# The team job board: a leader posts/advertises open slices, an idle
	# loitering agent reads the board and grabs an available job itself.
	my $team_lib = "$root/lib/JawnOS/Domain/AgentTeams.pm";
	require $team_lib if -f $team_lib && !defined &subs::agent_team_load;
	my $assign_lib = "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";
	fail(2, "cannot load $assign_lib") unless -f $assign_lib;
	require $assign_lib unless defined &subs::agent_team_board_list;
	my $peas_lib = "$root/lib/JawnOS/Domain/Peasantry.pm";
	require $peas_lib if -f $peas_lib && !defined &subs::agent_peasant_hold_in_team;
	my $op = @ARGV ? shift @ARGV : 'list';
	$op = 'list' unless defined $op && length $op;
	my $team = $opt{'id'} // $opt{'team'};
	my $who = (defined $opt{'agent'} && length $opt{'agent'}) ? $opt{'agent'} : default_agent();
	my $from = (defined $opt{'from'} && length $opt{'from'}) ? $opt{'from'} : $who;
	my $adv_on = (defined $opt{'notify'} && !$opt{'notify'}) ? 0 : 1;
	if ($op eq 'list') {
		my %o = ();
		$o{'team'} = $team if defined $team && length $team;
		$o{'job'} = $opt{'job'} if defined $opt{'job'} && length $opt{'job'};
		$o{'all'} = 1 if $opt{'all'};
		my ($res, $err) = subs::agent_team_board_list($common, %o);
		fail(1, $err) if $err;
		my @lines = map {
			'  job ' . $_->{'job'} . ' [' . ($_->{'team'} // '?') . (length($_->{'title'} // '') ? " - $_->{'title'}" : '')
				. ']' . ($_->{'available'} ? '' : ' (' . ($_->{'reason'} || 'unavailable') . ')')
				. (@{ $_->{'paths'} || [] } ? ' paths=' . join(',', @{ $_->{'paths'} || [] }) : '')
		} @{ $res->{'jobs'} || [] };
		emit($res, 'job board: ' . ($res->{'available_count'} // 0) . ' available of ' . ($res->{'count'} // 0)
			. (@lines ? "\n" . join("\n", @lines) : ''));
	}
	elsif ($op eq 'post') {
		fail(2, 'board post wants --id TEAM') unless defined $team && length $team;
		fail(2, 'board post wants --job JOB') unless defined $opt{'job'} && length $opt{'job'};
		my ($res, $err) = subs::agent_team_board_post($common, $team, $opt{'job'},
			from => $from, (defined $opt{'text'} ? (note => $opt{'text'}) : ()),
			($adv_on ? () : (advertise => 0)));
		fail(1, $err) if $err;
		my $adv = $res->{'advertise'} || {};
		emit($res, "team $team board: posted job $res->{'job'}"
			. (length($res->{'entry'}{'title'} // '') ? " ($res->{'entry'}{'title'})" : '')
			. ($adv->{'advertised'} ? ', advertised to ' . ($adv->{'sent_count'} // 0) . ' waiting member(s)'
				: ($adv->{'throttled'} ? ', advertisement throttled' : '')));
	}
	elsif ($op eq 'publish') {
		fail(2, 'board publish wants --id TEAM') unless defined $team && length $team;
		my ($res, $err) = subs::agent_team_board_publish($common, $team, from => $from,
			($adv_on ? () : (advertise => 0)));
		fail(1, $err) if $err;
		emit($res, "team $team board: published " . ($res->{'posted_count'} // 0) . ' new job(s), '
			. ($res->{'open_count'} // 0) . ' open');
	}
	elsif ($op eq 'advertise') {
		fail(2, 'board advertise wants --id TEAM') unless defined $team && length $team;
		my ($res, $err) = subs::agent_team_board_advertise($common, $team, from => $from,
			($opt{'all'} ? (all => 1) : ()));
		fail(1, $err) if $err;
		emit($res, "team $team board: " . ($res->{'count'} // 0) . ' available job(s), advertised to '
			. ($res->{'sent_count'} // 0) . ' waiting member(s)');
	}
	elsif ($op eq 'grab') {
		my ($res, $err) = subs::agent_team_board_grab($common, $team, $opt{'job'}, $who,
			(defined $opt{'text'} ? (text => $opt{'text'}) : ()));
		fail(1, $err) if $err;
		emit($res, "agent $who grabbed job $res->{'job'} on team $res->{'team'}"
			. (length($res->{'title'} // '') ? " ($res->{'title'})" : '')
			. ($res->{'joined'} ? ' (joined the team)' : '') . '; corr=' . ($res->{'corr'} // ''));
	}
	elsif ($op eq 'withdraw' || $op eq 'remove') {
		fail(2, 'board withdraw wants --id TEAM') unless defined $team && length $team;
		fail(2, 'board withdraw wants --job JOB') unless defined $opt{'job'} && length $opt{'job'};
		my ($res, $err) = subs::agent_team_board_withdraw($common, $team, $opt{'job'});
		fail(1, $err) if $err;
		emit($res, "team $team board: withdrew job $res->{'job'}");
	}
	else {
		fail(2, "unknown board command '$op' (want list, post, publish, advertise, grab, withdraw)");
	}
}
elsif ($cmd eq 'lead-cycle' || $cmd eq 'leader-cycle' || $cmd eq 'cycle') {
	# The leader's cycle: find the team's ready slices, assign them to loitering
	# members (one job per member), and say whether the lead should loiter and
	# await messages. The lead repeats this cycle and waits for replies.
	fail(2, '--id required') unless $id;
	my $assign_lib = "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";
	fail(2, "cannot load $assign_lib") unless -f $assign_lib;
	require $assign_lib unless defined &subs::agent_team_leader_cycle;
	my $peas_lib = "$root/lib/JawnOS/Domain/Peasantry.pm";
	require $peas_lib if -f $peas_lib && !defined &subs::agent_peasant_load;
	my %cy = ();
	$cy{'from'} = $opt{'from'} if defined $opt{'from'} && length $opt{'from'};
	$cy{'limit'} = $opt{'limit'} if defined $opt{'limit'} && "$opt{'limit'}" =~ /^\d+$/ && $opt{'limit'} > 0;
	my ($res, $err) = subs::agent_team_leader_cycle($common, $id, %cy);
	fail(1, $err) if $err;
	my $n = $res->{'assigned_count'} // 0;
	my @lines = map {
		'  ' . ($_->{'worker'} // '?') . ' <- job ' . ($_->{'job'} // '?')
			. ($_->{'ok'} ? '' : ' (failed: ' . ($_->{'error'} // '') . ')')
	} @{ ref $res->{'assigned'} eq 'ARRAY' ? $res->{'assigned'} : [] };
	my $txt = "team $id leader cycle: $n assigned"
		. ', ' . ($res->{'loitering_count'} // 0) . ' loitering'
		. ', ' . ($res->{'ready_count'} // 0) . ' ready slice(s) left'
		. ', ' . ($res->{'board_count'} // 0) . ' board job(s)'
		. (@lines ? "\n" . join("\n", @lines) : '')
		. ($res->{'awaiting'} ? '; loiter and await messages' : '');
	emit($res, $txt);
}

exit 0;
