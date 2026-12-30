#!/usr/bin/env perl
# agent_goodbye.pl - clean thread sign-off for an agent.
#
# One call closes a thread out: release every live claim held by the
# agent, say goodbye to each team leader it sits under (and to any
# --to recipients), leave every team roster and the peasantry, and
# report exactly what was done. The MCP jawnos_goodbye tool and the
# Coding agent's goodbye verb both wrap this script, so both runtimes
# sign off the same way. Jobs are NOT completed: a goodbye never
# finishes work it did not land; held slices are named in the summary
# for the leader to reassign. --dry-run reports the plan and writes
# nothing.
use strict;
use warnings;
use utf8;

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Cwd qw(abs_path);
use FindBin;
use JSON::PP ();
use File::Basename qw(dirname);

my $root = abs_path(dirname($FindBin::Bin)) || '.';
my %opt;
my @argv = @ARGV;
while (@argv) {
	my $arg = shift @argv;
	if ($arg eq '--agent' || $arg eq '--name' || $arg eq '--message' || $arg eq '--to' || $arg eq '--root') {
		my $value = shift @argv;
		die "agent_goodbye: $arg wants a value\n" unless defined $value;
		$opt{ substr($arg, 2) } = $value;
	}
	elsif ($arg eq '--dry-run') { $opt{'dry-run'} = 1 }
	elsif ($arg eq '--json') { $opt{'json'} = 1 }
	elsif ($arg eq '--help' || $arg eq '-h') {
		print "usage: agent_goodbye.pl --agent <id> [--name <display>] [--message <text>]\n";
		print "  [--to <agent-or-name>[,<...>]] [--root <dir>] [--dry-run] [--json]\n";
		exit 0;
	}
	else { die "agent_goodbye: unknown argument $arg (try --help)\n" }
}
$root = abs_path($opt{'root'}) || $root if defined $opt{'root'};
my $agent = $opt{'agent'} // $ENV{'JAWNOS_AGENT'} // '';
die "agent_goodbye: --agent (or JAWNOS_AGENT) is required\n" unless length $agent;
my $display = $opt{'name'} // $agent;
my $message = $opt{'message'}
	// "Signing off: $display is ending this thread. Live claims released, "
	. "leaving teams and the peasantry. Any open tracker jobs are the "
	. "leader's to reassign - nothing was landed by signing off.";
my $dry_run = $opt{'dry-run'} ? 1 : 0;

my $json = JSON::PP->new->canonical(1);
my %summary = (
	agent            => $agent,
	name             => $display,
	dry_run          => $dry_run,
	claims_released  => [],
	claims_seen      => [],
	teams_left       => [],
	leaders_notified => [],
	recipients       => [],
	peasant_removed  => 0,
	errors           => [],
);

sub run_cmd {
	my (@cmd) = @_;
	my $tmp = $ENV{'TMPDIR'} // '/tmp';
	my $out_file = "$tmp/agent_goodbye.$$.out";
	my $err_file = "$tmp/agent_goodbye.$$.err";
	open my $ofh, '>', $out_file or die "agent_goodbye: cannot stage stdout: $!\n";
	open my $efh, '>', $err_file or die "agent_goodbye: cannot stage stderr: $!\n";
	my $code;
	{
		my $pid = fork();
		die "agent_goodbye: fork failed: $!\n" unless defined $pid;
		if (!$pid) {
			open(STDOUT, '>', $out_file) or exit 127;
			open(STDERR, '>', $err_file) or exit 127;
			chdir $root or exit 127;
			exec $^X, @cmd;
			exit 127;
		}
		waitpid $pid, 0;
		$code = $? >> 8;
	}
	close $ofh;
	close $efh;
	my $slurp = sub {
		my ($file) = @_;
		my $text = '';
		if (open my $fh, '<', $file) {
			local $/;
			$text = <$fh> // '';
			close $fh;
			unlink $file;
		}
		$text =~ s/\s+\z//;
		return $text;
	};
	return ($code, $slurp->($out_file), $slurp->($err_file));
}

sub run_json {
	my (@cmd) = @_;
	my ($code, $out, $err) = run_cmd(@cmd);
	my $data;
	if (length $out) {
		$data = eval { $json->decode($out) };
		$data = undef if $@;
	}
	return ($code, $data, $out, $err);
}

sub fail_step {
	my ($step, $code, $out, $err) = @_;
	push @{ $summary{'errors'} },
		{ step => $step, exit => $code + 0, output => substr("$out $err", 0, 500) };
}

sub self_match {
	my ($item) = @_;
	return 0 unless ref $item eq 'HASH';
	return 1 if ($item->{'agent'} // '') eq $agent;
	return 1 if ($item->{'agent_id'} // '') eq $agent;
	return 1 if ($item->{'name'} // '') eq $agent;
	return 1 if ($item->{'agent'} // '') eq $display;
	return 1 if ($item->{'name'} // '') eq $display;
	return 0;
}

# --- claims: release every live claim held by this agent --------------------
{
	my ($code, $data, $out, $err) = run_json('scripts/agent_claim.pl', 'list', '--json', '--agent', $agent);
	my @claims;
	if (ref $data eq 'ARRAY') { @claims = @$data }
	elsif (ref $data eq 'HASH' && ref $data->{'claims'} eq 'ARRAY') { @claims = @{ $data->{'claims'} } }
	elsif (ref $data eq 'HASH' && ref $data->{'active'} eq 'ARRAY') { @claims = @{ $data->{'active'} } }
	my @mine = grep { self_match($_) } @claims;
	foreach my $claim (@mine) {
		my $id = ref $claim eq 'HASH' ? ($claim->{'id'} // '') : '';
		push @{ $summary{'claims_seen'} }, length $id ? $id : '?';
		next if $dry_run;
		my @cmd = ('scripts/agent_claim.pl', 'release', '--json', '--agent', $agent);
		push @cmd, '--id', $id if length $id;
		my ($rc, $rout, $rerr) = run_cmd(@cmd);
		if ($rc) { fail_step('claim_release', $rc, $rout, $rerr) }
		else { push @{ $summary{'claims_released'} }, length $id ? $id : 'all' }
	}
}

# --- teams: goodbye to each leader, then leave the roster -------------------
{
	my ($code, $data, $out, $err) = run_json('scripts/agent_teams.pl', 'list', '--json');
	my @teams;
	if (ref $data eq 'ARRAY') { @teams = @$data }
	elsif (ref $data eq 'HASH' && ref $data->{'teams'} eq 'ARRAY') { @teams = @{ $data->{'teams'} } }
	foreach my $team (@teams) {
		next unless ref $team eq 'HASH';
		my $tid = $team->{'id'} // $team->{'team_id'} // '';
		next unless length $tid;
		my @members;
		{
			my ($rc, $rdata) = run_json('scripts/agent_teams.pl', 'roster', '--id', $tid, '--json');
			my $node = ref $rdata eq 'HASH' && ref $rdata->{'team'} eq 'HASH'
				? $rdata->{'team'} : $rdata;
			foreach my $key (qw(members roster)) {
				my $m = ref $node eq 'HASH' ? $node->{$key} : undef;
				if (ref $m eq 'ARRAY') { push @members, @$m }
				elsif (ref $m eq 'HASH') { push @members, values %$m }
			}
		}
		foreach my $key (qw(members roster)) {
			push @members, @{ $team->{$key} } if ref $team->{$key} eq 'ARRAY';
		}
		my $is_member = grep { self_match($_) || (!ref $_ && ("$_" eq $agent || "$_" eq $display)) } @members;
		next unless $is_member;
		push @{ $summary{'teams_left'} }, $tid;
		my $leader = $team->{'leader'} // '';
		$leader = $leader->{'agent'} // $leader->{'name'} // '' if ref $leader eq 'HASH';
		if (length $leader && "$leader" ne $agent && "$leader" ne $display) {
			push @{ $summary{'leaders_notified'} }, "$tid:$leader";
			if (!$dry_run) {
				my ($rc, $sout, $serr) = run_cmd('scripts/agent_teams.pl', 'send',
					'--id', $tid, '--to', "$leader", '--from', $agent,
					'--type', 'note', '--text', $message, '--json');
				fail_step('team_goodbye', $rc, $sout, $serr) if $rc;
			}
		}
		next if $dry_run;
		my ($rc, $rout, $rerr) = run_cmd('scripts/agent_teams.pl', 'remove',
			'--id', $tid, '--agent', $agent, '--json');
		fail_step('team_leave', $rc, $rout, $rerr) if $rc;
	}
}

# --- explicit recipients ------------------------------------------------------
if (defined $opt{'to'} && length $opt{'to'}) {
	foreach my $to (grep { length } split /,/, $opt{'to'}) {
		push @{ $summary{'recipients'} }, $to;
		next if $dry_run;
		my ($rc, $out, $err) = run_cmd('scripts/agent_claim.pl', 'message',
			'--json', '--to', $to, '--text', $message, '--priority', 'high',
			'--agent', $agent);
		fail_step('message', $rc, $out, $err) if $rc;
	}
}

# --- peasantry ------------------------------------------------------------------
{
	my ($code, $data, $out, $err) = run_json('scripts/agent_teams.pl', 'peasant', 'list', '--json');
	my @pool;
	if (ref $data eq 'ARRAY') { @pool = @$data }
	elsif (ref $data eq 'HASH' && ref $data->{'peasantry'} eq 'ARRAY') { @pool = @{ $data->{'peasantry'} } }
	elsif (ref $data eq 'HASH' && ref $data->{'peasants'} eq 'ARRAY') { @pool = @{ $data->{'peasants'} } }
	my $found = grep { self_match($_) } @pool;
	if ($found) {
		if (!$dry_run) {
			# A busy peasant must be returned to the pool before it can
			# be removed; return first, then remove.
			my ($rc1, $out1, $err1) = run_cmd('scripts/agent_teams.pl', 'peasant', 'return',
				'--agent', $agent, '--json');
			fail_step('peasant_return', $rc1, $out1, $err1) if $rc1;
			my ($rc, $pout, $perr) = run_cmd('scripts/agent_teams.pl', 'peasant', 'remove',
				'--agent', $agent, '--json');
			if ($rc) { fail_step('peasant_remove', $rc, $pout, $perr) }
			else { $summary{'peasant_removed'} = 1 }
		}
		else { $summary{'peasant_removed'} = 1 }
	}
}

$summary{'ok'} = @{ $summary{'errors'} } ? 0 : 1;
print $json->encode(\%summary), "\n";
exit($summary{'ok'} ? 0 : 1);
