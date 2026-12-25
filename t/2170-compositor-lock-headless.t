# tests-for: desktop/compositor/main.c desktop/compositor/ipc.c desktop/compositor/lock_ui.c desktop/compositor/build-lock.sh desktop/compositor/build.sh
# covers:    headless ext-session-lock integration against a real wlroots 0.20 session in a
#            private runtime dir: jawnos-lock-ui locks, IPC capture is refused while locked,
#            killing the lock client keeps the session locked (black content hidden, no crash)
#            and a fresh lock client takes over and unlocks, restoring capture; then a clean
#            SIGTERM removes the socket. Skips without wlroots-0.20/wayland-client/cairo/scanner;
#            the wlroots target box is the compile/run target (dev has no wlroots 0.20).

use strict;
use warnings;

use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Socket::UNIX;
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX ();
use Symbol qw(gensym);
use Test::More;
use Time::HiRes qw(time);

my $root = "$FindBin::Bin/..";

plan skip_all => 'wlroots-0.20 development files are not installed here'
	unless system("pkg-config --exists wlroots-0.20 2>/dev/null") == 0;
plan skip_all => 'wayland-scanner is not installed here'
	unless system("command -v wayland-scanner >/dev/null 2>&1") == 0;
plan skip_all => 'wayland-client is not installed here'
	unless system("pkg-config --exists wayland-client 2>/dev/null") == 0;
plan skip_all => 'cairo is not installed here'
	unless system("pkg-config --exists cairo 2>/dev/null") == 0;

my $tmp = tempdir(CLEANUP => 1);
my $bin = "$tmp/jawnos-compositor";

my $cbuild = system("cd '$root' && sh desktop/compositor/build.sh '$bin' > '$tmp/build-compositor.log' 2>&1");
if ($cbuild != 0 || !-x $bin) {
	diag(slurp("$tmp/build-compositor.log"));
	BAIL_OUT('desktop/compositor/build.sh did not build jawnos-compositor');
}

my $lock_out = "$tmp/jawnos-lock-ui";
my $lbuild = system("cd '$root' && sh desktop/compositor/build-lock.sh '$lock_out' > '$tmp/build-lock.log' 2>&1");
my $lock_bin = -x $lock_out ? $lock_out : undef;
if ($lbuild != 0 || !$lock_bin) {
	diag(slurp("$tmp/build-lock.log"));
	BAIL_OUT('desktop/compositor/build-lock.sh did not build jawnos-lock-ui');
}

my $runtime = "$tmp/runtime";
make_path($runtime);
chmod 0700, $runtime;

my $cfg = "$tmp/cfg";
make_path($cfg);
open(my $cfh, '>', "$cfg/config") or die "$cfg/config: $!";
print {$cfh} "output HEADLESS-1 mode 800x600\n";
close($cfh);

my $socket = "$tmp/jawnos-compositor.sock";
my $log = "$tmp/compositor.log";

my $cpid = fork();
die "fork failed: $!" unless defined $cpid;
if ($cpid == 0) {
	$ENV{XDG_RUNTIME_DIR} = $runtime;
	$ENV{WAYLAND_DISPLAY} = 'wayland-0';
	$ENV{JAWNOS_COMPOSITOR_CONFIG_DIR} = $cfg;
	$ENV{JAWNOS_COMPOSITOR_SOCKET} = $socket;
	$ENV{JAWNOS_COMPOSITOR_ANIMATIONS} = '0';
	open(STDOUT, '>', $log) or POSIX::_exit(127);
	open(STDERR, '>&', \*STDOUT) or POSIX::_exit(127);
	exec($bin, '--headless', '800x600');
	POSIX::_exit(127);
}

my @lock_pids;
END {
	for my $p (grep { defined } @lock_pids) {
		kill 'TERM', $p;
		select undef, undef, undef, 0.2;
		kill 'KILL', $p;
	}
	if (defined $cpid) {
		kill 'TERM', $cpid;
		select undef, undef, undef, 0.3;
		kill 'KILL', $cpid;
	}
}

my $deadline = time() + 10;
while (!-S $socket && time() < $deadline) {
	select undef, undef, undef, 0.1;
}
ok(-S $socket, 'the headless compositor creates its IPC socket') or diag(slurp($log));

my $wsock;
my $wdeadline = time() + 8;
while (time() < $wdeadline) {
	my @g = grep { -S $_ } glob("$runtime/wayland-*");
	if (@g) { $wsock = $g[0]; last; }
	select undef, undef, undef, 0.1;
}
ok($wsock, 'the headless compositor binds a private Wayland socket') or diag(slurp($log));
my $wayland_display = $wsock ? (split(m{/}, $wsock))[-1] : 'wayland-0';

my $ipc = sub {
	my ($command) = @_;
	return { ok => 0, error => 'no socket' } unless -S $socket;
	my $sock = IO::Socket::UNIX->new(Peer => $socket);
	return { ok => 0, error => 'connect failed' } unless $sock;
	$sock->autoflush(1);
	print {$sock} "$command\n";
	my $line = <$sock>;
	close($sock);
	return { ok => 0, error => 'no answer' } unless defined $line;
	my $data = eval { JSON::PP->new->utf8->decode($line) };
	return ref $data eq 'HASH' ? $data : { ok => 0, error => 'bad json' };
};

# Give the headless output a moment to be ready for lock surfaces.
$ipc->('status');

my $read_line_timeout = sub {
	my ($fh, $timeout) = @_;
	$timeout = 12 unless defined $timeout;
	my $line;
	my $ok = eval {
		local $SIG{ALRM} = sub { die "read-timeout\n" };
		alarm($timeout);
		$line = <$fh>;
		alarm 0;
		1;
	};
	alarm 0;
	return $ok ? $line : undef;
};

my $spawn_lock = sub {
	my ($tag) = @_;
	my ($in, $out);
	my $err = '>&1';
	my $pid;
	{
		local %ENV = (%ENV,
			XDG_RUNTIME_DIR => $runtime,
			WAYLAND_DISPLAY => $wayland_display,
		);
		$pid = open3($in, $out, $err, $lock_bin);
	}
	$in->autoflush(1) if $in->can('autoflush');
	push @lock_pids, $pid;
	return { pid => $pid, in => $in, out => $out, tag => $tag };
};

my $wait_locked = sub {
	my ($lock, $timeout) = @_;
	return 0 unless $lock && $lock->{out};
	$timeout = 15 unless defined $timeout;
	my $until = time() + $timeout;
	while (time() < $until) {
		my $line = $read_line_timeout->($lock->{out}, $until - time());
		return 0 unless defined $line;    # EOF (client exited) or timeout
		return 1 if $line =~ /locked/i;
		# other lock-ui tokens (ask/status/finished/noise) are ignored
	}
	return 0;
};

my $capture_refused = sub {
	my ($path) = @_;
	my $r = $ipc->("screenshot $path");
	return (ref $r eq 'HASH' && !$r->{ok} && ($r->{error} // '') =~ /locked/i) ? 1 : 0;
};

# --- Slice 1/2: lock, capture refused, client death stays locked, takeover + unlock ---

my $l1 = $spawn_lock->('first');
ok($l1 && $l1->{pid}, 'jawnos-lock-ui starts against the headless compositor');
my $locked1 = $wait_locked->($l1, 15);
ok($locked1, 'the first lock-ui reports locked') or diag('no locked token; compositor log: ' . slurp($log));

ok($capture_refused->("$tmp/locked.ppm"), 'capture is refused while the session is locked');

# A lock client killed after locked must not unlock, crash or expose content.
kill 'KILL', $l1->{pid};
waitpid($l1->{pid}, 0);
@lock_pids = grep { $_ != $l1->{pid} } @lock_pids;
select undef, undef, undef, 0.6;    # let the compositor process the client disconnect

my $alive = $ipc->('status');
ok(ref $alive eq 'HASH', 'the compositor stays alive after the lock client is killed');
ok($capture_refused->("$tmp/after-kill.ppm"),
	'the session stays locked and capture remains refused after lock-client death')
	or diag('capture after kill: ' . explain_json($ipc->("screenshot $tmp/after-kill2.ppm")));

# A fresh lock client takes over the abandoned lock and unlocks.
my $l2 = $spawn_lock->('second');
my $locked2 = $wait_locked->($l2, 15);
ok($locked2, 'a second lock-ui takes over and reports locked');

if ($l2 && $l2->{in}) {
	print {$l2->{in}} "unlock\n";
	$l2->{in}->flush if $l2->{in}->can('flush');
}

my $restored = 0;
my $runtil = time() + 15;
while (time() < $runtil) {
	my $shot = $ipc->("screenshot $tmp/unlocked.ppm");
	if (ref $shot eq 'HASH' && $shot->{ok} && -s "$tmp/unlocked.ppm") {
		$restored = 1;
		last;
	}
	select undef, undef, undef, 0.3;
}
ok($restored, 'capture works again after the takeover client unlocks');

if ($l2 && $l2->{pid}) {
	select undef, undef, undef, 0.5;
	kill 'TERM', $l2->{pid};
	waitpid($l2->{pid}, 0);
	@lock_pids = grep { $_ != $l2->{pid} } @lock_pids;
}

kill 'TERM', $cpid;
waitpid($cpid, 0);
my $status = $? >> 8;
$cpid = undef;
is($status, 0, 'SIGTERM exits the headless compositor cleanly');
ok(!-e $socket, 'and removes its IPC socket');

done_testing();

sub first_exe {
	for my $p (@_) {
		return $p if defined $p && -x $p;
	}
	return undef;
}

sub slurp {
	my ($path) = @_;
	return '' unless defined $path;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $data = <$fh>;
	close($fh);
	return defined $data ? $data : '';
}

sub explain_json {
	my ($ref) = @_;
	my $out = eval { JSON::PP->new->utf8->encode($ref) };
	return defined $out ? $out : '(unavailable)';
}
