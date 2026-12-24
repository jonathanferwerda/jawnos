# tests-for: lib/JawnOS/Domain/Run.pm
# covers:    restart_request gives a bounded, fail-open grace while a peer pull/merge holds the remote_upgrade marker, and always writes the restart status line.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use JawnOSTest;

# restart_request() writes the fire-and-forget "restart: <reason>" status line.
# While a peer pull / tree merge / remote deploy holds the remote_upgrade marker
# it gives a short bounded grace, but it must ALWAYS write the line: an
# unreadable lock state or an overrunning bound can never strand a restart.

my $dir = tempdir(CLEANUP => 1);
# Test/ops seam: never let a unit run write a restart request at the live path.
$ENV{JAWNOS_RESTART_STATUS_FILE} = "$dir/status";
$ENV{JAWNOS_RESTART_GRACE_S} = '5';

my $lock = { busy => 0 };
my $lock_dies = 0;

local *subs::remote_upgrade_lock_state = sub {
	die "no database" if $lock_dies;
	return $lock;
};

sub status_text {
	my ($p) = @_;
	$p ||= "$dir/status";
	open my $fh, '<', $p or return undef;
	local $/;
	my $c = <$fh>;
	close $fh;
	return $c;
}

# Case 1: no pull busy -> the status line is written at once.
$lock = { busy => 0 };
$lock_dies = 0;
my $line = subs::restart_request('v9 - unit');
is($line, 'restart: v9 - unit', 'returns the restart status line');
like(status_text(), qr/^restart: v9 - unit$/, 'writes the restart reason to the status file');

# Case 2: the lock state throws (half-seeded DB) -> fail OPEN, still write, no die.
$lock_dies = 1;
my $ok = eval { subs::restart_request('after db hiccup'); 1 };
ok($ok, 'restart_request survives an unreadable lock state') or diag($@);
like(status_text(), qr/^restart: after db hiccup/, 'fail-open restart line is still written');
$lock_dies = 0;

# Case 3: pull busy for the whole bound -> wait the grace, then write anyway.
$lock = { busy => 1 };
$ENV{JAWNOS_RESTART_GRACE_S} = '1';   # ~1s real sleep for the test
my $t0 = time();
$line = subs::restart_request('peer self_deploy');
my $waited = time() - $t0;
like(status_text(), qr/^restart: peer self_deploy/, 'restart line written after the grace bound');
ok($waited >= 1, 'gave the busy pull a bounded grace before restarting');
is($line, 'restart: peer self_deploy', 'returns the deferred restart line');

done_testing();
