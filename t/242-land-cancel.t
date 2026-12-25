# tests-for: scripts/land_cancel.pl scripts/land_lib.pl
#
# Withdrawing a live landing ticket. land_cancel.pl marks a queued/running
# ticket terminal (state superseded, result.reason_class cancelled) through
# LandQueue's atomic writers and logs the terminal event. It is idempotent on
# an already-terminal ticket, protects a running ticket unless --force, and
# exits non-zero for an unknown ticket. The queue dir is overridden to a temp
# directory so the test never touches the real .git/land-queue.

use strict;
use warnings;

use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();

my $scripts = "$FindBin::Bin/../scripts";
require "$scripts/land_lib.pl";

my $tmp = tempdir(CLEANUP => 1);
my $dir = LandQueue::queue_dir($tmp);    # $tmp/land-queue
ok(-d $dir, 'temp queue dir created');

sub write_ticket {
	my (%over) = @_;
	my $id = $over{'id'} // LandQueue::next_id($dir);
	my $t = {
		id           => $id,
		branch       => 'agent/test-cancel',
		state        => 'queued',
		pid          => 0,
		submitted_at => time,
		agent        => 'tester',
		sha          => '0123456789abcdef0123456789abcdef01234567',
		worktree     => '/tmp/fake-wt',
		%over,
	};
	LandQueue::write_ticket($dir, $t);
	return ($id, $t);
}

sub run_cancel {
	my (@args) = @_;
	my @cmd = ($^X, "$scripts/land_cancel.pl", '--queue-dir', $dir, @args);
	my $cmd = join(' ', map { /\s/ ? qq{"$_"} : $_ } @cmd);
	my $out = `$cmd 2>&1`;
	return (($? >> 8), $out);
}

# 1. A queued ticket cancels cleanly and is terminal + logged.
my ($id) = write_ticket();
my ($rc, $out) = run_cancel('--ticket', $id, '--reason', 'cancel-test', '--agent', 'tester');
is($rc, 0, 'cancel exits 0') or diag($out);
like($out, qr/cancelled ticket \Q$id\E/i, 'prints cancellation');
my $after = LandQueue::ticket_by_id($dir, $id);
is($after->{state}, 'superseded', 'ticket state is terminal superseded');
is($after->{result}{reason_class}, 'cancelled', 'result reason_class is cancelled');
is($after->{result}{message}, 'cancel-test', 'reason message stored');
is($after->{result}{cancelled_by}, 'tester', 'cancelled_by stored');
my $log = do {
	local $/;
	open(my $fh, '<', "$dir/land.jsonl") or die "land.jsonl: $!";
	<$fh>;
};
like($log, qr/"event":"superseded"/, 'superseded event appended to the log');
like($log, qr/"reason_class":"cancelled"/, 'cancel reason_class in the event log');

# 2. Cancelling an already-terminal ticket is an idempotent no-op, exit 0.
my ($rc2, $out2) = run_cancel('--ticket', $id);
is($rc2, 0, 'second cancel exits 0');
like($out2, qr/already terminal/i, 'reports the ticket is already terminal');

# 3. A running ticket is protected without --force, and force withdraws it.
my ($rid) = write_ticket(state => 'running', pid => 42424, branch => 'agent/test-running');
my ($rc3, $out3) = run_cancel('--ticket', $rid, '--reason', 'stop');
isnt($rc3, 0, 'running cancel without --force is non-zero');
like($out3, qr/running/i, 'warns the ticket is running');
is(LandQueue::ticket_by_id($dir, $rid)->{state}, 'running', 'running ticket left untouched without force');

my ($rc4, $out4) = run_cancel('--ticket', $rid, '--force', '--reason', 'stop', '--agent', 'tester');
is($rc4, 0, 'force cancel exits 0') or diag($out4);
is(LandQueue::ticket_by_id($dir, $rid)->{state}, 'superseded', 'force-cancelled running ticket is terminal');

# 4. Unknown ticket / bad selector is a non-zero usage/no-ticket error.
my ($rc5, $out5) = run_cancel('--ticket', '99999999');
isnt($rc5, 0, 'unknown ticket exits non-zero');
like($out5, qr/no ticket/i, 'prints no ticket message');

done_testing();
