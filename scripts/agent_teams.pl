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

my $cmd = 'list';
if (@ARGV && $ARGV[0] !~ /^-/) {
	$cmd = shift @ARGV;
}

my %opt = (
	agent => undef, id => undef, to => undef, from => undef, text => undef,
	type => undef, priority => undef, 'correlation-id' => undef, 'reply-to' => undef,
	'root-job' => undef, task => undef, role => undef, thread => undef, host => undef,
	status => undef, 'since-id' => undef, leader => undef, all => 0, json => 0, help => 0,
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
) or usage(2);

usage(0) if $opt{'help'};

my @KNOWN = qw(create add remove leader status roster list send receive ack result close);
unless (grep { $_ eq $cmd } @KNOWN) {
	fail(2, "unknown command '$cmd' (want @KNOWN)");
}

sub fail {
	my ($code, $msg) = @_;
	$msg =~ s/\n$//;
	if ($opt{'json'}) {
		print $JSON->encode({ ok => JSON::PP::false, error => $msg }), "\n";
	} else {
		print STDERR "agent_teams: $msg\n";
	}
	exit $code;
}

sub usage {
	my ($code) = @_;
	print <<'USAGE';
agent_teams.pl - durable leader/worker teams on the claim/job board

  create  [--leader A] [--root-job J] [--task T] [--agent A] [--json]
  add     --id T --agent A [--role worker|leader] [--thread N] [--host H] [--json]
  remove  --id T --agent A [--json]
  leader  --id T --agent A            # set member A as leader
  status  --id T --agent A --status S [--json]
  roster  --id T [--json]
  list    [--json]
  send    --id T --from A --to ADDR --text "..." [--type T] [--priority P]
          [--correlation-id C] [--reply-to R] [--json]
  receive --id T --agent A [--since-id N] [--all] [--json]
  ack     --id T --from A --corr C [--to leader] [--json]
  result  --id T --from A --corr C --text "..." [--to leader] [--json]
  close   --id T --from A [--text "..."] [--json]   # graceful shutdown message

Addresses: team:<id>, team:<id>/<agent>, leader, all, or a direct agent/claim/task.
Teams and messages persist under <git-common-dir>/agent-claims/ (teams/, messages/).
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
my $lib = "$root/lib/JawnOS/Domain/AgentTeams.pm";
fail(2, "cannot load $lib") unless -f $lib;
require $lib;

my $agent = $opt{'agent'} // $opt{'from'} // default_agent();
my $branch = current_branch();

sub emit {
	my ($payload, $text) = @_;
	if ($opt{'json'}) {
		print $JSON->encode({ ok => JSON::PP::true, %$payload }), "\n";
	} else {
		print "$text\n";
	}
}

my $id = $opt{'id'};

if ($cmd eq 'create') {
	my $leader = $opt{'leader'} // $opt{'from'} // $agent;
	my ($r, $err) = subs::agent_team_create($common,
		leader => $leader, agent => $agent,
		root_job => $opt{'root-job'}, task => $opt{'task'},
		thread => $opt{'thread'}, host => $opt{'host'});
	fail(1, $err) if $err;
	emit({ team => $r }, "team $r->{id} created leader=$leader members=" . scalar(keys %{ $r->{members} }));
}
elsif ($cmd eq 'add') {
	fail(2, '--id and --agent required') unless $id && $opt{'agent'};
	my ($r, $err) = subs::agent_team_add_member($common, $id, $opt{'agent'},
		role => $opt{'role'}, thread => $opt{'thread'}, host => $opt{'host'}, status => $opt{'status'});
	fail(1, $err) if $err;
	emit({ team => $r }, "team $id member $opt{agent} added (" . ($opt{'role'} // 'worker') . ")");
}
elsif ($cmd eq 'remove') {
	fail(2, '--id and --agent required') unless $id && $opt{'agent'};
	my ($r, $notice) = subs::agent_team_remove_member($common, $id, $opt{'agent'});
	fail(1, $notice) if !$r && $notice;
	emit({ team => $r, notice => $notice }, "team $id member $opt{agent} removed" . ($notice ? " - $notice" : ''));
}
elsif ($cmd eq 'leader') {
	fail(2, '--id and --agent required') unless $id && $opt{'agent'};
	my ($r, $err) = subs::agent_team_set_leader($common, $id, $opt{'agent'});
	fail(1, $err) if $err;
	emit({ team => $r }, "team $id leader=$opt{agent}");
}
elsif ($cmd eq 'status') {
	fail(2, '--id, --agent and --status required') unless $id && $opt{'agent'} && $opt{'status'};
	my ($r, $err) = subs::agent_team_set_member_status($common, $id, $opt{'agent'}, $opt{'status'});
	fail(1, $err) if $err;
	emit({ team => $r }, "team $id member $opt{agent} status=$opt{status}");
}
elsif ($cmd eq 'roster') {
	fail(2, '--id required') unless $id;
	my ($r, $err) = subs::agent_team_load($common, $id);
	fail(1, $err) if $err;
	emit({ team => $r }, "team $id leader=$r->{leader} members=" . join(',', sort keys %{ $r->{members} }));
}
elsif ($cmd eq 'list') {
	my $teams = subs::agent_team_list($common);
	emit({ teams => $teams }, 'teams: ' . scalar(@$teams));
}
elsif ($cmd eq 'send' || $cmd eq 'ack' || $cmd eq 'result' || $cmd eq 'close') {
	fail(2, '--id, --from and --to/--corr/--text required') unless $id && $opt{'from'};
	my $from = $opt{'from'};
	my ($to, $text, $type, $corr, $reply_to);
	if ($cmd eq 'send') {
		fail(2, '--to and --text required') unless $opt{'to'} && defined $opt{'text'};
		$to = $opt{'to'}; $text = $opt{'text'}; $type = $opt{'type'} // 'assign';
		$corr = $opt{'correlation-id'}; $reply_to = $opt{'reply-to'};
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
		worktree => $root, branch => $branch);
	fail(1, $err) if $err;
	emit({ message => $m }, "message $m->{id} $from -> $to type=$type" . ($m->{correlation_id} ? " corr=$m->{correlation_id}" : ''));
}
elsif ($cmd eq 'receive') {
	fail(2, '--id and --agent required') unless $id && $opt{'agent'};
	my ($msgs, $err) = subs::agent_team_receive($common, $id, $opt{'agent'},
		since_id => $opt{'since-id'}, include_sent => $opt{'all'});
	fail(1, $err) if $err;
	emit({ messages => $msgs }, 'messages: ' . scalar(@$msgs));
}

exit 0;
