# tests-for: engine/crates/jawnql-service/src/transport.rs scripts/jawnql_usability.pl
# covers:    job 00001353 - jawnqld serves a second client while one idle session
#            is open. Starts a real jawnqld on a temp encrypted store and holds
#            one DBI JawnQL handle (connect + jawnql_status) while opening a
#            second client over the same socket; both sessions must answer
#            status at once and the first client must keep working afterwards.
#            Skipped when no jawnqld binary is built or staged on this host.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../lib", "t/lib";
use Test::More;
use Time::HiRes qw(time sleep);

my $root = abs_path("$FindBin::Bin/..");

sub find_bin {
	my ($name, $env) = @_;
	return $ENV{$env} if defined $env && defined $ENV{$env} && length $ENV{$env} && -x $ENV{$env};
	for my $c ("$root/perl/jawnql/$name", "$root/engine/target/release/$name", "$root/engine/target/debug/$name") {
		return $c if -f $c && -x $c;
	}
	return undef;
}

my $daemon = find_bin('jawnqld', 'JAWNQLD_BIN');
plan skip_all => 'no jawnqld binary on this host (build jawnqld or stage perl/jawnql/jawnqld)' unless $daemon;
require DBI;

my $dir = tempdir('jawnql-concurrent-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $db = "$dir/concurrent.jawnql";
my $sock = "$dir/jawnqld.sock";
my $key = join('', map { sprintf('%02x', int(rand(256))) } 1 .. 32);
my $out = "$dir/daemon.out";
my $err = "$dir/daemon.err";

my $pid = fork();
die "fork: $!" unless defined $pid;
if (!$pid) {
	open STDOUT, '>', $out or exit 127;
	open STDERR, '>', $err or exit 127;
	exec($daemon, '--db', $db, '--key-hex', $key, '--socket', $sock,
		'--device-class', 'leaf', '--json');
	exit 127;
}

my $deadline = time() + 6;
my $up = 0;
while (time() < $deadline) {
	if (-S $sock) { $up = 1; last }
	my $r = waitpid($pid, 1);
	last if $r == $pid || $r == -1;
	sleep 0.05;
}
ok($up, 'jawnqld bound its socket');
unless ($up) {
	kill 'KILL', $pid;
	waitpid($pid, 0);
	done_testing();
	exit 1;
}

sub bounded {
	my ($seconds, $fn) = @_;
	my $ok = eval {
		local $SIG{ALRM} = sub { die "timed out after ${seconds}s\n" };
		alarm $seconds;
		my $out = $fn->();
		alarm 0;
		return $out;
	};
	alarm 0;
	my $out = $ok;
	return (undef, $@ || 'timed out') unless defined $out || !$@;
	return ($ok, undef);
}

# Client A connects, authenticates (DBI connect does the Hello) and stays
# idle with its session open - no further frames are sent.
my ($a, $aerr) = bounded(6, sub {
	return DBI->connect("dbi:JawnQL:socket=$sock", '', '', { RaiseError => 1, PrintError => 0 });
});
ok($a, 'first client connects') or diag($aerr);

my ($status_a, $saerr);
($status_a, $saerr) = bounded(6, sub { $a ? $a->func('jawnql_status') : undef });
ok(ref $status_a eq 'HASH', 'first client reads status while holding its session') or diag($saerr);

# Client B must be answered while A stays idle.
my ($b, $berr) = bounded(6, sub {
	return DBI->connect("dbi:JawnQL:socket=$sock", '', '', { RaiseError => 1, PrintError => 0 });
});
ok($b, 'second client connects while the first session is idle') or diag($berr);

my ($status_b, $sberr);
($status_b, $sberr) = bounded(6, sub { $b ? $b->func('jawnql_status') : undef });
ok(ref $status_b eq 'HASH', 'second client gets status while the first session is open') or diag($sberr);
cmp_ok(($status_b->{'sessions'} // 0), '>=', 2, 'both sessions are open at once');

# The first client still works afterwards.
my ($again, $agerr);
($again, $agerr) = bounded(6, sub { $a ? $a->func('jawnql_status') : undef });
ok(ref $again eq 'HASH', 'first client still answers after the second connected') or diag($agerr);

eval { $b->disconnect } if $b;
eval { $a->disconnect } if $a;
kill 'TERM', $pid;
my $stop = time() + 5;
while (time() < $stop) {
	my $r = waitpid($pid, 1);
	last if $r == $pid || $r == -1;
	sleep 0.05;
}
kill 'KILL', $pid;
waitpid($pid, 0);

done_testing();
