# tests-for: scripts/webui_audit.pl public/js/universal/09_webui_diag.js docs/AGENTS-web.md
# covers:    webui_audit.pl asks the connected WebUI pages for their real numbers
#            (windows, live/pending timers and callbacks, frame pacing, long
#            tasks, heap, DOM size, console, surface) through the webuiDiag
#            console command, collects the answer files and removes them, and
#            adds the server power context from power_audit.pl and samples each
#            local JawnOS client process tree (jawnos-desktop / jawnos-qt /
#            jawnos-browse and their Qt WebEngine children) with --pid --no-log.
#            The page snapshot carries the new fields and wraps the scheduler
#            without counting the diagnostic's own timers.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use JSON::PP ();

my $root = "$FindBin::Bin/..";
require "$root/scripts/webui_audit.pl";

sub fixture_snapshot {
	return {
		at => 1700000000000, href => 'https://127.0.0.1:3001/manager', title => 'JawnOS',
		surface => 'desktop-qt', visibility => 'visible', hidden => 0, fullscreen => 0,
		viewport => { width => 1440, height => 900, dpr => 1 },
		screen => { width => 1920, height => 1080 },
		userAgent => 'Mozilla/5.0 QtWebEngine/6.8', platform => 'Linux x86_64',
		hardware => { cores => 8, deviceMemoryGb => 8 },
		sampleSeconds => 4,
		windows => {
			total => 4, open => 3, minimized => 1, hidden => 0,
			apps => [ { app => 'clock', count => 2 }, { app => 'notes', count => 1 }, { app => 'music', count => 1 } ],
		},
		timers => {
			intervals => 9, timeouts => 2, rafs => 1,
			intervalRuns => 36, timeoutRuns => 0, rafRuns => 240, windowSeconds => 4,
		},
		domNodes => 4821,
		memory => { usedBytes => 55500000, totalBytes => 80000000, limitBytes => 400000000 },
		jank => { frames => 180, fps => 45, avgFrameMs => 22.2, p95FrameMs => 48, maxGapMs => 130, jankyFrames => 18, longFrames => 4, hiddenDuring => 0 },
		longTasks => { count => 2, totalMs => 180, maxMs => 110 },
		history => [
			{ t => 100, hidden => 1 },
			{ t => 99, fps => 59, maxGapMs => 20, jankyFrames => 0 },
			{ t => 98, fps => 42, maxGapMs => 90, jankyFrames => 4, video => { droppedDelta => 9, stallsDelta => 2 } },
			{ t => 97, fps => 31, maxGapMs => 130, jankyFrames => 12, video => { droppedDelta => 0, stallsDelta => 0 } },
		],
		console => [
			{ t => 1, level => 'error', message => 'boom' },
			{ t => 2, level => 'warn', message => 'careful' },
			{ t => 3, level => 'log', message => 'hello' },
		],
		videos => [ { paused => 0, ended => 0 }, { paused => 1, ended => 0 } ],
		resources => { count => 42, totalTransferBytes => 900000 },
	};
}

subtest 'the page snapshot normalizes into the audit record' => sub {
	my $p = &webui_audit_page(fixture_snapshot());
	is($p->{'surface'}, 'desktop-qt', 'names the client surface');
	is($p->{'windows'}{'total'}, 4, 'total windows');
	is($p->{'windows'}{'open'}, 3, 'open windows');
	is($p->{'windows'}{'minimized'}, 1, 'minimized windows');
	is($p->{'windows'}{'apps'}[0]{'app'}, 'clock', 'the top app is named');
	is($p->{'windows'}{'apps'}[0]{'count'}, 2, 'with its window count');
	is($p->{'timers'}{'intervals'}, 9, 'live intervals');
	is($p->{'timers'}{'interval_runs'}, 36, 'interval callbacks in the window');
	is($p->{'timers'}{'raf_runs'}, 240, 'rAF callbacks in the window');
	is($p->{'dom_nodes'}, 4821, 'DOM node count');
	is($p->{'cores'}, 8, 'hardware cores');
	is($p->{'console'}{'errors'}, 1, 'one console error');
	is($p->{'console'}{'warnings'}, 1, 'one console warning');
	is($p->{'videos'}{'count'}, 2, 'two video elements');
	is($p->{'videos'}{'playing'}, 1, 'one is playing');
	is($p->{'history'}{'visible_seconds'}, 3, 'hidden buckets are left out of the visible seconds');
	is($p->{'history'}{'janky_seconds'}, 2, 'two janky seconds');
	is($p->{'history'}{'worst_fps'}, 31, 'worst fps');
	is($p->{'history'}{'video_dropped'}, 9, 'video dropped frames in the history');
	is($p->{'history'}{'video_stalls'}, 2, 'video stalls in the history');
};

subtest 'the report and its human form carry the page numbers and the power context' => sub {
	my $power = {
		ok => 1, window_seconds => 5, cores => 8,
		totals => { processes => 12, cpu_pct => 12.34, cpu_pct_of_machine => 1.54, wakeups_per_s => 40, rss_mb => 905, pss_available => 0 },
		groups => [
			{ name => 'manager', cpu_pct => 5.2, rss_mb => 300, processes => 4 },
			{ name => 'websocket', cpu_pct => 3.1, rss_mb => 120, processes => 2 },
		],
		processes => [
			{ name => 'p1', pid => 101, cpu_pct => 4.5, rss_mb => 100 },
		],
		log => { jobs => [ { name => 'guide', total_cpu_s => 2, runs => 5 } ] },
	};
	my $report = &webui_audit_report({
		host => 'test-box', seconds => 4, sent => 1,
		snapshots => [ fixture_snapshot() ],
		power => $power,
		clients => [ {
			name => 'jawnos-desktop', pid => 4242, cmd => '/usr/bin/python3 /opt/jawnos/desktop/jawnos-desktop --engine qt',
			sample => {
				ok => 1, window_seconds => 3, cores => 8,
				totals => { processes => 6, cpu_pct => 42.1, cpu_pct_of_machine => 5.26, wakeups_per_s => 80, rss_mb => 700, pss_mb => 620, pss_available => 1 },
				processes => [ { name => 'QtWebEngineProcess', pid => 4250, cpu_pct => 30.5, pss_mb => 400 } ],
			},
		} ],
	});
	ok($report->{'ok'}, 'report ok');
	is($report->{'host'}, 'test-box', 'names the host');
	is(scalar @{ $report->{'pages'} }, 1, 'one page');
	is($report->{'pages'}[0]{'timers'}{'raf_runs'}, 240, 'the page record keeps the real numbers');
	is($report->{'power'}{'totals'}{'cpu_pct'}, 12.34, 'the power totals are carried');
	is($report->{'clients'}[0]{'pid'}, 4242, 'the local client tree is carried');
	my $text = &webui_audit_human($report, { top => 10 });
	like($text, qr/^webui audit - test-box$/m, 'names the host');
	like($text, qr/pages answered: 1/, 'says how many pages answered');
	like($text, qr/--- page 1: desktop-qt \| https:\/\/127\.0\.0\.1:3001\/manager \| JawnOS ---/, 'names the surface and page');
	like($text, qr/visibility visible \| viewport 1440x900\@1 \| screen 1920x1080/, 'reports the viewport');
	like($text, qr/windows: 4 total, 3 open, 1 minimized, 0 hidden \| apps: clock\(2\), notes\(1\), music\(1\)/, 'reports the windows and apps');
	like($text, qr/timers: 9 intervals live, 2 timeouts pending, 1 rAF pending \| in 4s: 36 interval callbacks, 0 timeout callbacks, 240 rAF callbacks/, 'reports the scheduler load');
	like($text, qr/frame pacing \(4s window\): 180 frames, 45 fps avg, avg frame 22\.2ms, p95 48ms, max gap 130ms, 18 janky \(>50ms\), 4 long \(>100ms\)/, 'reports frame pacing');
	like($text, qr/long tasks in window: 2 \(180ms total, worst 110ms\)/, 'reports long tasks');
	like($text, qr/heap: 52\.9 MB used of 381\.5 MB \| DOM nodes: 4821 \| resources: 42 \(0\.9 MB\)/, 'reports heap, DOM and resources');
	like($text, qr/rolling 3m: 2 janky second\(s\) of 3 visible, worst fps 31, video dropped \+9, stalls 2/, 'summarises the rolling history');
	like($text, qr/console: 1 error\(s\), 1 warning\(s\)/, 'reports the console counts');
	like($text, qr/client: Mozilla\/5\.0 QtWebEngine\/6\.8 \(Linux x86_64, 8 cores, 8 GB\)/, 'reports the client');
	like($text, qr/local client processes\n  jawnos-desktop pid 4242: 6 process\(es\), CPU 42\.10% of one core \(5\.26% of 8 cores\), wakeups 80\.0\/s, PSS 620 MB/, 'reports the local client process tree');
	like($text, qr/top processes: QtWebEngineProcess pid 4250 30\.50% cpu/, 'names the renderer process');
	like($text, qr/server context \(power_audit, 5\.0 s window, 8 cores\)/, 'heads the server context');
	like($text, qr/tree: 12 process\(es\), CPU 12\.34% of one core \(1\.54% of 8 cores\), wakeups 40\.0\/s, RSS 905 MB/, 'reports the tree totals');
	like($text, qr/top groups: manager 5\.20% cpu, 300 MB; websocket 3\.10% cpu, 120 MB/, 'reports the top groups');
	like($text, qr/top processes: p1 pid 101 4\.50% cpu/, 'reports the top processes');
	like($text, qr/log jobs: guide 2\.00s \(5 run\(s\)\)/, 'reports the log jobs');
};

subtest 'a page that did not answer is reported, and skipped power is named' => sub {
	my $report = &webui_audit_report({
		host => 'test-box', snapshots => [],
		power => { ok => 0, skipped => 1 },
	});
	my $text = &webui_audit_human($report, { top => 10 });
	like($text, qr/pages answered: 0/, 'zero pages');
	like($text, qr/no connected page answered/, 'says no page answered');
	like($text, qr/local client processes: none found/, 'says no local client process was found');
	like($text, qr/server context: skipped \(--no-power\)/, 'says the power context was skipped');
};

subtest 'asking the pages sends webuiDiag and collects and removes the answers' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $dir = "$tmp/.president/webui_diag";
	make_path($dir);
	my @called;
	my $asked = &webui_audit_ask({
		home => $tmp, seconds => 1, wait => 3,
		send => sub {
			my ($rid, $secs) = @_;
			push @called, [ $rid, $secs ];
			write_file("$dir/${rid}_abcd1234.json", JSON::PP->new->utf8->encode({ rid => $rid, snapshot => fixture_snapshot() }));
			return 1;
		},
	});
	is(scalar @called, 1, 'sent once');
	like($called[0][0], qr/^a\d+_[0-9a-f]{8}$/, 'the rid is an audit rid');
	is($called[0][1], 1, 'carries the sample seconds');
	ok($asked->{'sent'}, 'reports that it sent');
	is(scalar @{ $asked->{'snapshots'} }, 1, 'collects the snapshot');
	is($asked->{'snapshots'}[0]{'surface'}, 'desktop-qt', 'with its surface');
	my @left = glob("$dir/*.json");
	is(scalar @left, 0, 'removes the answer file as it reads it');
};

subtest 'no answer leaves the report empty without dying' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $asked = &webui_audit_ask({
		home => $tmp, seconds => 1, wait => 3,
		send => sub { return 1 },
	});
	ok($asked->{'sent'}, 'the command was sent');
	is(scalar @{ $asked->{'snapshots'} }, 0, 'no snapshot without an answer');
};

subtest 'client process discovery finds the desktop tree once and ignores lookalikes' => sub {
	is(&webui_audit_client_name_from_argv('/usr/bin/python3', '/home/x/.local/share/jawnos/desktop/jawnos-desktop', '--engine', 'qt'), 'jawnos-desktop', 'python3 running the desktop script');
	is(&webui_audit_client_name_from_argv('/usr/bin/env', 'python3', '/opt/jawnos/jawnos-qt'), 'jawnos-qt', 'env python3 running jawnos-qt');
	is(&webui_audit_client_name_from_argv('jawnos-desktop'), 'jawnos-desktop', 'a direct executable name');
	is(&webui_audit_client_name_from_argv('/usr/bin/grep', 'jawnos-desktop'), '', 'a grep naming the binary is not the app');
	is(&webui_audit_client_name_from_argv('/bin/sh', '-c', 'exec jawnos-desktop'), '', 'a shell command string is not the app');

	my $proc = tempdir(CLEANUP => 1);
	for my $pid ( 100 .. 104 ) { make_path("$proc/$pid"); }
	write_file("$proc/100/cmdline", join("\0", '/usr/bin/python3', '/home/x/.local/share/jawnos/desktop/jawnos-desktop', '--engine', 'qt', ''));
	write_file("$proc/100/stat", "100 (jawnos-desktop) S 1 100 100 0 -1\n");
	write_file("$proc/101/cmdline", join("\0", '/usr/bin/python3', '/home/x/desktop/jawnos-qt', ''));
	write_file("$proc/101/stat", "101 (jawnos-qt) S 100 101 101 0 -1\n");
	write_file("$proc/102/cmdline", join("\0", '/usr/lib/qt6/libexec/QtWebEngineProcess', '--type=renderer', ''));
	write_file("$proc/102/stat", "102 (QtWebEngineProc) S 100 102 102 0 -1\n");
	write_file("$proc/103/cmdline", join("\0", '/usr/bin/grep', 'jawnos-desktop', ''));
	write_file("$proc/103/stat", "103 (grep) S 1 103 103 0 -1\n");
	write_file("$proc/104/cmdline", join("\0", '/usr/bin/env', 'python3', '/opt/jawnos/desktop/jawnos-qt', ''));
	write_file("$proc/104/stat", "104 (jawnos-qt) S 1 104 104 0 -1\n");
	my $roots = &webui_audit_client_roots($proc);
	my @by_pid = sort { $a->{'pid'} <=> $b->{'pid'} } @$roots;
	is(scalar @by_pid, 2, 'two roots: the desktop launcher and the standalone qt shell');
	is($by_pid[0]{'pid'}, 100, 'the desktop pid');
	is($by_pid[0]{'name'}, 'jawnos-desktop', 'named jawnos-desktop');
	is($by_pid[1]{'pid'}, 104, 'the standalone qt shell');
	is($by_pid[1]{'name'}, 'jawnos-qt', 'named jawnos-qt');
};

subtest 'each local client root is sampled with power_audit --pid and --no-log' => sub {
	my @calls;
	my $clients = &webui_audit_clients({
		power_interval => 2,
		roots => [ { pid => 4242, name => 'jawnos-desktop', cmd => '/usr/bin/python3 jawnos-desktop' } ],
		power_run => sub {
			my ($interval, $hours, $o) = @_;
			push @calls, [ $interval, $hours, $o ];
			return { ok => 1, window_seconds => $interval, cores => 8, totals => { processes => 6, cpu_pct => 42.1, pss_mb => 620, pss_available => 1 } };
		},
	});
	is(scalar @calls, 1, 'sampled once per client root');
	is($calls[0][0], 2, 'with the power interval');
	is($calls[0][2]{'pid'}, 4242, 'with the client pid');
	ok($calls[0][2]{'no_log'}, 'and without the manager log');
	is($calls[0][2]{'root_name'}, 'jawnos-desktop', 'labelling the root as the client, not President master');
	is($clients->[0]{'name'}, 'jawnos-desktop', 'the client record keeps the name');
	is($clients->[0]{'pid'}, 4242, 'and the pid');
	is($clients->[0]{'sample'}{'totals'}{'cpu_pct'}, 42.1, 'and the sampled tree');
	my $none = &webui_audit_clients({ no_clients => 1, roots => [ { pid => 1 } ] });
	is(scalar @$none, 0, '--no-clients samples nothing');
};

subtest 'the power context is a seam and a skip' => sub {
	my @args;
	my $power = &webui_audit_power({
		power_interval => 3, log_hours => 1,
		power_run => sub {
			my ($interval, $hours) = @_;
			push @args, [ $interval, $hours ];
			return { ok => 1, window_seconds => $interval, cores => 8, totals => { cpu_pct => 1.5 } };
		},
	});
	is($args[0][0], 3, 'passes the interval');
	is($args[0][1], 1, 'passes the log hours');
	ok($power->{'ok'}, 'keeps the power report');
	is($power->{'totals'}{'cpu_pct'}, 1.5, 'with its totals');
	my $skipped = &webui_audit_power({ no_power => 1 });
	ok($skipped->{'skipped'}, '--no-power skips the server context');
};

subtest 'the script and the page snapshot carry the contract' => sub {
	my $src = read_file("$root/scripts/webui_audit.pl");
	like($src, qr/webuiDiag/, 'asks with the webuiDiag console command');
	like($src, qr/\.president\/webui_diag/, 'reads the answer folder');
	like($src, qr/power_audit\.pl/, 'runs power_audit.pl for context');
	like($src, qr/Websocket::send\('server'/, 'sends through the manager websocket');
	like($src, qr/--no-clients/, 'can skip the local client sampling');
	like($src, qr/webui_audit_client_roots/, 'finds the local client process trees');
	like($src, qr/--root-name/, 'and labels the client tree root');
	my $js = read_file("$root/public/js/universal/09_webui_diag.js");
	like($js, qr/window\.setInterval = function/, 'the page counts live intervals');
	like($js, qr/window\.requestAnimationFrame = function/, 'and live rAF callbacks');
	like($js, qr/timerGone\(id\)/, 'and removes cleared or fired timers');
	like($js, qr/surface: surfaceName\(\)/, 'the snapshot reports the client surface');
	like($js, qr/windows: windowSummary\(\)/, 'and the open windows');
	like($js, qr/domNodes: domNodeCount\(\)/, 'and the DOM node count');
	like($js, qr/intervalRuns: timersAfter\.intervalRuns - timersBefore\.intervalRuns/, 'and the callbacks run in the window');
	unlike($js, qr/monitorBucket = setInterval\(/, 'the diagnostic uses the native scheduler for its own timers');
	unlike($js, qr/monitorStart\(\)|sampleBucket\(/, 'and runs no background frame monitor between requests');
	like($js, qr/function measureWindow\(seconds\)/, 'frame pacing is measured for the requested window');
};

subtest 'the page script parses with node when installed' => sub {
	my $node = `command -v node 2>/dev/null`;
	chomp $node;
	plan skip_all => 'node is not installed' unless length $node;
	my $rc = system($node, '--check', "$root/public/js/universal/09_webui_diag.js");
	is($rc, 0, 'public/js/universal/09_webui_diag.js passes node --check');
};

done_testing();
