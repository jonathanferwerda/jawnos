# tests-for: desktop/compositor/build.sh desktop/compositor/main.c desktop/compositor/ipc.c desktop/compositor/config.c desktop/compositor/background.c desktop/mkosi/mkosi.extra/usr/local/bin/jawnos-display
# covers:    a real headless jawnos-compositor built against wlroots 0.20:
#            configured output mode/scale/transform, runtime output scale,
#            page-window IPC rows, the background, a whole-output screenshot
#            PPM, grim wlr-screencopy capture agreeing on the background
#            pixel, and a clean SIGTERM exit that removes the socket. Skips
#            when wlroots-0.20 development files are not installed; the grim
#            capture also skips without grim.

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
	my $runtime = "$tmp/runtime";
	mkdir $runtime or die "$runtime: $!";
	chmod 0700, $runtime;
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
			$ENV{XDG_RUNTIME_DIR} = $runtime;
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

		my $wsock;
		my $wdeadline = time() + 8;
		while (time() < $wdeadline) {
			my @g = grep { -S $_ } glob("$runtime/wayland-*");
			if (@g) { $wsock = $g[0]; last; }
			select undef, undef, undef, 0.1;
		}
		ok($wsock, 'the headless compositor binds a private Wayland socket')
			or diag(slurp($log));
		my $wayland_display = $wsock ? (split(m{/}, $wsock))[-1] : 'wayland-0';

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

		ok($ipc->('page-window window_low mail 1 10 10 200 150 5 1 Low')->{ok},
			'page-window adds a lower overlapping page row');
		ok($ipc->('page-window window_high mail 1 10 10 200 150 6 1 High')->{ok},
			'page-window adds a higher overlapping page row');
		my $stack = $ipc->('list');
		my %byid = map { (($_->{id} // '') => $_) }
			grep { ref($_) eq 'HASH' && ($_->{kind} // '') eq 'page' }
			@{ $stack->{windows} || [] };
		ok($byid{window_high}, 'list includes the higher row');
		ok($byid{window_low}, 'and the lower row');
		is($byid{window_high}{occluded} ? 1 : 0, 0, 'the higher overlapping row is not occluded');
		is($byid{window_low}{occluded} ? 1 : 0, 1, 'the lower overlapping row is marked occluded');
		ok($ipc->('page-action window_low fullscreen')->{ok}, 'page-action queues a control action');
		ok($ipc->('page-action window_high minimize')->{ok}, 'page-action queues another row action');
		my $high = $ipc->('page-actions window_high');
		my ($got_high) = grep {
			ref($_) eq 'HASH' && ($_->{id} // '') eq 'window_high'
				&& ($_->{action} // '') eq 'minimize'
		} @{ $high->{actions} || [] };
		ok($got_high, 'page-actions <id> drains the matching row action');
		is(scalar @{ $high->{actions} || [] }, 1, 'and only that row action');
		my $low = $ipc->('page-actions window_low');
		my ($got_low) = grep {
			ref($_) eq 'HASH' && ($_->{id} // '') eq 'window_low'
				&& ($_->{action} // '') eq 'fullscreen'
		} @{ $low->{actions} || [] };
		ok($got_low, 'page-actions <id> leaves and drains the other row action');
		is(scalar @{ $ipc->('page-actions')->{actions} || [] }, 0, 'the action queue is empty after draining');
		ok($ipc->('page-windows clear')->{ok}, 'page-windows clear clears the overlap rows');

		SKIP: {
			my $foot = `command -v foot 2>/dev/null`;
			chomp $foot;
			skip 'foot is not installed here', 7 unless length($foot) && -x $foot;
			ok($ipc->('page-window window_foot foot 1 20 30 320 200 9 1 Foot')->{ok},
				'page-window adds a foot row');
			my $fpid = fork();
			die "fork failed: $!" unless defined $fpid;
			if ($fpid == 0) {
				open(STDOUT, '>', "$tmp/foot.log") or POSIX::_exit(127);
				open(STDERR, '>&', \*STDOUT) or POSIX::_exit(127);
				$ENV{XDG_RUNTIME_DIR} = $runtime;
				$ENV{WAYLAND_DISPLAY} = $wayland_display;
				exec($foot, '--app-id=jawnos-window:window_foot', '--', 'sleep', '20');
				POSIX::_exit(127);
			}
			my ($surf, $frow) = (0, undef);
			my $fd = time() + 10;
			while (time() < $fd) {
				my $l = $ipc->('list');
				($frow) = grep {
					ref($_) eq 'HASH' && ($_->{kind} // '') eq 'page'
						&& ($_->{id} // '') eq 'window_foot'
				} @{ $l->{windows} || [] };
				if ($frow && $frow->{surface}) { $surf = 1; last; }
				select undef, undef, undef, 0.2;
			}
			ok($surf, 'a foot toplevel binds to the jawnos-window: row')
				or diag(slurp("$tmp/foot.log"));
			my $pf = $ipc->('page-focus window_foot');
			ok($pf->{ok}, 'page-focus accepts the bound page row') or diag($pf->{error});
			my $ps = $ipc->("page-snapshot window_foot $tmp/page_foot.ppm");
			ok($ps->{ok}, 'page-snapshot captures the bound page surface') or diag($ps->{error});
			ok(-s "$tmp/page_foot.ppm", 'page-snapshot wrote a PPM');
			kill 'TERM', $fpid;
			waitpid($fpid, 0);
			ok(1, 'the foot client exits');
			ok($ipc->('page-windows clear')->{ok}, 'the foot row clears');
		}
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

		SKIP: {
			my $grim = `command -v grim 2>/dev/null`;
			chomp $grim;
			skip 'grim is not installed here', 5 unless length($grim) && -x $grim;
			my $gppm = "$tmp/grim.ppm";
			my $gpng_err = '';
			my $grc;
			{
				local %ENV = (%ENV,
					XDG_RUNTIME_DIR => $runtime,
					WAYLAND_DISPLAY => $wayland_display,
				);
				$grc = system($grim, '-t', 'ppm', '-o', 'HEADLESS-1', $gppm);
			}
			is($grc, 0, 'grim captures HEADLESS-1 over wlr-screencopy') or diag($gpng_err);
			ok(-s $gppm, 'grim wrote a capture image');
			my $gdata = slurp($gppm, 'raw');
			my $gpixel = '';
			if (defined $gdata && $gdata =~ /\AP6\s+(?:#.*?\n\s*)*(\d+)\s+(\d+)\s+(\d+)\s/s) {
				my ($gw, $gh, $gmax) = ($1, $2, $3);
				$gpixel = substr($gdata, $+[0], 3);
				ok($gw > 0 && $gh > 0 && $gmax == 255,
					'grim wrote a binary P6 PPM')
					or diag("grim header: ${gw}x${gh} max=$gmax");
			} else {
				fail('grim wrote a binary P6 PPM');
			}
			is(unpack('H*', $gpixel), unpack('H*', pack('C3', 0x10, 0x20, 0x30)),
				'grim capture pixel matches the background colour');
			is(unpack('H*', $gpixel), unpack('H*', $pixel),
				'grim and the IPC screenshot agree on the pixel');
		}

		# A client passing a NULL parent to xdg_surface_get_popup (GTK does
		# this for a Gtk.Menu opened from a layer-shell window) used to take
		# the session down in wlr_xdg_surface_try_from_wlr_surface.
		SKIP: {
			my $cc = `command -v cc 2>/dev/null`;
			chomp $cc;
			my $wdir = `pkg-config --variable=pkgdatadir wayland-protocols 2>/dev/null`;
			chomp $wdir;
			my $wxml = '';
			for my $cand (
				'/usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml',
				(length $wdir ? "$wdir/stable/xdg-shell/xdg-shell.xml" : ()),
			) {
				if (-f $cand) { $wxml = $cand; last; }
			}
			skip 'wayland-client tooling is not installed here', 5
				unless length($cc) && length($wxml)
					&& system('pkg-config --exists wayland-client 2>/dev/null') == 0;
			my $cdir = "$tmp/popup-client";
			mkdir $cdir;
			my $gen = `wayland-scanner client-header '$wxml' '$cdir/xdg-shell-client-protocol.h' 2>&1; wayland-scanner private-code '$wxml' '$cdir/xdg-shell-protocol.c' 2>&1`;
			my $src = "$cdir/unparented_popup.c";
			open(my $cfh, '>', $src) or die "$src: $!";
			print {$cfh} <<'CLIENT';
#include <string.h>
#include <wayland-client.h>
#include "xdg-shell-client-protocol.h"

static struct wl_compositor *compositor;
static struct xdg_wm_base *wm_base;

static void registry_global(void *data, struct wl_registry *registry,
		uint32_t name, const char *interface, uint32_t version) {
	(void)data;
	(void)version;
	if (strcmp(interface, wl_compositor_interface.name) == 0) {
		compositor = wl_registry_bind(registry, name,
			&wl_compositor_interface, 4);
	} else if (strcmp(interface, xdg_wm_base_interface.name) == 0) {
		wm_base = wl_registry_bind(registry, name,
			&xdg_wm_base_interface, 3);
	}
}

static void registry_remove(void *data, struct wl_registry *registry,
		uint32_t name) {
	(void)data;
	(void)registry;
	(void)name;
}

static const struct wl_registry_listener registry_listener = {
	registry_global, registry_remove,
};

static void wm_ping(void *data, struct xdg_wm_base *wm, uint32_t serial) {
	(void)data;
	xdg_wm_base_pong(wm, serial);
}

static const struct xdg_wm_base_listener wm_listener = { wm_ping };

static void surface_configure(void *data, struct xdg_surface *surface,
		uint32_t serial) {
	(void)data;
	xdg_surface_ack_configure(surface, serial);
}

static const struct xdg_surface_listener surface_listener = {
	surface_configure,
};

static void popup_configure(void *data, struct xdg_popup *popup,
		int32_t x, int32_t y, int32_t width, int32_t height) {
	(void)data;
	(void)popup;
	(void)x;
	(void)y;
	(void)width;
	(void)height;
}

static void popup_done(void *data, struct xdg_popup *popup) {
	(void)data;
	(void)popup;
}

static const struct xdg_popup_listener popup_listener = {
	popup_configure, popup_done, NULL,
};

int main(void) {
	struct wl_display *display = wl_display_connect(NULL);
	if (display == NULL) {
		return 1;
	}
	struct wl_registry *registry = wl_display_get_registry(display);
	wl_registry_add_listener(registry, &registry_listener, NULL);
	if (wl_display_roundtrip(display) < 0 || compositor == NULL
			|| wm_base == NULL) {
		return 2;
	}
	xdg_wm_base_add_listener(wm_base, &wm_listener, NULL);
	struct wl_surface *surface = wl_compositor_create_surface(compositor);
	struct xdg_surface *xdg_surface =
		xdg_wm_base_get_xdg_surface(wm_base, surface);
	xdg_surface_add_listener(xdg_surface, &surface_listener, NULL);
	struct xdg_positioner *positioner =
		xdg_wm_base_create_positioner(wm_base);
	xdg_positioner_set_size(positioner, 216, 468);
	xdg_positioner_set_anchor_rect(positioner, 44, 45, 1, 1);
	xdg_positioner_set_anchor(positioner,
		XDG_POSITIONER_ANCHOR_BOTTOM_RIGHT);
	xdg_positioner_set_gravity(positioner,
		XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
	/* GTK passes NULL for a Gtk.Menu on a layer-shell window. */
	struct xdg_popup *popup = xdg_surface_get_popup(xdg_surface, NULL,
		positioner);
	xdg_popup_add_listener(popup, &popup_listener, NULL);
	wl_display_roundtrip(display);
	wl_display_dispatch_pending(display);
	wl_display_disconnect(display);
	return 0;
}
CLIENT
			close $cfh;
			my $cflags = `pkg-config --cflags --libs wayland-client 2>/dev/null`;
			chomp $cflags;
			my $cout = `'$cc' -std=c11 -Wall -Wextra -I'$cdir' '$src' '$cdir/xdg-shell-protocol.c' -o '$cdir/unparented_popup' $cflags 2>&1`;
			my $crc = $? >> 8;
			is($crc, 0, 'the unparented xdg_popup client builds') or diag($cout . $gen);
			SKIP: {
				skip 'the unparented xdg_popup client did not build', 4 unless $crc == 0;
				my $prc;
				{
					local %ENV = (%ENV,
						XDG_RUNTIME_DIR => $runtime,
						WAYLAND_DISPLAY => $wayland_display,
					);
					$prc = system("$cdir/unparented_popup");
				}
				is($prc, 0, 'the client creates a NULL-parent xdg_popup and exits cleanly');
				ok(kill(0, $pid), 'the compositor survives an unparented xdg_popup');
				ok($ipc->('outputs')->{ok}, 'and still answers its IPC socket');
				my $deadline2 = time() + 2;
				my $still = 0;
				while (time() < $deadline2) {
					$still = 1 if kill(0, $pid);
					select undef, undef, undef, 0.1;
				}
				ok($still, 'and stays up after the popup client exits');
			}
		}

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
