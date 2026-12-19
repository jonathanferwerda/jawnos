#!/usr/bin/perl
# tests-for: scripts/desktop_webui_probe.js .agents/skills/desktop-webui-diagnostics/SKILL.md
# covers:    The real desktop page probe: attaches to a Qt WebEngine DevTools
#            port over CDP with no Chromium spawn and no screenshot by default,
#            reports the page's structured facts, and explains how to open the
#            port when none is listening. The skill tells an agent the order to
#            reach for live snapshot, Qt DevTools, Qt probe, headless probe and
#            screen.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../qa/lib", "t/lib";
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use IO::Socket::INET;
use IPC::Open3 qw(open3);
use POSIX qw(_exit setsid);
use Symbol qw(gensym);
use Time::HiRes qw(sleep);
use Test::More;

my $root = "$FindBin::Bin/..";
my $script = "$root/scripts/desktop_webui_probe.js";
my $skill = "$root/.agents/skills/desktop-webui-diagnostics/SKILL.md";

ok(-f $script, 'scripts/desktop_webui_probe.js exists');
ok(-f $skill, 'desktop-webui-diagnostics skill exists');

my $skill_text = eval { read_file($skill) } // '';
my ($front) = $skill_text =~ /\A---\n(.*?)\n---\n/s;
ok(defined $front, 'the skill has a frontmatter block');
like($front // '', qr/^name:\s*desktop-webui-diagnostics\s*$/m, 'with its name');
like($front // '', qr/^description:\s*\S.+$/m, 'and a description');
for my $needle ('QTWEBENGINE_REMOTE_DEBUGGING', 'desktop_webui_probe.js', 'qt.env',
	'"mode":"live"', 'screen', 'webkit_probe.py') {
	like($skill_text, qr/\Q$needle\E/, "the skill names $needle");
}

sub run_cmd {
	my (@cmd) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, @cmd);
	close $in;
	local $/;
	my $text = <$out> // '';
	my $etext = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return ($? >> 8, $text . $etext);
}

sub free_port {
	my $s = IO::Socket::INET->new(
		LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 1, ReuseAddr => 1)
		or return 0;
	my $port = $s->sockport;
	close $s;
	return $port;
}

require Node;
my $node_info = Node::resolve();
my $node = $node_info ? $node_info->{'command'} : '';
my @node_args = $node_info ? @{ $node_info->{'args'} || [] } : ();

SKIP: {
	skip 'no node with WebSocket is installed', 4 unless length $node;
	my ($rc, undef) = run_cmd($node, @node_args, '--check', $script);
	is($rc, 0, 'scripts/desktop_webui_probe.js passes node --check');

	my ($sw, $out) = run_cmd($node, @node_args, $script, '--selftest');
	is($sw, 0, 'the selftest exits 0');
	like($out, qr/selftest ok/, 'and says so');

	subtest 'closed port explains how to enable it' => sub {
		my $port = free_port();
		plan skip_all => 'no free loopback port' unless $port;
		my ($ec, $err) = run_cmd($node, @node_args, $script, $port, '--timeout', '700');
		isnt($ec, 0, 'a closed port exits non-zero');
		like($err, qr/QTWEBENGINE_REMOTE_DEBUGGING/, 'and names the setting to add');
		like($err, qr/qt\.env/, 'and where it goes');
	};
}

# The real thing when the desktop engine is installed: a Qt WebEngine page
# exposes its page target on the DevTools port and the probe reads JS from it.
subtest 'attaches to a real Qt WebEngine page over CDP' => sub {
	plan skip_all => 'no node with WebSocket is installed' unless length $node;
	my $xvfb = `command -v xvfb-run 2>/dev/null`;
	chomp $xvfb if defined $xvfb;
	plan skip_all => 'xvfb-run is not installed' unless defined $xvfb && length $xvfb;
	my $qtok = system('python3', '-c', 'import PySide6.QtWebEngineWidgets') == 0;
	plan skip_all => 'python3 PySide6 Qt WebEngine is not available' unless $qtok;

	my $port = free_port();
	plan skip_all => 'no free loopback port' unless $port;
	my $tmp = tempdir(CLEANUP => 1);
	my $py = "$tmp/qt_fixture.py";
	open(my $fh, '>', $py) or die "$py: $!\n";
	print {$fh} <<'PY';
import os, sys
os.environ.setdefault("QT_QPA_PLATFORMTHEME", "generic")
os.environ.setdefault("QTWEBENGINE_CHROMIUM_FLAGS", "--disable-gpu --no-sandbox --disable-dev-shm-usage")
os.environ.setdefault("QTWEBENGINE_DISABLE_SANDBOX", "1")
from PySide6.QtCore import QTimer
from PySide6.QtWidgets import QApplication
from PySide6.QtWebEngineWidgets import QWebEngineView
app = QApplication([])
view = QWebEngineView()
view.setHtml('<html><head><title>Desktop Probe Fixture</title></head>'
             '<body><button id="b">Hi</button>'
             '<script>window.probeVal=41+1;</script></body></html>')
view.show()
QTimer.singleShot(18000, app.quit)
app.exec()
PY
	close $fh;

	my $pid = fork();
	plan skip_all => "fork: $!" unless defined $pid;
	if (!$pid) {
		setsid();
		$ENV{'QTWEBENGINE_REMOTE_DEBUGGING'} = $port;
		$ENV{'QT_QPA_PLATFORM'} = 'xcb';
		exec('xvfb-run', '-a', 'python3', $py) or _exit(127);
	}
	my $out = '';
	my $code = 1;
	my $ready = 0;
	require HTTP::Tiny;
	my $tiny = HTTP::Tiny->new(timeout => 1, keep_alive => 0);
	for (1 .. 40) {
		my $r = $tiny->get("http://127.0.0.1:$port/json/list");
		if (($r->{'status'} || 0) == 200 && ($r->{'content'} // '') =~ /"type"\s*:\s*"page"/) {
			$ready = 1;
			last;
		}
		sleep 0.25;
	}
	if ($ready) {
		($code, $out) = run_cmd($node, @node_args, $script, $port, '--json', '--timeout', '6000',
			'--settle', '0', '--expr', 'window.probeVal');
	}
	kill 'KILL', -$pid;
	waitpid($pid, 0);

	ok($ready, 'Qt WebEngine exposed a page target on the DevTools port');
	SKIP: {
		skip 'the Qt fixture did not start', 7 unless $ready;
		is($code, 0, 'the probe exits 0 against the live Qt page') or diag(substr($out, 0, 500));
		require JSON::PP;
		my $rec = eval { JSON::PP->new->utf8->decode($out) } || {};
		ok(ref $rec eq 'HASH' && $rec->{'ok'}, 'the report is ok');
		is($rec->{'title'} // '', 'Desktop Probe Fixture', 'and names the page title');
		ok(($rec->{'nodes'} // 0) >= 2, 'and counts the page nodes');
		ok($rec->{'qtEngine'}, 'and confirms the Qt WebEngine engine');
		ok(!$rec->{'screenshot'}, 'and takes no screenshot by default');
		my ($ex) = grep { ($_->{'expr'} // '') eq 'window.probeVal' } @{ $rec->{'expr'} || [] };
		is(($ex && $ex->{'ok'}) ? $ex->{'value'} : undef, 42, 'and evaluates --expr in the page');
	}
};

done_testing();
