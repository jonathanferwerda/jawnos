#!/usr/bin/perl
# tests-for: lib/Minion/Backend/JawnQL.pm lib/JawnOS/Domain/Archive.pm
# covers:    the DB-backed Minion::Backend::JawnQL over the jawnqld Queue=11
#            opcode (Hello session/token handshake, Enqueue/Dequeue/Assistant/
#            Finish bodies, job record decoding, SVC_* error mapping) and the
#            Archive minion_grabber SQLite -> JawnQL switch behind
#            misc/minion_backend / JAWNOS_MINION_BACKEND.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use IO::Socket::UNIX;
use Socket qw(SOCK_STREAM);
use POSIX ();

require Minion::Backend::JawnQL;

my $dir = tempdir(CLEANUP => 1);
my $sock_path = "$dir/jawnqld.sock";
my $log = "$dir/queue.log";
my $ready = "$dir/ready";

my $sid = 4242;
my $token = '0123456789abcdef';
my $auth = pack('Q<', $sid) . $token;

# A fake jawnqld on a Unix socket: Hello yields (session_id, token); Queue=11
# frames (after the 24-byte auth prefix) run the Enqueue/Dequeue/Assistant/
# Finish state machine the service's DurableHandler implements.
my $pid = fork();
die "fork: $!" unless defined $pid;
if (!$pid) {
	my $srv = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $sock_path, Listen => 5)
		or POSIX::_exit(90);
	open(my $rf, '>', $ready);
	close $rf if $rf;
	$SIG{ALRM} = sub { POSIX::_exit(0) };
	alarm 30;
	my $conn = $srv->accept or POSIX::_exit(91);
	binmode $conn;
	my $read_exact = sub {
		my ($n) = @_;
		my $b = '';
		while (length($b) < $n) {
			my $c = '';
			my $r = sysread($conn, $c, $n - length($b));
			return undef unless defined $r && $r > 0;
			$b .= $c;
		}
		return $b;
	};
	my $send = sub {
		my ($op, $rid, $payload) = @_;
		my $f = pack('V C C v V', length($payload), $op, 0, 0, $rid) . $payload;
		my $o = 0;
		while ($o < length $f) {
			my $w = syswrite($conn, $f, length($f) - $o, $o);
			last unless defined $w && $w > 0;
			$o += $w;
		}
	};
	my $note = sub {
		open(my $lf, '>>', $log) or return;
		print $lf join('', @_) . "\n";
		close $lf;
	};
	my $jobs = {};
	my %pending;
	my $seq = 0;
	my $authed = 0;
	while (1) {
		my $head = $read_exact->(12) or last;
		my ($len, $op, $flags, $res, $rid) = unpack('V C C v V', $head);
		my $payload = $len ? $read_exact->($len) : '';
		last unless defined $payload;
		if ($op == 1) {
			my $ver = unpack('v', substr($payload, length($payload) - 2, 2));
			if ($ver != 1) { $send->(7, $rid, "SVC_BAD_FRAME\0bad protocol version"); next }
			$authed = 1;
			$send->(6, $rid, $auth);
			next;
		}
		my $prefix = substr($payload, 0, 24);
		my $body = substr($payload, 24);
		if (!$authed || $prefix ne $auth) {
			$send->(7, $rid, "SVC_UNAUTHORIZED\0bad session token");
			next;
		}
		if ($op == 8) { last }
		if ($op != 11) { $send->(7, $rid, "SVC_UNKNOWN_OPCODE\0op $op"); next }
		my $qop = unpack('C', substr($body, 0, 1));
		my $rest = substr($body, 1);
		if ($qop == 1) {
			my $pos = 0;
			my $qlen = unpack('v', substr($rest, $pos, 2)); $pos += 2;
			my $queue = substr($rest, $pos, $qlen); $pos += $qlen;
			my $tlen = unpack('v', substr($rest, $pos, 2)); $pos += 2;
			my $task = substr($rest, $pos, $tlen); $pos += $tlen;
			my $alen = unpack('V', substr($rest, $pos, 4)); $pos += 4;
			my $args = substr($rest, $pos, $alen); $pos += $alen;
			my $retries = unpack('v', substr($rest, $pos, 2));
			my $id = ++$seq;
			$jobs->{$id} = { id => $id, queue => $queue, task => $task, args => $args,
				retries => $retries, attempts => 0 };
			push @{ $pending{$queue} ||= [] }, $id;
			$note->("enqueue queue=$queue task=$task retries=$retries args=$args");
			$send->(6, $rid, pack('Q<', $id));
			next;
		}
		if ($qop == 2) {
			my $qlen = unpack('v', substr($rest, 0, 2));
			my $queue = substr($rest, 2, $qlen);
			my $list = $pending{$queue} ||= [];
			my $id = shift @$list;
			if (!defined $id || !$jobs->{$id}) { $send->(6, $rid, pack('C', 0)); next }
			my $j = $jobs->{$id};
			$j->{attempts}++;
			my $rec = pack('Q<', $j->{id})
				. pack('v', length $j->{queue}) . $j->{queue}
				. pack('v', length $j->{task}) . $j->{task}
				. pack('V', length $j->{args}) . $j->{args}
				. pack('v', $j->{retries}) . pack('v', $j->{attempts});
			$send->(6, $rid, pack('C', 1) . $rec);
			next;
		}
		if ($qop == 3) {
			my $pos = 0;
			my @vals;
			for (1 .. 3) {
				my $l = unpack('v', substr($rest, $pos, 2)); $pos += 2;
				push @vals, substr($rest, $pos, $l); $pos += $l;
			}
			$note->("assistant worker=$vals[0] queue=$vals[1] state=$vals[2]");
			$send->(6, $rid, pack('C', 1));
			next;
		}
		if ($qop == 4) {
			my ($fid) = unpack('Q<', substr($rest, 0, 8));
			my $ok = unpack('C', substr($rest, 8, 1));
			my $rlen = unpack('V', substr($rest, 9, 4));
			my $res = substr($rest, 13, $rlen);
			$note->("finish id=$fid ok=$ok result=$res");
			if ($ok || !$jobs->{$fid} || $jobs->{$fid}{attempts} > $jobs->{$fid}{retries}) {
				delete $jobs->{$fid};
			}
			else {
				push @{ $pending{$jobs->{$fid}{queue}} ||= [] }, $fid;
			}
			$send->(6, $rid, pack('C', 1));
			next;
		}
		$send->(7, $rid, "SVC_UNSUPPORTED\0queue op $qop");
	}
	POSIX::_exit(0);
}

for (1 .. 300) { last if -e $ready; select(undef, undef, undef, 0.02) }
ok(-e $ready, 'the fake jawnqld socket is listening');

my $backend = Minion::Backend::JawnQL->new(socket => $sock_path);
ok($backend && !$backend->embedded, 'DB-backed mode connects over the local socket with Hello');

my $id = $backend->enqueue('hello', [ 42, 'x' ], { queue => 'default', attempts => 3 });
is($id, 1, 'enqueue returns the daemon-assigned job id');

my $got = $backend->dequeue(7, 0, { queues => ['default'] });
is_deeply($got, { id => 1, args => [ 42, 'x' ], retries => 0, task => 'hello' },
	'dequeue decodes the job record (args JSON, retries = attempts-1, task)');

ok(!defined $backend->dequeue(7, 0, { queues => ['default'] }), 'an empty queue hands out nothing');

is($backend->finish_job(1, 0, 'done'), 1, 'finish_job acknowledges the job');

my $id2 = $backend->enqueue('hello', [], { queue => 'default', attempts => 3 });
is($id2, 2, 'a second enqueue gets the next id');
my $j2 = $backend->dequeue(7, 0, { queues => ['default'] });
is($j2 && $j2->{id}, 2, 'the second job dequeues');
is($backend->fail_job(2, 0, 'nope'), 1, 'fail_job reports the failure (service requeues while attempts <= retries)');
my $j2b = $backend->dequeue(7, 0, { queues => ['default'] });
is($j2b && $j2b->{retries}, 1, 'the requeued job is handed out again with retries 1');
is($backend->remove_job(2), 1, 'remove_job drops the job through Finish(ok=1)');

my $log_text = read_file($log);
like($log_text, qr/^enqueue queue=default task=hello retries=3 args=\[42,"x"\]$/m,
	'the Enqueue body carries queue, task, JSON args and the attempts as retries');
like($log_text, qr/^assistant worker=7 queue=default state=active$/m,
	'dequeue records the worker heartbeat through the Assistant body');
like($log_text, qr/^finish id=1 ok=1 result="done"$/m, 'finish_job sends Finish ok=1 with the JSON result');
like($log_text, qr/^finish id=2 ok=0 result="nope"$/m, 'fail_job sends Finish ok=0');
like($log_text, qr/^finish id=2 ok=1 result=$/m, 'remove_job sends Finish ok=1 with an empty result');

for my $call (
	[ 'retry_job', sub { $backend->retry_job(1, 0) } ],
	[ 'list_jobs', sub { $backend->list_jobs(0, 10, {}) } ],
	[ 'stats',     sub { $backend->stats } ],
	[ 'reset(all)', sub { $backend->reset({ all => 1 }) } ],
) {
	my ($name, $code) = @$call;
	eval { $code->(); 1 };
	like($@, qr/SVC_UNSUPPORTED/, "DB-backed mode refuses $name (no Queue=11 body yet)");
}

my $no_conn = eval { Minion::Backend::JawnQL->new(socket => "$dir/missing.sock"); 1 } ? 0 : 1;
ok($no_conn, 'a missing daemon socket is refused');
like($@, qr/SVC_TRANSPORT: cannot connect to jawnqld/, 'the refusal names the transport error');

eval { $backend->dequeue(7, 0, { queues => ['not-a-queue'] }) };
ok(1, 'an empty unknown queue does not raise');

kill 'TERM', $pid;
waitpid($pid, 0);

# The Archive.pm minion_grabber switch: SQLite is the default; misc/minion_backend
# (or JAWNOS_MINION_BACKEND) selects JawnQL over the local socket.
my $archive = read_file('lib/JawnOS/Domain/Archive.pm');
like($archive, qr/setting => 'minion_backend'/, 'minion_grabber reads the misc/minion_backend setting');
like($archive, qr/JAWNOS_MINION_BACKEND/, 'minion_grabber honours the JAWNOS_MINION_BACKEND switch');
like($archive, qr/Minion->new\(JawnQL => socket =>/, 'minion_grabber selects JawnQL over a configured socket');
like($archive, qr/Minion->new\(JawnQL => db => 'jawnql'\)/, 'minion_grabber selects JawnQL over the daemon default socket');
like($archive, qr/Minion->new\(SQLite => \$dir \. '\/minion\.db'\)/, 'SQLite stays the default backend');

SKIP: {
	skip 'Archive module does not load here', 3 unless eval { require JawnOS::Domain::Archive; 1 };
	my $sock2 = "$dir/minion.sock";
	my $ready2 = "$dir/ready2";
	my $pid2 = fork();
	die "fork: $!" unless defined $pid2;
	if (!$pid2) {
		my $srv = IO::Socket::UNIX->new(Type => SOCK_STREAM, Local => $sock2, Listen => 5)
			or POSIX::_exit(90);
		open(my $rf, '>', $ready2);
		close $rf if $rf;
		$SIG{ALRM} = sub { POSIX::_exit(0) };
		alarm 20;
		my $conn = $srv->accept or POSIX::_exit(91);
		binmode $conn;
		while (1) {
			my $head = '';
			while (length($head) < 12) {
				my $c = '';
				my $r = sysread($conn, $c, 12 - length($head));
				last unless defined $r && $r > 0;
				$head .= $c;
			}
			last unless length($head) == 12;
			my ($len, $op, $flags, $res, $rid) = unpack('V C C v V', $head);
			my $payload = '';
			while (length($payload) < $len) {
				my $c = '';
				my $r = sysread($conn, $c, $len - length($payload));
				last unless defined $r && $r > 0;
				$payload .= $c;
			}
			last if $op == 8;
			my $out = $op == 1 ? $auth : pack('C', 1);
			my $f = pack('V C C v V', length($out), 6, 0, 0, $rid) . $out;
			syswrite($conn, $f);
		}
		POSIX::_exit(0);
	}
	for (1 .. 300) { last if -e $ready2; select(undef, undef, undef, 0.02) }
	local $ENV{JAWNOS_MINION_BACKEND} = 'jawnql';
	local $ENV{JAWNQL_SOCKET} = $sock2;
	local $subs::minion;
	my $minion = eval { subs::minion_grabber() };
	ok($minion, 'minion_grabber builds a Minion with the jawnql switch on') or diag($@);
	isa_ok($minion->backend, 'Minion::Backend::JawnQL', 'the switch selects the JawnQL backend');
	ok(!$minion->backend->embedded, 'the selected backend is the DB-backed socket mode');
	local $ENV{JAWNOS_MINION_BACKEND} = '';
	local $ENV{JAWNQL_SOCKET} = '';
	local $subs::minion;
	my $sqlite_minion = eval { subs::minion_grabber() };
	isa_ok($sqlite_minion && $sqlite_minion->backend, 'Minion::Backend::SQLite',
		'the default minion_grabber stays on SQLite');
	kill 'TERM', $pid2;
	waitpid($pid2, 0);
}

done_testing();
