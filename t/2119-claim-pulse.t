#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/ClaimPulse.pm scripts/agent_claim.pl scripts/agent_write_mcp.pl scripts/land_lib.pl scripts/land_enqueue.pl scripts/land_coordinator.pl scripts/land_status.pl lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Intelligence.pm docs/AGENTS-concurrency.md docs/agent-write-mcp.md
# covers:    the claim board's heartbeat/lease rules: claim sets phase working and
#            pulses, agent_claim.pl pulse moves a claim to the slow landing lease
#            (and a stopped pulse goes stale at the lease, not the 12h hard TTL),
#            prune removes a pulse-stale claim, and the MCP server pulses the
#            calling thread's claim on every tool call
# suite: fresh-perl

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $JSON = JSON::PP->new->utf8;
my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;

require "$root/lib/JawnOS/Domain/ClaimPulse.pm";

# --- the pure module's lease rules ------------------------------------------
my $now = 1_800_000_000;
my $fresh = { phase => 'working', pulse => $now - 30, updated => $now - 100, lease_ttl => 600 };
my $st = subs::claim_pulse_state($fresh, $now, 12 * 3600);
is($st->{'stale'}, 0, 'a freshly pulsed working claim is live');
is($st->{'phase'}, 'working', 'the phase reads working');
is($st->{'lease_ttl'}, 600, 'the working lease default is 600s');
is($st->{'lease_remaining'}, 570, 'the remaining lease counts from the pulse');

my $old_pulse = { phase => 'working', pulse => $now - 601, updated => $now - 700, lease_ttl => 600 };
$st = subs::claim_pulse_state($old_pulse, $now, 12 * 3600);
is($st->{'stale'}, 1, 'a working claim whose pulse stopped past its lease is stale');
is($st->{'kind'}, 'pulse', 'the slow gone-pulse state is named pulse');
like($st->{'reason'}, qr/no pulse for .* over lease 10m \(phase working\)/, 'the reason names the lease and phase');

my $landing = { phase => 'landing', pulse => $now - 700, updated => $now - 800, lease_ttl => 3600 };
$st = subs::claim_pulse_state($landing, $now, 12 * 3600);
is($st->{'stale'}, 0, 'the landing phase has a slower lease (700s < 3600s)');
is($st->{'lease_ttl'}, 3600, 'the landing lease default is 3600s');

my $legacy = { updated => $now - 3600 };
$st = subs::claim_pulse_state($legacy, $now, 12 * 3600);
is($st->{'stale'}, 0, 'a legacy claim with no pulse keeps the TTL-only rule');
is($st->{'lease_ttl'}, undef, 'a legacy claim has no lease to expire');

my $hard = { phase => 'landing', pulse => $now - 10, updated => $now - (13 * 3600), lease_ttl => 3600 };
$st = subs::claim_pulse_state($hard, $now, 12 * 3600);
is($st->{'stale'}, 1, 'the 12h hard TTL still caps a claim that keeps pulsing');
is($st->{'kind'}, 'ttl', 'and the stale kind is ttl');

is(subs::claim_pulse_lease_default('working'), 600, 'lease_default working');
is(subs::claim_pulse_lease_default('landing'), 3600, 'lease_default landing');
is(subs::claim_pulse_phase_ok('working'), 1, 'working is a phase');
is(subs::claim_pulse_phase_ok('nope'), 0, 'an unknown phase is refused');

# --- the CLI: claim pulses, pulse moves phase/lease, prune removes stale -----
sub sh {
	delete local @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	delete local $ENV{'JAWNOS_CLAIM_TTL'};
	delete local $ENV{'JAWNOS_AGENT'};
	my @cmd = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = open3($in, $out, $err, @cmd);
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $o . $e);
}

sub git {
	my ($dir, @args) = @_;
	my ($code, $out) = sh('git', '-C', $dir, @args);
	$out =~ s/\s+$//;
	return ($code, $out);
}

sub claim_cmd {
	my ($dir, @args) = @_;
	my $cwd = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my ($code, $out) = sh($^X, "$root/scripts/agent_claim.pl", @args);
	chdir $cwd or die "chdir $cwd: $!";
	return ($code, $out);
}

sub jfile {
	my ($path) = @_;
	my $text = read_file($path);
	return eval { $JSON->decode($text) };
}

my $tmp = tempdir(CLEANUP => 1);
my $repo = "$tmp/repo";
make_path($repo);
is((sh('git', 'init', '-q', '-b', 'working', $repo))[0], 0, 'fixture repo initialised');
git($repo, 'config', 'user.email', 'claim@example.invalid');
git($repo, 'config', 'user.name',  'claim pulse test');
write_file("$repo/README", "base\n");
git($repo, 'add', '.');
git($repo, 'commit', '-q', '-m', 'base');
is((git($repo, 'worktree', 'add', '-q', "$repo/.worktrees/one", '-b', 'agent/one'))[0], 0, 'fixture worktree one');
my $one = "$repo/.worktrees/one";
my $claims = "$repo/.git/agent-claims";

my ($rc, $out) = claim_cmd($one, 'claim', '--goal', 'pulse task', '--paths', 'lib/Pulse.pm', '--agent', 'agent-a');
is($rc, 0, 'claim succeeds');
like($out, qr/phase: working/, 'claim prints the working phase');
my $c1_text = read_file("$claims/00000001.json");
my $c1 = eval { $JSON->decode($c1_text) };
is($c1->{'phase'}, 'working', 'claim records phase working');
is($c1->{'lease_ttl'}, 600, 'claim records the working lease');
ok(defined $c1->{'pulse'} && $c1->{'pulse'} > 0, 'claim starts the pulse');
is($c1->{'pulse_count'}, 1, 'claim counts its first pulse');

# A pulse from the worktree refreshes pulse without moving updated (no board
# signature churn), and the slow landing phase widens the lease.
($rc, $out) = claim_cmd($one, 'pulse', '--phase', 'landing', '--tool', 'land_enqueue', '--agent', 'agent-a');
is($rc, 0, 'pulse --phase landing succeeds') or diag($out);
like($out, qr/phase landing \(lease 1h\)/, 'pulse reports the landing lease');
my $c2 = jfile("$claims/00000001.json");
is($c2->{'phase'}, 'landing', 'phase moved to landing');
is($c2->{'lease_ttl'}, 3600, 'landing lease is 3600s');
is($c2->{'pulse_count'}, 2, 'the pulse was counted');
is($c2->{'last_pulse_tool'}, 'land_enqueue', 'the pulse records its tool');
is($c2->{'updated'}, $c2->{'phase_changed'}, 'a phase change moves updated');

($rc, $out) = claim_cmd($one, 'pulse', '--tool', 'jawnos_read', '--agent', 'agent-a');
is($rc, 0, 'a same-phase pulse succeeds');
my $c3 = jfile("$claims/00000001.json");
is($c3->{'pulse_count'}, 3, 'the same-phase pulse is counted');
is($c3->{'updated'}, $c2->{'updated'}, 'a same-phase pulse leaves updated alone (no board churn)');
is($c3->{'last_pulse_tool'}, 'jawnos_read', 'the pulse tool updates');

($rc, $out) = claim_cmd($one, 'pulse', '--phase', 'nope', '--agent', 'agent-a');
is($rc, 2, 'an unknown phase is a usage error');
like($out, qr/phase must be working, landing, blocked or review/, 'the error names the phases');
($rc, $out) = claim_cmd($one, 'pulse', '--lease', 'abc', '--agent', 'agent-a');
is($rc, 2, 'a non-numeric lease is a usage error');

# Another agent cannot silently pulse this worktree's claim.
($rc, $out) = claim_cmd($one, 'pulse', '--agent', 'agent-b');
is($rc, 1, 'another agent pulsing this worktree is refused');
like($out, qr/claimed by agent-a/, 'the refusal names the holder');

# A stopped pulse is stale at the lease, not at the 12h hard TTL.
my $stopped = jfile("$claims/00000001.json");
$stopped->{'phase'} = 'working';
$stopped->{'lease_ttl'} = 600;
$stopped->{'pulse'} = time() - 700;
$stopped->{'updated'} = time() - 800;
write_file("$claims/00000001.json", JSON::PP->new->utf8->canonical->pretty->encode($stopped));
($rc, $out) = claim_cmd($repo, 'list', '--json');
my $lj = $JSON->decode($out);
is(scalar(@{ $lj->{'claims'} }), 0, 'a stopped-pulse claim is not active');
is(scalar(@{ $lj->{'stale'} }), 1, 'it is listed stale');
like($lj->{'stale'}[0]{'stale_reason'}, qr/no pulse for .* over lease/, 'the stale reason names the stopped pulse');
is($lj->{'stale'}[0]{'pulse_stale'}, 1, 'the row carries pulse_stale');

# A fresh pulse brings it back and list carries the phase/lease fields.
($rc, $out) = claim_cmd($one, 'pulse', '--phase', 'working', '--agent', 'agent-a');
is($rc, 0, 'pulsing a stale claim revives it');
($rc, $out) = claim_cmd($repo, 'list', '--json');
$lj = $JSON->decode($out);
is(scalar(@{ $lj->{'claims'} }), 1, 'the revived claim is active again');
is($lj->{'claims'}[0]{'phase'}, 'working', 'the board row carries the phase');
is($lj->{'claims'}[0]{'lease_ttl'}, 600, 'the board row carries the lease');
ok($lj->{'claims'}[0]{'lease_remaining'} > 0, 'the board row carries the remaining lease');

# A legacy claim (no pulse, no lease_ttl) has no lease fields on the board row.
{
	my $raw = read_file("$claims/00000001.json");
	my $c = $JSON->decode($raw);
	my $legacy = { id => '00000009', agent => 'agent-old', task => 'legacy', goal => 'old work',
		paths => [ 'lib/Old.pm' ], worktree => $one, branch => 'agent/one',
		started => time() - 60, updated => time() - 60, shared => 0, exclusive => 0 };
	write_file("$claims/00000009.json", JSON::PP->new->utf8->canonical->pretty->encode($legacy));
	my ($lrc, $lout) = claim_cmd($repo, 'list', '--json');
	my $lj2 = $JSON->decode($lout);
	my ($lrow) = grep { ($_->{'id'} // '') eq '00000009' } @{ $lj2->{'claims'} };
	ok($lrow, 'the legacy claim is listed active (TTL-only rule)');
	is($lrow->{'phase'}, '', 'a legacy claim carries no phase');
	ok(!exists $lrow->{'lease_ttl'} || !defined $lrow->{'lease_ttl'},
		'a legacy claim carries no lease');
	unlink "$claims/00000009.json";
}

# Prune removes a pulse-stale claim.
$stopped = jfile("$claims/00000001.json");
$stopped->{'pulse'} = time() - 700;
$stopped->{'updated'} = time() - 800;
write_file("$claims/00000001.json", JSON::PP->new->utf8->canonical->pretty->encode($stopped));
($rc, $out) = claim_cmd($repo, 'prune');
is($rc, 0, 'prune runs');
like($out, qr/pruned 00000001/, 'prune removes the pulse-stale claim');
ok(!-f "$claims/00000001.json", 'the pulse-stale claim file is gone');

# --- land_lib's landing pulse helper ----------------------------------------
require "$root/scripts/land_lib.pl";
($rc, $out) = claim_cmd($one, 'claim', '--goal', 'landing task', '--paths', 'lib/Ship.pm', '--agent', 'agent-a');
is($rc, 0, 'claim for the landing helper') or diag($out);
my $common = "$repo/.git";
is(LandQueue::claim_worktree_pulse($common, $one, phase => 'landing', tool => 'land_enqueue',
	ticket => '00000042'), 1, 'the landing helper pulses the worktree claim');
my $lc = jfile("$claims/00000001.json");
is($lc->{'phase'}, 'landing', 'the landing helper sets phase landing');
is($lc->{'lease_ttl'}, 3600, 'with the slow landing lease');
is($lc->{'ticket'}, '00000042', 'and records the ticket');
is(LandQueue::claim_worktree_pulse($common, "$tmp/not-a-worktree", phase => 'landing'), 0,
	'a worktree with no claim is a no-op');
my @swept = LandQueue::claim_sweep_stale($common);
is(scalar(grep { $_->{'id'} eq '00000001' } @swept), 0, 'a live landing claim is not swept');
($rc, $out) = claim_cmd($one, 'release');
is($rc, 0, 'release the worktree claim');

# --- the MCP server pulses the thread's claim on a tool call -----------------
{
	my $mrepo = "$tmp/mcp";
	make_path("$mrepo/scripts", "$mrepo/lib/JawnOS/Domain");
	write_file("$mrepo/.gitignore", "/.worktrees/\n.shots/\n");
	write_file("$mrepo/README", "fixture\n");
	for my $name (qw(agent_write_mcp.pl agent_claim.pl)) {
		copy("$root/scripts/$name", "$mrepo/scripts/$name") or die "copy $name: $!";
		chmod(0755, "$mrepo/scripts/$name");
	}
	for my $mod (qw(PrivacyFilter.pm ClaimMessages.pm ClaimPulse.pm)) {
		copy("$root/lib/JawnOS/Domain/$mod", "$mrepo/lib/JawnOS/Domain/$mod")
			or die "copy $mod: $!";
	}
	my $old = getcwd();
	chdir $mrepo or die $!;
	is(system({ $git } $git, 'init', '-q') >> 8, 0, 'mcp fixture repo');
	system({ $git } $git, 'config', 'user.email', 'claim@example.invalid');
	system({ $git } $git, 'config', 'user.name', 'claim pulse test');
	system({ $git } $git, 'checkout', '-q', '-b', 'working');
	system({ $git } $git, 'add', '.');
	system({ $git } $git, 'commit', '-q', '-m', 'seed');
	system({ $git } $git, 'worktree', 'add', '-q', "$mrepo/.worktrees/task", '-b', 'agent/task');
	chdir $old or die $!;

	my @msgs;
	my $run_mcp = sub {
		my (@req) = @_;
		my $in = gensym();
		my $out = gensym();
		my $err = gensym();
		my $pid = open3($in, $out, $err, '/bin/sh', '-c', 'JAWNOS_CLAIM_PULSE_SECONDS=0 exec "$0" "$@"',
			$^X, "$mrepo/scripts/agent_write_mcp.pl");
		binmode($in, ':raw');
		for my $r (@req) {
			print $in $JSON->encode($r), "\n";
		}
		close $in;
		local $/;
		my $o = <$out> // '';
		my $e = <$err> // '';
		waitpid($pid, 0);
		my @m = grep { length } map { eval { JSON::PP->new->utf8->decode($_) } } split /\n/, $o;
		return ($? >> 8, \@m, $e);
	};
	my $call = sub {
		my ($id, $name, $args) = @_;
		return { jsonrpc => '2.0', id => $id, method => 'tools/call',
			params => { name => $name, arguments => $args } };
	};
	# Two sessions so the list/time calls come after the claim write (calls
	# within one session may run on worker threads in any order).
	my ($mrc, $mres, $merr) = $run_mcp->(
		{ jsonrpc => '2.0', id => 0, method => 'initialize',
			params => { protocolVersion => '2024-11-05', clientInfo => { name => 'zed' } } },
		$call->(1, 'jawnos_claim', {
			action => 'claim', goal => 'mcp pulse task', paths => [ 'lib/McpPulse.pm' ],
			worktree => 'task', scope => 'pulsetestscope01',
		}),
	);
	is($mrc, 0, 'mcp pulse session exits 0') or diag($merr // '');
	my $mclaims = "$mrepo/.git/agent-claims";
	my @files = glob("$mclaims/*.json");
	is(scalar(@files), 1, 'the MCP claim was written') or diag("files: @files");
	($mrc, $mres, $merr) = $run_mcp->(
		{ jsonrpc => '2.0', id => 0, method => 'initialize',
			params => { protocolVersion => '2024-11-05', clientInfo => { name => 'zed' } } },
		$call->(2, 'jawnos_claims', { action => 'list', worktree => 'task', scope => 'pulsetestscope01' }),
		$call->(3, 'jawnos_time', { scope => 'pulsetestscope01' }),
	);
	is($mrc, 0, 'mcp pulse second session exits 0') or diag($merr // '');
	my $mc = jfile($files[0]);
	is($mc->{'phase'}, 'working', 'the MCP claim starts in the working phase');
	ok(($mc->{'pulse_count'} // 0) >= 2, 'a later tool call with the same scope pulsed the claim')
		or diag('pulse_count=' . ($mc->{'pulse_count'} // 'null'));
}

done_testing;
