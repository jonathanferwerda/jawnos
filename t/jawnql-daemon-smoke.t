# tests-for: scripts/build_jawnql.pl engine/crates/jawnql-service/src/main.rs engine/crates/jawnql-cli/src/ops.rs
# covers:    jawnql slice F4 (job 00000911): the staged jawnqld daemon starts on a
#            temp encrypted database, a 32-byte key file and a socket, writes its
#            JSON ready line, answers `jawnql status --socket ... --json` with ok
#            counters, stops on SIGTERM and releases its socket and database lock
#            (a fresh daemon reclaims the same paths). Skipped when the staged
#            perl/jawnql/jawnqld and perl/jawnql/jawnql are absent.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP qw(decode_json);
use POSIX qw(WNOHANG);
use Test::More;
use Time::HiRes qw(time sleep);

my $root   = abs_path("$FindBin::Bin/..");
my $daemon = "$root/perl/jawnql/jawnqld";
my $cli    = "$root/perl/jawnql/jawnql";

plan skip_all => 'no staged perl/jawnql/jawnqld and perl/jawnql/jawnql (run perl scripts/build_jawnql.pl --build)'
	unless -x $daemon && -x $cli;

sub slurp {
	my ($path) = @_;
	open my $fh, '<:raw', $path or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub wait_for {
	my ($cond, $timeout) = @_;
	my $deadline = time() + $timeout;
	while (time() < $deadline) {
		return 1 if $cond->();
		sleep 0.05;
	}
	return 0;
}

sub start_daemon {
	my ($dir, $tag, $db, $key, $sock) = @_;
	my $err = "$dir/$tag.err";
	my $out = "$dir/$tag.out";
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		open STDOUT, '>', $out or exit 127;
		open STDERR, '>', $err or exit 127;
		exec($daemon, '--db', $db, '--key-file', $key, '--socket', $sock,
			'--device-class', 'leaf', '--json');
		exit 127;
	}
	return ($pid, $err, $out);
}

sub stop_daemon {
	my ($pid) = @_;
	kill 'TERM', $pid;
	my $deadline = time() + 10;
	my $reaped = 0;
	while (time() < $deadline) {
		my $r = waitpid($pid, WNOHANG);
		if ($r == $pid || $r == -1) { $reaped = 1; last }
		sleep 0.05;
	}
	if (!$reaped) {
		kill 'KILL', $pid;
		waitpid($pid, 0);
	}
	return $reaped;
}

my $dir  = tempdir(CLEANUP => 1);
my $db   = "$dir/house.jawnql";
my $key  = "$dir/house.key";
my $sock = "$dir/jawnqld.sock";
my $lock = "$db.lock";

open my $kfh, '>:raw', $key or die "write key: $!";
print {$kfh} "\x44" x 32;
close $kfh;

my ($pid, $err, $out) = start_daemon($dir, 'first', $db, $key, $sock);
my $ready = wait_for(sub {
	my $r = waitpid($pid, WNOHANG);
	die "jawnqld exited before ready: " . slurp($err) if $r == $pid;
	return slurp($err) =~ /"ok":true/;
}, 20);
ok($ready, 'jawnqld writes its JSON ready line') or diag slurp($err);
my ($line) = grep { /"ok":true/ } split /\n/, slurp($err);
my $info = eval { decode_json($line) } || {};
is($info->{'ok'} ? 1 : 0, 1, 'the ready line reports ok');
is($info->{'pid'}, $pid, 'the ready line names the daemon pid');
is($info->{'socket'}, $sock, 'the ready line names the socket');
is($info->{'device_class'}, 'leaf', 'the ready line carries the device class');
ok(-S $sock, 'the daemon bound the owner-only socket');
ok(-f $lock, 'the daemon holds the database lock');
is(scalar(slurp($lock) =~ /^\s*(\d+)/ ? $1 : ''), $pid, 'the lock names the daemon pid');

my $status_raw = `'$cli' status --socket '$sock' --json 2>&1`;
is($? >> 8, 0, 'jawnql status exits 0 against the daemon') or diag $status_raw;
my $status = eval { decode_json($status_raw) } || {};
ok(($status->{'sessions'} // 0) >= 1, 'status reports at least the client session') or diag $status_raw;
ok(defined $status->{'queries'} && "$status->{'queries'}" =~ /^\d+$/, 'status reports the query counter');
ok(defined $status->{'commits'} && "$status->{'commits'}" =~ /^\d+$/, 'status reports the commit counter');
ok(defined $status->{'conflicts'} && "$status->{'conflicts'}" =~ /^\d+$/, 'status reports the conflict counter');
ok(defined $status->{'p50_ms'} && "$status->{'p50_ms'}" =~ /^\d+$/, 'status reports query latency');

is(stop_daemon($pid), 1, 'the daemon stops on SIGTERM');
my $gone = `'$cli' status --socket '$sock' --json 2>&1`;
ok(($? >> 8) != 0, 'status is refused once the daemon stopped') or diag $gone;

# The socket and lock are released for a fresh daemon: a second daemon on the
# same database and socket path reclaims the stale socket and dead-pid lock.
my ($pid2, $err2, $out2) = start_daemon($dir, 'second', $db, $key, $sock);
my $ready2 = wait_for(sub {
	my $r = waitpid($pid2, WNOHANG);
	die "restarted jawnqld exited before ready: " . slurp($err2) if $r == $pid2;
	return slurp($err2) =~ /"ok":true/;
}, 20);
ok($ready2, 'a fresh daemon reclaims the socket and lock on restart') or diag slurp($err2);
my ($line2) = grep { /"ok":true/ } split /\n/, slurp($err2);
my $info2 = eval { decode_json($line2) } || {};
is($info2->{'ok'} ? 1 : 0, 1, 'the restarted daemon reports ok');
isnt($info2->{'pid'}, $pid, 'the restarted daemon has its own pid');
is(scalar(slurp($lock) =~ /^\s*(\d+)/ ? $1 : ''), $pid2, 'the lock now names the restarted daemon');
my $status2_raw = `'$cli' status --socket '$sock' --json 2>&1`;
is($? >> 8, 0, 'jawnql status exits 0 against the restarted daemon') or diag $status2_raw;
my $status2 = eval { decode_json($status2_raw) } || {};
ok(($status2->{'sessions'} // 0) >= 1, 'the restarted daemon serves sessions');
is(stop_daemon($pid2), 1, 'the restarted daemon stops on SIGTERM');

ok(!(-e "$dir/first.out" && slurp("$dir/first.out") =~ /\S/), 'jawnqld wrote nothing to stdout while serving');

done_testing();
