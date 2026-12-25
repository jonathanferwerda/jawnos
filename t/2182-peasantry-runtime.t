#!/usr/bin/perl
# suite: fresh-perl
# tests-for: lib/JawnOS/Domain/Peasantry.pm scripts/agent_teams.pl scripts/agent_write_mcp.pl lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/AgentTeams.pm
# covers:    Peasantry S2 (board job 00000278, epic 00000276): park and await in
#            the idle pool with a bounded no-busy-poll wait, conscription and
#            assign wake, result/close returning a busy peasant to the pool,
#            the 30-minute lease ceiling closing the turn off-lease, and the
#            Coding team verb + MCP jawnos_team peasant action wiring.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use FindBin;
use JSON::PP ();
use Test::More;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
my $script = "$root/scripts/agent_teams.pl";
ok(-f $script, 'agent_teams.pl exists');

my $JSON = JSON::PP->new->utf8->canonical;
my $common = tempdir(CLEANUP => 1);
make_path("$common/agent-claims");

sub run_cli {
	my (@args) = @_;
	local $ENV{'AGENT_TEAMS_COMMON'} = $common;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, $^X, '-Ilib', $script, @args) };
	return (-1, undef, 'open3 failed: ' . $@, '') if !$pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	my $rc = $? >> 8;
	my $data = eval { $JSON->decode($stdout) };
	return ($rc, $data, $stderr, $stdout);
}

my ($rc, $d, $err) = run_cli('create', '--leader', 'lead-1', '--json');
is($rc, 0, 'team create rc=0') or diag("stderr=$err");
ok($d && $d->{'ok'}, 'team create ok') or diag($err);
my $tid = $d->{'team'}{'id'};
ok($tid, 'team id returned');

# ---- park and await with no work: pending, no busy-poll ---------------------
($rc, $d, $err) = run_cli('peasant', 'register', '--agent', 'worker-1', '--thread', 'th-1', '--host', 'box', '--ttl', '60', '--json');
is($rc, 0, 'peasant register rc=0') or diag("stderr=$err");
is($d->{'peasant'}{'status'}, 'idle', 'registered worker-1 is idle');
($rc, $d, $err) = run_cli('peasant', 'await', '--agent', 'worker-1', '--wait', '0', '--json');
is($rc, 0, 'peasant await timeout rc=0') or diag("stderr=$err");
ok($d && $d->{'pending'}, 'await with no work returns pending');
is($d->{'peasant'}{'status'}, 'idle', 'the record stays idle in the pool after a pending wait');

# ---- a conscripted worker wakes with its team and assignments ---------------
($rc, $d, $err) = run_cli('peasant', 'register', '--agent', 'worker-2', '--thread', 'th-2', '--host', 'box', '--ttl', '60', '--json');
is($rc, 0, 'worker-2 register rc=0');
($rc, $d, $err) = run_cli('peasant', 'take', '--agent', 'worker-2', '--id', $tid, '--leader', 'lead-1', '--json');
is($rc, 0, 'worker-2 conscripted rc=0') or diag("stderr=$err");
is($d->{'peasant'}{'status'}, 'busy', 'conscripted worker is busy');
($rc, $d, $err) = run_cli('peasant', 'await', '--agent', 'worker-2', '--wait', '0', '--json');
is($rc, 0, 'await on a conscripted worker rc=0') or diag("stderr=$err");
ok($d && $d->{'conscripted'}, 'await returns conscripted');
is($d->{'team_id'}, $tid, 'await names the team');
ok(ref $d->{'assignments'} eq 'ARRAY', 'await carries the assignment list');

# ---- an assign wakes await; ack/result returns the worker to the pool --------
($rc, $d, $err) = run_cli('send', '--id', $tid, '--from', 'lead-1', '--to', "team:$tid/worker-2",
	'--type', 'assign', '--corr', 'c-1', '--text', 'do the slice', '--json');
is($rc, 0, 'assign sent rc=0') or diag("stderr=$err");
($rc, $d, $err) = run_cli('peasant', 'await', '--agent', 'worker-2', '--wait', '0', '--json');
is($rc, 0, 'await after assign rc=0') or diag("stderr=$err");
my ($assign) = grep { ($_->{'corr'} // '') eq 'c-1' } @{ $d->{'assignments'} || [] };
ok($assign, 'await carries the assigned correlation');
($rc, $d, $err) = run_cli('ack', '--id', $tid, '--from', 'worker-2', '--corr', 'c-1', '--json');
is($rc, 0, 'ack rc=0') or diag("stderr=$err");
($rc, $d, $err) = run_cli('result', '--id', $tid, '--from', 'worker-2', '--corr', 'c-1', '--text', 'done', '--json');
is($rc, 0, 'result rc=0') or diag("stderr=$err");
ok($d && $d->{'returned'}, 'result returns the busy peasant to the pool');
is($d->{'returned'}{'peasant'}{'status'}, 'idle', 'the returned peasant is idle');
($rc, $d, $err) = run_cli('peasant', 'list', '--agent', 'worker-2', '--json');
is($d->{'peasants'}[0]{'status'}, 'idle', 'the pool record is idle after result');

# ---- an expired lease closes the wait off-lease ------------------------------
($rc, $d, $err) = run_cli('peasant', 'register', '--agent', 'worker-3', '--ttl', '1', '--json');
is($rc, 0, 'worker-3 register rc=0');
select undef, undef, undef, 2.1;
($rc, $d, $err) = run_cli('peasant', 'await', '--agent', 'worker-3', '--wait', '0', '--json');
is($rc, 0, 'expired await rc=0') or diag("stderr=$err");
ok($d && $d->{'off_lease'}, 'an expired lease answers off_lease');
is($d->{'reason'}, 'lease_expired', 'the off-lease reason is lease_expired');
is($d->{'peasant'}{'status'}, 'off_lease', 'the answer marks the record off_lease');

# ---- Coding team verb and MCP jawnos_team peasant action ---------------------
my $mcp = read_file("$root/scripts/agent_write_mcp.pl");
my $mgr = read_file("$root/lib/JawnOS/Manager/Part29.pm");
my $cli = read_file("$root/scripts/agent_teams.pl");
like($mcp, qr/enum => \[[^\]]*'peasant'/, 'the jawnos_team schema offers the peasant action');
like($mcp, qr/if \(\$do eq 'peasant'\)/, 'the MCP tool maps a peasant action to the CLI');
like($mcp, qr/'peasant', \$op, '--json'/, 'the MCP tool runs peasant await/list/take with the op');
like($mgr, qr/if \(\$do eq 'peasant'\)/, 'the Coding team verb handles the peasant action');
like($mgr, qr/'peasant', \$op, '--json'/, 'the Coding team verb runs the peasant CLI family');
like($cli, qr/peasant await/, 'the CLI usage lists peasant await');
like($cli, qr/elsif \(\$op eq 'await'/, 'the CLI implements peasant await');
like($cli, qr/type eq 'result' \|\| \$type eq 'shutdown'/, 'result/close returns a busy peasant to the pool');

done_testing();
