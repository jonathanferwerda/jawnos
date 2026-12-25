# tests-for: scripts/desktop_x11.pl perl/remote_input.pl t/245-platform-shell.t perl/help/topics_features.pl docs/desktop-wayland.md t/2094-guide-sway.t
# covers:    the Guide's desktop reader on Sway: swaymsg get_tree/get_outputs
#            become the same window/tree JSON shape as the X11 reader, grim
#            captures the active window and tesseract reads it, window actions
#            map to swaymsg criteria commands (focus, kill, move scratchpad,
#            scratchpad show, fullscreen enable/disable), and the Manager's
#            worker environment discovers the Wayland/Sway sockets even when it
#            has only XDG_RUNTIME_DIR.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use JSON::PP ();
use Socket qw(SOCK_STREAM);
use JawnOSTest;

my $root = root();
my $script = "$root/scripts/desktop_x11.pl";
my $dir = tempdir(CLEANUP => 1);
my $bin = "$dir/bin";
mkdir $bin;
my $run = "$dir/run";
mkdir $run;

sub write_exec {
	my ($path, $text) = @_;
	write_file($path, $text);
	chmod 0755, $path;
	return $path;
}

my $tree_json = JSON::PP->new->utf8->canonical->encode({
	type => 'root',
	nodes => [
		{ type => 'output', name => 'DP-3', nodes => [
			{ type => 'workspace', name => '1', nodes => [
				{ type => 'con', id => 101, app_id => 'jawnos', name => 'JawnOS', pid => 11,
				  rect => { x => 0, y => 30, width => 1366, height => 738 },
				  focused => 0, visible => 1, scratchpad_state => 'none' },
				{ type => 'floating_con', id => 102, app_id => 'blueman-manager',
				  name => 'Bluetooth Devices', pid => 12,
				  rect => { x => 333, y => 149, width => 700, height => 500 },
				  focused => 1, visible => 1, scratchpad_state => 'none' },
				{ type => 'con', id => 103, app_id => 'jawnos-voice-widget', name => 'Jawn', pid => 13,
				  rect => { x => 900, y => 400, width => 110, height => 125 },
				  focused => 0, visible => 1 },
			] },
		] },
		{ type => 'output', name => '__i3', nodes => [
			{ type => 'workspace', name => '__i3_scratch', nodes => [
				{ type => 'con', id => 104, app_id => 'foot', name => 'scratch foot', pid => 14,
				  rect => { x => 0, y => 0, width => 800, height => 500 },
				  visible => 0, scratchpad_state => 'fresh' },
			] },
		] },
	],
});
my $out_json = JSON::PP->new->utf8->canonical->encode([
	{ name => 'DP-3', focused => 1, active => 0,
	  rect => { x => 0, y => 0, width => 1366, height => 768 } },
]);
write_file("$dir/tree.json", $tree_json);
write_file("$dir/out.json", $out_json);
write_file("$dir/ocr.tsv", join("\n",
	"level\tpage_num\tblock_num\tpar_num\tline_num\tword_num\tleft\ttop\twidth\theight\tconf\ttext",
	"5\t1\t1\t1\t1\t1\t10\t20\t60\t20\t95\tSign",
	"5\t1\t1\t1\t1\t2\t75\t20\t30\t20\t91\tin",
	"5\t1\t1\t1\t2\t1\t10\t50\t80\t20\t88\tFeed",
) . "\n");
my $log = "$dir/sway.log";
write_file($log, '');

write_exec("$bin/swaymsg", <<'SH');
#!/bin/sh
if [ "$1" = "-t" ] && [ "$2" = "command" ]; then
	printf '%s\n' "$3" >> "$FAKE_SWAY_LOG"
	echo '[{"success": true}]'
	exit 0
fi
if [ "$1" = "-t" ] && [ "$2" = "get_tree" ]; then
	cat "$FAKE_SWAY_TREE"
	exit 0
fi
if [ "$1" = "-t" ] && [ "$2" = "get_outputs" ]; then
	cat "$FAKE_SWAY_OUT"
	exit 0
fi
echo '[]'
exit 0
SH
write_exec("$bin/grim", <<'SH');
#!/bin/sh
for last do :; done
printf 'PNG' > "$last"
exit 0
SH
write_exec("$bin/tesseract", <<'SH');
#!/bin/sh
cat "$FAKE_SWAY_TSV"
exit 0
SH

my %fake_env = (
	PATH => "$bin:$ENV{'PATH'}",
	HOME => $ENV{'HOME'} // '/tmp',
	XDG_RUNTIME_DIR => $run,
	SWAYSOCK => "$run/sway-ipc.9.8.sock",
	WAYLAND_DISPLAY => 'wayland-test',
	JAWNOS_DESKTOP_BACKEND => 'sway',
	FAKE_SWAY_TREE => "$dir/tree.json",
	FAKE_SWAY_OUT => "$dir/out.json",
	FAKE_SWAY_TSV => "$dir/ocr.tsv",
	FAKE_SWAY_LOG => $log,
);

sub run_sway_script {
	my (@args) = @_;
	local %ENV = (%ENV, %fake_env);
	delete @ENV{qw(DISPLAY WAYLAND_DISPLAY SWAYSOCK XDG_SESSION_TYPE)};
	@ENV{qw(WAYLAND_DISPLAY SWAYSOCK XDG_RUNTIME_DIR)} =
		($fake_env{WAYLAND_DISPLAY}, $fake_env{SWAYSOCK}, $fake_env{XDG_RUNTIME_DIR});
	my $pid = open(my $fh, '-|', $^X, $script, @args);
	die "could not run desktop_x11.pl: $!" unless defined $pid;
	local $/;
	my $out = <$fh> // '';
	close $fh;
	my $rc = $? >> 8;
	my $json = eval { JSON::PP::decode_json($out) };
	return ($rc, $json, $out);
}

# ---------------------------------------------------------------- package tools
{
	my ($rc, $json) = run_sway_script('--selftest');
	is($rc, 0, 'the reader selftest exits cleanly with the Sway checks');
	ok(ref $json eq 'HASH' && $json->{'ok'}, 'the selftest reports ok');
	is_deeply($json->{'failed'} || [], [], 'no selftest checks failed');
	ok(($json->{'checks'} || 0) >= 15, 'the Sway parser checks ran in the selftest');
}

# ---------------------------------------------------------------- status/window/windows
{
	my ($rc, $json) = run_sway_script('--status');
	is($rc, 0, 'Sway status exits cleanly');
	is($json->{'backend'}, 'sway', 'status names the Sway backend');
	ok($json->{'ok'} && $json->{'available'}, 'status reports the tools available');
	ok(!@{$json->{'missing'} || []}, 'with nothing missing');
	is($json->{'tools'}{'swaymsg'}, 1, 'swaymsg is probed');

	($rc, $json) = run_sway_script('--window');
	is($rc, 0, 'Sway window mode exits cleanly');
	ok($json->{'ok'}, 'Sway window mode reports ok');
	is($json->{'backend'}, 'sway', 'with the Sway backend');
	is($json->{'app'}, 'blueman-manager', 'the active window app');
	is($json->{'window_title'}, 'Bluetooth Devices', 'and its title');
	is_deeply($json->{'window_bounds'}, [ 333, 149, 1033, 649 ], 'and its screen bounds');
	is_deeply($json->{'screen'}, { width => 1366, height => 768 }, 'and the output size');

	($rc, $json) = run_sway_script('--windows');
	is($rc, 0, 'Sway windows mode exits cleanly');
	ok($json->{'ok'}, 'Sway windows mode reports ok');
	is($json->{'backend'}, 'sway', 'with the Sway backend');
	my $wins = ref $json->{'windows'} eq 'ARRAY' ? $json->{'windows'} : [];
	is(scalar @{$wins}, 3, 'the visible and scratchpad windows are listed');
	ok(!grep({ ($_->{'app'} // '') eq 'jawnos-voice-widget' } @{$wins}),
		'the floating Jawn widget is skipped');
	my ($blueman) = grep { $_->{'id'} == 102 } @{$wins};
	is($blueman->{'active'}, 1, 'the focused window is marked active');
	my ($scratch) = grep { $_->{'id'} == 104 } @{$wins};
	is($scratch->{'minimized'}, 1, 'a scratchpad window is listed minimized');
	is($scratch->{'floating'}, 0, 'and not floating');
	is($json->{'active_window_id'}, 102, 'the active window id is reported');
}

# ---------------------------------------------------------------- read (grim + tesseract)
{
	my ($rc, $json) = run_sway_script('--read');
	is($rc, 0, 'Sway read mode exits cleanly');
	ok($json->{'ok'}, 'Sway read mode reports ok');
	is($json->{'backend'}, 'sway', 'with the Sway backend');
	is($json->{'capture'}, 'window', 'capturing the active window region');
	is($json->{'line_count'}, 2, 'OCR lines are counted');
	is($json->{'text'}, "Sign in\nFeed", 'and flattened in reading order');
	my $nodes = ref $json->{'nodes'} eq 'ARRAY' ? $json->{'nodes'} : [];
	is(scalar @{$nodes}, 2, 'two OCR nodes are returned');
	is($nodes->[0]{'left'}, 343, 'with the window left offset added');
	is($nodes->[0]{'top'}, 169, 'and the window top offset added');
	like($nodes->[0]{'id'}, qr/^x[0-9a-f]{8}$/, 'with a stable OCR node id');
	is($nodes->[0]{'words'}[0]{'text'}, 'Sign', 'each word keeps its screen box');
}

# ---------------------------------------------------------------- actions
{
	write_file($log, '');
	my ($rc, $json) = run_sway_script('--act', 'minimize', '--target', 'bluetooth');
	is($rc, 0, 'Sway minimize exits cleanly');
	ok($json->{'ok'}, 'Sway minimize reports ok');
	is($json->{'window'}{'id'}, 102, 'matching the Bluetooth window');
	is_deeply($json->{'commands'}, [ [ 'swaymsg', '-t', 'command',
		'[con_id=102] move scratchpad' ] ], 'with the swaymsg criteria command');
	like(read_file($log), qr/\[con_id=102\] move scratchpad/,
		'and runs it through swaymsg');

	($rc, $json) = run_sway_script('--act', 'maximize', '--target', 'bluetooth');
	is($json->{'commands'}[0][3], '[con_id=102] fullscreen enable',
		'maximize is fullscreen on Sway');
	($rc, $json) = run_sway_script('--act', 'unmaximize', '--target', 'bluetooth');
	is($json->{'commands'}[0][3], '[con_id=102] fullscreen disable',
		'unmaximize turns fullscreen back off');
	($rc, $json) = run_sway_script('--act', 'activate', '--target', 'that');
	is($json->{'window'}{'id'}, 102, 'activate that picks the active window');
	is($json->{'commands'}[0][3], '[con_id=102] focus', 'and focuses it');
	($rc, $json) = run_sway_script('--act', 'close_window', '--target', 'jawnos');
	is($json->{'commands'}[0][3], '[con_id=101] kill', 'close sends kill');
	($rc, $json) = run_sway_script('--act', 'restore', '--target', 'scratch foot');
	is($json->{'commands'}[0][3], '[con_id=104] scratchpad show',
		'restore brings a scratchpad window back');
	($rc, $json) = run_sway_script('--act', 'restore', '--target', 'bluetooth');
	is($json->{'commands'}[0][3], '[con_id=102] focus',
		'restore of a normal window focuses it');
	($rc, $json) = run_sway_script('--act', 'gimp', '--target', 'bluetooth');
	ok(!$json->{'ok'}, 'an unknown action is refused');
}

# ---------------------------------------------------------------- compositor --read parity
{
	my $sock_path = "$run/jawnos-compositor.sock";
	unlink $sock_path;
	my $mode_file = "$dir/comp-mode";
	my $tsv_file = "$dir/comp.tsv";
	write_file($tsv_file, "level\tpage_num\tblock_num\tpar_num\tline_num\tword_num\tleft\ttop\twidth\theight\tconf\ttext\n"
		. "5\t1\t1\t1\t1\t1\t10\t12\t40\t14\t95\tHello\n"
		. "5\t1\t1\t1\t2\t1\t8\t30\t50\t14\t93\tWorld\n");
	my $child = fork();
	die "fork failed: $!" unless defined $child;
	if (!$child) {
		open(STDOUT, '>', '/dev/null');
		open(STDERR, '>', '/dev/null');
		require IO::Socket::UNIX;
		my $srv = IO::Socket::UNIX->new(
			Type => SOCK_STREAM, Local => $sock_path, Listen => 5)
			or exit 1;
		while (my $c = $srv->accept) {
			my $cmd = <$c>;
			$cmd = '' unless defined $cmd;
			chomp $cmd;
			my $mode = 'native';
			if (open(my $mf, '<', $mode_file)) {
				$mode = <$mf> // 'native';
				chomp $mode;
				close $mf;
			}
			my $windows = $mode eq 'page'
				? [ { kind => 'page', id => 'window_abc', app => 'mail',
					name => 'Inbox', x => 100, y => 50, w => 300, h => 200,
					visible => 1, focused => 1, desk => 1, stack => 1,
					surface => 1, occluded => 0, fullscreen => 0 } ]
				: [ { kind => 'native', id => 42, app => 'foot',
					name => 'foot', title => 'foot', x => 100, y => 50,
					w => 300, h => 200, mapped => 1, visible => 1,
					focused => 1, desk => 1, stack => 1, surface => 1,
					occluded => 0 } ];
			my $reply;
			if ($cmd =~ /^list/) {
				$reply = { ok => 1, backend => 'jawnos-compositor',
					page_surfaces => 1, active_desk => 1,
					usable => [ 0, 0, 1280, 720 ], windows => $windows };
			} elsif ($cmd =~ /^page-snapshot\s+(\S+)\s+(\S+)/) {
				write_file($2, "P6\n1 1\n255\n\0\0\0");
				$reply = { ok => 1, page_window => $1, path => $2,
					width => 300, height => 200, x => 147, y => 162, scale => 1 };
			} elsif ($cmd =~ /^snapshot\s+(\d+)\s+(\S+)/) {
				write_file($2, "P6\n1 1\n255\n\0\0\0");
				$reply = { ok => 1, id => int($1), path => $2,
					width => 300, height => 200, x => 207, y => 172, scale => 1 };
			} else {
				$reply = { ok => 0, error => 'unknown command' };
			}
			print {$c} JSON::PP->new->utf8->encode($reply), "\n";
			close $c;
		}
		exit 0;
	}
	my $deadline = time() + 5;
	while (!-S $sock_path && time() < $deadline) {
		select undef, undef, undef, 0.05;
	}
	ok(-S $sock_path, 'a fake compositor socket listens for the Guide reader');
	my $run_comp = sub {
		my ($mode, @args) = @_;
		write_file($mode_file, $mode);
		local %ENV = (%ENV,
			PATH => "$bin:$ENV{'PATH'}",
			HOME => $ENV{'HOME'} // '/tmp',
			JAWNOS_COMPOSITOR_SOCKET => $sock_path,
			JAWNOS_DESKTOP_BACKEND => 'jawnos',
			FAKE_SWAY_TSV => $tsv_file,
		);
		delete @ENV{qw(DISPLAY WAYLAND_DISPLAY SWAYSOCK)};
		my $pid = open(my $fh, '-|', $^X, $script, @args);
		die "could not run desktop_x11.pl: $!" unless defined $pid;
		local $/;
		my $out = <$fh> // '';
		close $fh;
		my $rc = $? >> 8;
		my $json = eval { JSON::PP::decode_json($out) };
		return ($rc, $json, $out);
	};
	my ($rc, $json) = $run_comp->('native', '--read');
	is($rc, 0, 'compositor read exits cleanly for a native row');
	ok($json->{'ok'}, 'native row read reports ok');
	is($json->{'backend'}, 'jawnos', 'with the compositor backend');
	is($json->{'kind'}, 'native', 'and native kind');
	is($json->{'window_id'}, 42, 'with the native window id');
	is($json->{'text'}, "Hello\nWorld", 'and its OCR text');
	is($json->{'line_count'}, 2, 'counting OCR lines');
	my $n = $json->{'nodes'}[0];
	is($n->{'left'}, 217, 'native box left uses the snapshot origin (207 + 10)');
	is($n->{'top'}, 184, 'and top uses the snapshot origin (172 + 12)');
	is($n->{'words'}[0]{'left'}, 217, 'word boxes use the snapshot origin too');
	is_deeply($json->{'window_bounds'}, [ 100, 50, 400, 250 ],
		'native window bounds stay the layout box');

	($rc, $json) = $run_comp->('page', '--read');
	is($rc, 0, 'compositor read exits cleanly for a page row');
	ok($json->{'ok'}, 'page row read reports ok');
	is($json->{'backend'}, 'jawnos', 'with the compositor backend');
	is($json->{'kind'}, 'page', 'and page kind');
	is($json->{'window_id'}, 'window_abc', 'with the page row id');
	is($json->{'surface'}, 1, 'reporting its bound surface');
	is($json->{'text'}, "Hello\nWorld", 'and its OCR text');
	$n = $json->{'nodes'}[0];
	is($n->{'left'}, 157, 'page box left uses the snapshot origin (147 + 10)');
	is($n->{'top'}, 174, 'and top uses the snapshot origin (162 + 12)');
	is($n->{'words'}[0]{'left'}, 157, 'page word boxes use the snapshot origin too');
	is_deeply($json->{'window_bounds'}, [ 100, 50, 400, 250 ],
		'page window bounds stay the layout box');

	kill 'TERM', $child;
	waitpid($child, 0);
}

# ---------------------------------------------------------------- worker env discovery
{
	require "$root/perl/remote_input.pl";
	SKIP: {
		my $sock3;
		eval {
			require IO::Socket::UNIX;
			$sock3 = IO::Socket::UNIX->new(
				Type => SOCK_STREAM,
				Local => "$run/wayland-7",
				Listen => 1,
			);
			my $sock4 = IO::Socket::UNIX->new(
				Type => SOCK_STREAM,
				Local => "$run/sway-ipc.9.7.sock",
				Listen => 1,
			);
			die "no sockets" unless $sock3 && $sock4;
		};
		skip 'unix sockets are unavailable', 4 if $@;
		local %ENV = (%ENV, XDG_RUNTIME_DIR => $run);
		delete @ENV{qw(WAYLAND_DISPLAY SWAYSOCK XDG_SESSION_TYPE DISPLAY)};
		is(remote_input::wayland_session(), 1,
			'a worker with only XDG_RUNTIME_DIR finds the Wayland session');
		is($ENV{'WAYLAND_DISPLAY'}, 'wayland-7', 'by discovering the wayland socket');
		like($ENV{'SWAYSOCK'} // '', qr{/sway-ipc\.9\.7\.sock$},
			'and the Sway session socket');
		unlike($ENV{'DISPLAY'} // '', qr/^:/,
			'without falling back to an X display on a Wayland session');
	}
}

like(read_file("$root/scripts/desktop_x11.pl"), qr/^sub parse_sway_windows\b/m,
	'the reader owns one Sway tree parser');
like(read_file("$root/perl/remote_input.pl"), qr/^sub discover_wayland_env\b/m,
	'remote input discovers the Wayland/Sway sockets');
like(read_file("$root/perl/help/topics_features.pl"), qr/native Wayland windows/,
	'the help topic says the Guide reads native Wayland windows');
like(read_file("$root/docs/desktop-wayland.md"), qr/Guide desktop read\/control on Sway/,
	'the desktop plan records the Guide Sway backend');

done_testing();
