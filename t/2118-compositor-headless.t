# tests-for: desktop/compositor/build.sh desktop/compositor/main.c desktop/compositor/ipc.c desktop/compositor/config.c desktop/compositor/background.c desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-display
# covers:    a real headless jawnos-compositor built against wlroots 0.20:
#            configured output mode/scale/transform, runtime output scale,
#            page-window IPC rows, the background and a whole-output screenshot
#            PPM, and a clean SIGTERM exit that removes the socket. Skips when
#            wlroots-0.20 development files are not installed.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use IO::Socket::UNIX;
use JSON::PP ();
use POSIX ();
use Test::More;
use Time::HiRes qw(time);

my $root = "$FindBin::Bin/..";

SKIP: {
	skip 'wlroots-0.20 development files are not installed here', 1
		unless system("pkg-config --exists wlroots-0.20 2>/dev/null") == 0;
	skip 'wayland-scanner is not installed here', 1
		unless system("command -v wayland-scanner >/dev/null 2>&1") == 0;

	my $tmp = tempdir(CLEANUP => 1);
	my $bin = "$tmp/jawnos-compositor";
	my $build = `cd '$root' && sh desktop/compositor/build.sh '$bin' 2>&1`;
	is($? >> 8, 0, 'desktop/compositor/build.sh builds the compositor') or diag($build);
	ok(-x $bin, 'the compositor executable exists');
	SKIP: {
		skip 'the headless compositor did not build', 20 unless -x $bin;

		my $cfg = "$tmp/cfg";
		mkdir $cfg;
		open(my $fh, '>', "$cfg/config") or die "$cfg/config: $!";
		print {$fh} "output HEADLESS-1 mode 800x600\n"
			. "output HEADLESS-1 scale 1\n"
			. "output HEADLESS-1 transform 90\n";
		close $fh;

		my $socket = "$tmp/jawnos-compositor.sock";
		my $log = "$tmp/compositor.log";
		my $pid = fork();
		die "fork failed: $!" unless defined $pid;
		if ($pid == 0) {
			open(STDOUT, '>', $log) or POSIX::_exit(127);
			open(STDERR, '>&', \*STDOUT) or POSIX::_exit(127);
			$ENV{JAWNOS_COMPOSITOR_CONFIG_DIR} = $cfg;
			$ENV{JAWNOS_COMPOSITOR_SOCKET} = $socket;
			$ENV{JAWNOS_COMPOSITOR_ANIMATIONS} = '0';
			exec($bin, '--headless', '800x600');
			POSIX::_exit(127);
		}

		my $deadline = time() + 8;
		while (!-S $socket && time() < $deadline) {
			select undef, undef, undef, 0.1;
		}
		ok(-S $socket, 'the headless compositor creates its IPC socket')
			or diag(slurp($log));

		my $ipc = sub {
			my ($command) = @_;
			return { ok => 0, error => 'no socket' } unless -S $socket;
			my $sock = IO::Socket::UNIX->new(Peer => $socket);
			return { ok => 0, error => 'connect failed' } unless $sock;
			$sock->autoflush(1);
			print $sock "$command\n";
			my $line = <$sock>;
			close $sock;
			return { ok => 0, error => 'no answer' } unless defined $line;
			my $data = eval { JSON::PP->new->utf8->decode($line) };
			return ref $data eq 'HASH' ? $data : { ok => 0, error => 'bad json' };
		};

		my $out = $ipc->('outputs');
		my ($row) = grep {
			ref($_) eq 'HASH'
				&& ($_->{name} // '') eq 'HEADLESS-1'
		} @{ $out->{outputs} || [] };
		$row = ($out->{outputs} || [])->[0] unless ref $row eq 'HASH';
		ok($out->{ok} && ref($row) eq 'HASH', 'outputs reports the headless output');
		is($row->{w} // 0, 600, 'the configured 90 degree transform swaps the layout box');
		is($row->{h} // 0, 800, 'and its height');
		is($row->{mode_width} // 0, 800, 'the configured mode width is kept');
		is($row->{mode_height} // 0, 600, 'and its height');
		is($row->{transform} // '', '90', 'and the reported transform matches');
		is(sprintf('%.2f', $row->{scale} // 0), '1.00', 'with the configured scale');

		my $scaled = $ipc->('output HEADLESS-1 scale 2');
		ok($scaled->{ok}, 'runtime output scale succeeds');
		is(sprintf('%.2f', $scaled->{scale} // 0), '2.00', 'and answers the applied scale');
		my $after = $ipc->('outputs');
		my ($scaled_row) = @{ $after->{outputs} || [] };
		is($scaled_row->{w} // 0, 300, 'the layout box shrinks with scale 2');
		is($scaled_row->{h} // 0, 400, 'in both dimensions');
		is(sprintf('%.2f', $scaled_row->{scale} // 0), '2.00', 'and the row reports scale 2');

		my $page = $ipc->('page-window window_test mail 1 40 20 200 150 5 1 Inbox');
		ok($page->{ok}, 'page-window adds a page row');
		my $list = $ipc->('list');
		my ($prow) = grep {
			ref($_) eq 'HASH' && ($_->{kind} // '') eq 'page'
				&& ($_->{id} // '') eq 'window_test'
		} @{ $list->{windows} || [] };
		ok(ref($prow) eq 'HASH', 'list includes the page row');
		is($prow->{app} // '', 'mail', 'with its app');
		is($prow->{title} // '', 'Inbox', 'title');
		is($prow->{w} // 0, 200, 'and geometry');
		ok($ipc->('page-windows clear')->{ok}, 'page-windows clear empties the registry');
		my $cleared = $ipc->('list');
		my @pages = grep { ref($_) eq 'HASH' && ($_->{kind} // '') eq 'page' }
			@{ $cleared->{windows} || [] };
		is(scalar @pages, 0, 'and the page row is gone');

		ok($ipc->('background plain #102030')->{ok}, 'background plain sets a colour');
		my $ppm = "$tmp/shot.ppm";
		my $shot = $ipc->("screenshot $ppm");
		ok($shot->{ok}, 'screenshot captures the headless output') or diag($shot->{error});
		ok(-s $ppm, 'the screenshot PPM was written');
		my $data = slurp($ppm, 'raw');
		$data = '' unless defined $data;
		my $pixel = '';
		if ($data =~ /\AP6\s+(?:#.*?\n\s*)*(\d+)\s+(\d+)\s+(\d+)\s/s) {
			my ($pw, $ph, $maxval) = ($1, $2, $3);
			$pixel = substr($data, $+[0], 3);
			ok($pw > 0 && $ph > 0 && $maxval == 255,
				'the screenshot is a binary P6 PPM');
		} else {
			fail('the screenshot is a binary P6 PPM');
		}
		is(unpack('H*', $pixel), unpack('H*', pack('C3', 0x10, 0x20, 0x30)),
			'the screenshot pixel is the background colour');

		kill 'TERM', $pid;
		waitpid($pid, 0);
		my $status = $? >> 8;
		is($status, 0, 'SIGTERM exits the headless compositor cleanly');
		ok(!-e $socket, 'and removes its IPC socket');
	}
}

sub slurp {
	my ($path, $bin) = @_;
	open(my $fh, $bin ? '<:raw' : '<', $path) or return '';
	local $/;
	my $data = <$fh>;
	close $fh;
	return $data;
}

done_testing();
