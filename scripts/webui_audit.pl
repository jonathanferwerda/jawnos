#!/usr/bin/perl
# webui_audit.pl - real numbers from the connected JawnOS WebUI pages, with
# server-side power context from power_audit.pl beside them.
#
#   perl scripts/webui_audit.pl [--seconds N] [--wait SEC] [--power SEC]
#                               [--no-power] [--log-hours N] [--top N]
#                               [--root DIR] [--json] [--help]
#
# Sends the `webuiDiag` console command (the same one the Coding agent's webui
# live mode uses) to the pages connected to this machine's manager - the
# desktop app (jawnos-desktop), the Android app (jawnos-app) and any browser
# tab - and reads their answers from ~/.president/webui_diag. Each page answers
# with its own numbers: open windows and their apps, live/pending timers and
# callbacks run in the sample window, frame pacing, long tasks, JS heap, DOM
# size, resources and console errors. The audit then runs
# scripts/power_audit.pl for the Manager tree's CPU, wakeups and memory, and
# samples each local JawnOS client process tree (jawnos-desktop / jawnos-qt /
# jawnos-browse and their Qt WebEngine children) with power_audit.pl --pid, so
# the page's cost can be read against the server's and the renderer's.
#
# Read-only for the tree: the only files it touches are the diagnostic answer
# files the pages themselves POST, which it removes as it reads them.
use strict;
use warnings;

use FindBin qw($RealBin);
use JSON::PP ();
use Sys::Hostname qw(hostname);
use Time::HiRes qw(time sleep);

sub webui_audit_round {
	my ($value, $digits) = @_;
	return undef unless defined $value && $value =~ /^-?\d+(?:\.\d+)?$/;
	$digits = 2 unless defined $digits;
	return 0 + sprintf("%.${digits}f", $value);
}

sub webui_audit_usage {
	return <<'USAGE';
webui_audit.pl - real numbers from the connected WebUI pages plus power context

  perl scripts/webui_audit.pl [--seconds N] [--wait SEC] [--power SEC]
                              [--no-power] [--log-hours N] [--top N]
                              [--root DIR] [--json] [--help]

  --seconds N     sample window each page measures (default 4, max 15)
  --wait SEC      how long to wait for the pages to answer (default seconds+5,
                  min seconds+2, max 30)
  --power SEC     the power_audit.pl sample window in seconds (default 3)
  --no-power      skip the server power context
  --no-clients    skip the local JawnOS client process trees
  --client-pid N  sample this pid as a client process tree (repeatable)
  --jawn-web-pid N  sample a live jawn-web host pid's idle CPU/PSS/wakeups
                  and compare them with the roadmap targets (A11.2)
  --log-hours N   manager.log window for the power context (default 1)
  --top N         rows in the human group/process lists (default 10)
  --root DIR      the JawnOS tree holding config.json, power_audit.pl and
                  perl/Websocket.pl (default the script's own checkout)
  --json          print one stable JSON object instead of the tables
  --help          this text

Sends the `webuiDiag` console command to the connected pages of this machine
through perl/Websocket.pl, reads the answers from ~/.president/webui_diag and
removes them as it reads. Then runs scripts/power_audit.pl in --json mode over
the same window for the Manager tree, and once per local client process tree
(jawnos-desktop / jawnos-qt / jawnos-browse found in /proc, or a --client-pid)
with --pid and --no-log. Read-only for the tree.
USAGE
}

# ---- page snapshots ---------------------------------------------------------

# The rolling one-second history from 09_webui_diag.js into one summary line.
sub webui_audit_history_summary {
	my ($hist) = @_;
	$hist = [] unless ref $hist eq 'ARRAY';
	my %out = (
		visible_seconds => 0, janky_seconds => 0,
		video_dropped => 0, video_stalls => 0, worst_fps => undef,
	);
	for my $b ( @$hist ) {
		next unless ref $b eq 'HASH';
		next if $b->{'hidden'};
		$out{'visible_seconds'}++;
		my $fps = $b->{'fps'};
		if (defined $fps && $fps =~ /^\d/ && (!defined $out{'worst_fps'} || $fps < $out{'worst_fps'})) {
			$out{'worst_fps'} = $fps;
		}
		my $janky = ($b->{'jankyFrames'} || 0) > 0 || (defined $fps && $fps < 45);
		my $vid = ref $b->{'video'} eq 'HASH' ? $b->{'video'} : {};
		my $dropped = $vid->{'droppedDelta'} || 0;
		my $stalls = $vid->{'stallsDelta'} || 0;
		$janky = 1 if $dropped > 0 || $stalls > 0;
		$out{'janky_seconds'}++ if $janky;
		$out{'video_dropped'} += $dropped;
		$out{'video_stalls'} += $stalls;
	}
	return \%out;
}

# One page's snapshot (09_webui_diag.js) normalized to the audit's compact
# record. Fields a page did not send stay absent rather than becoming zero.
sub webui_audit_page {
	my ($snap) = @_;
	$snap = {} unless ref $snap eq 'HASH';
	my $sub = sub {
		my ($k) = @_;
		return ref $snap->{$k} eq 'HASH' ? $snap->{$k} : {};
	};
	my $win = $sub->('windows');
	my $tm = $sub->('timers');
	my $hw = $sub->('hardware');
	my $res = $sub->('resources');

	my @apps;
	my $raw_apps = ref $win->{'apps'} eq 'ARRAY' ? $win->{'apps'} : [];
	for my $a ( @$raw_apps ) {
		next unless ref $a eq 'HASH';
		my $name = $a->{'app'} // '';
		push @apps, {
			app => "$name",
			count => 0 + ($a->{'count'} // 0),
		};
	}

	my @console = ref $snap->{'console'} eq 'ARRAY' ? @{ $snap->{'console'} } : ();
	my ($errors, $warnings, $logs) = (0, 0, 0);
	for my $line ( @console ) {
		next unless ref $line eq 'HASH';
		my $level = $line->{'level'} // '';
		$errors++ if $level eq 'error';
		$warnings++ if $level eq 'warn';
		$logs++ if $level eq 'log';
	}

	my @videos = ref $snap->{'videos'} eq 'ARRAY' ? @{ $snap->{'videos'} } : ();
	my $playing = grep { ref $_ eq 'HASH' && !$_->{'paused'} && !$_->{'ended'} } @videos;

	return {
		surface => (($snap->{'surface'} // '') eq '' ? 'unknown' : $snap->{'surface'}),
		href => $snap->{'href'} // '',
		title => $snap->{'title'} // '',
		visibility => $snap->{'visibility'} // '',
		hidden => $snap->{'hidden'} ? 1 : 0,
		fullscreen => $snap->{'fullscreen'} ? 1 : 0,
		online => (defined $snap->{'online'} ? ($snap->{'online'} ? 1 : 0) : undef),
		user_agent => $snap->{'userAgent'} // '',
		platform => $snap->{'platform'} // '',
		cores => (defined $hw->{'cores'} ? 0 + $hw->{'cores'} : undef),
		device_memory_gb => (defined $hw->{'deviceMemoryGb'} ? 0 + $hw->{'deviceMemoryGb'} : undef),
		viewport => (ref $snap->{'viewport'} eq 'HASH' ? $snap->{'viewport'} : {}),
		screen => (ref $snap->{'screen'} eq 'HASH' ? $snap->{'screen'} : {}),
		sample_seconds => 0 + ($snap->{'sampleSeconds'} // 0),
		windows => {
			total => 0 + ($win->{'total'} // 0),
			open => 0 + ($win->{'open'} // 0),
			minimized => 0 + ($win->{'minimized'} // 0),
			hidden => 0 + ($win->{'hidden'} // 0),
			apps => \@apps,
		},
		timers => {
			intervals => 0 + ($tm->{'intervals'} // 0),
			timeouts => 0 + ($tm->{'timeouts'} // 0),
			rafs => 0 + ($tm->{'rafs'} // 0),
			interval_runs => 0 + ($tm->{'intervalRuns'} // 0),
			timeout_runs => 0 + ($tm->{'timeoutRuns'} // 0),
			raf_runs => 0 + ($tm->{'rafRuns'} // 0),
			window_seconds => 0 + ($tm->{'windowSeconds'} // 0),
		},
		dom_nodes => 0 + ($snap->{'domNodes'} // 0),
		memory => $sub->('memory'),
		jank => $sub->('jank'),
		long_tasks => $sub->('longTasks'),
		history => &webui_audit_history_summary($snap->{'history'}),
		console => { errors => $errors, warnings => $warnings, logs => $logs },
		videos => { count => scalar @videos, playing => 0 + $playing },
		resources => {
			count => 0 + ($res->{'count'} // 0),
			transfer_bytes => 0 + ($res->{'totalTransferBytes'} // 0),
		},
	};
}

# ---- asking the connected pages ---------------------------------------------

sub webui_audit_home {
	return length($ENV{'HOME'} || '') ? $ENV{'HOME'} : '';
}

# Send the console command through the live tree's websocket worker, the same
# way scripts/open_app.pl does. $root is the house checkout holding config.json.
sub webui_audit_send_live {
	my ($root, $rid, $seconds) = @_;
	$root = "$RealBin/.." unless defined $root && length $root;
	my $ok = 0;
	my $err = '';
	eval {
		require Cwd;
		my $cwd = Cwd::getcwd();
		chdir $root or die "cannot chdir to $root: $!\n";
		$ENV{'PURPOSE'} = '';
		require './perl/Websocket.pl' unless defined &Websocket::send;
		my $cmd = &Websocket::console_command('webuiDiag', $rid, $seconds);
		$ok = &Websocket::send('server', { console => $cmd }) ? 1 : 0;
		$err = 'the live manager could not take the frame (is the websocket worker running?)' unless $ok;
		chdir $cwd;
		1;
	} or do {
		$err = "$@";
		$err =~ s/\s+/ /g;
	};
	return ($ok, $err);
}

# Ask the pages and collect their answer files. $opt->{send} (a coderef taking
# $rid, $seconds) is the test seam; otherwise the live path is used.
sub webui_audit_ask {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $seconds = (defined $opt->{'seconds'} && "$opt->{'seconds'}" =~ /^\d+(?:\.\d+)?$/) ? $opt->{'seconds'} + 0 : 4;
	$seconds = 1 if $seconds < 1;
	$seconds = 15 if $seconds > 15;
	my $wait = (defined $opt->{'wait'} && "$opt->{'wait'}" =~ /^\d+(?:\.\d+)?$/) ? $opt->{'wait'} + 0 : int($seconds) + 5;
	$wait = int($seconds) + 2 if $wait < int($seconds) + 2;
	$wait = 30 if $wait > 30;
	my $home = (defined $opt->{'home'} && length $opt->{'home'}) ? $opt->{'home'} : &webui_audit_home();
	my $dir = "$home/.president/webui_diag";
	my $rid = 'a' . int(time() * 1000) . '_' . sprintf('%08x', int(rand(0xffffffff)));

	my ($sent, $send_err) = (0, '');
	if (my $send = $opt->{'send'}) {
		my $r = eval { $send->($rid, $seconds) };
		$send_err = $@ unless defined $r;
		$send_err =~ s/\s+/ /g if defined $send_err;
		$sent = $r ? 1 : 0;
	}
	else {
		($sent, $send_err) = &webui_audit_send_live($opt->{'root'}, $rid, $seconds);
	}

	my (@snapshots, %seen);
	my $started = time();
	my $deadline = $started + $wait;
	while (time() < $deadline) {
		for my $file ( glob("$dir/${rid}_*.json") ) {
			next if $seen{$file}++;
			my $raw = '';
			if (open(my $fh, '<:raw', $file)) {
				local $/;
				$raw = <$fh> // '';
				close $fh;
			}
			my $doc = length $raw ? eval { JSON::PP->new->utf8->decode($raw) } : undef;
			push @snapshots, $doc->{'snapshot'} if ref $doc eq 'HASH' && ref $doc->{'snapshot'} eq 'HASH';
			unlink $file;
		}
		last if @snapshots && time() >= $started + $seconds + 0.8;
		sleep(0.2);
	}
	unlink glob("$dir/${rid}_*.json");
	return {
		sent => $sent,
		error => $send_err,
		seconds => $seconds,
		snapshots => \@snapshots,
	};
}

# ---- server context ---------------------------------------------------------

# power_audit.pl --json over the same window. A missing live tree or a bad
# report is context we do not have, not an audit failure.
sub webui_audit_power {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	return { ok => 0, skipped => 1 } if $opt->{'no_power'};
	my $interval = (defined $opt->{'power_interval'} && "$opt->{'power_interval'}" =~ /^\d+(?:\.\d+)?$/) ? $opt->{'power_interval'} + 0 : 3;
	return { ok => 0, skipped => 1 } if $interval <= 0;
	my $log_hours = (defined $opt->{'log_hours'} && "$opt->{'log_hours'}" =~ /^\d+$/) ? $opt->{'log_hours'} + 0 : 1;
	if (my $run = $opt->{'power_run'}) {
		my $r = eval { $run->($interval, $log_hours, $opt) };
		return ref $r eq 'HASH' ? $r : { ok => 0, error => 'the power audit returned no report' };
	}
	my $root = (defined $opt->{'root'} && length $opt->{'root'}) ? $opt->{'root'} : "$RealBin/..";
	my $script = "$root/scripts/power_audit.pl";
	return { ok => 0, error => "no power_audit.pl in $root" } unless -f $script;
	my @cmd = ($^X, $script, '--json', '--interval', $interval);
	push @cmd, '--no-log' if $opt->{'no_log'};
	push @cmd, '--log-hours', $log_hours unless $opt->{'no_log'};
	if (defined $opt->{'root_name'} && length $opt->{'root_name'}) {
		push @cmd, '--root-name', $opt->{'root_name'};
	}
	if (defined $opt->{'pid'} && $opt->{'pid'} =~ /^\d+$/) {
		push @cmd, '--pid', $opt->{'pid'};
	}
	open(my $fh, '-|', @cmd) or return { ok => 0, error => "cannot run power_audit.pl: $!" };
	local $/;
	my $out = <$fh> // '';
	close $fh;
	my $code = $? >> 8;
	my $report = eval { JSON::PP->new->utf8->decode($out) };
	unless (ref $report eq 'HASH') {
		return { ok => 0, error => 'power_audit.pl produced no report (exit ' . $code . ')' };
	}
	$report->{'ok'} = 1;
	return $report;
}

# ---- local client process trees ---------------------------------------------

our @WEBUI_AUDIT_CLIENT_NAMES = qw(jawnos-desktop jawnos-qt jawnos-browse);

# The JawnOS client name in an argv, or '' - only argv[0] itself or the script
# argument after an interpreter (python3 .../jawnos-desktop, env python3 ...),
# so a grep or a shell command naming the binary is not taken for the app.
sub webui_audit_client_name_from_argv {
	my (@argv) = @_;
	my %want = map { $_ => 1 } @WEBUI_AUDIT_CLIENT_NAMES;
	my $base = sub {
		my ($p) = @_;
		return '' unless defined $p && length $p;
		my ($b) = $p =~ m{([^/]+)$};
		return (defined $b && length $b) ? $b : $p;
	};
	my $first = $base->($argv[0]);
	return $first if $want{$first};
	return '' unless $first =~ /^(?:python(?:\d+(?:\.\d+)?)?|env|sh|bash)$/;
	for my $i ( 1, 2 ) {
		next unless defined $argv[$i];
		my $b = $base->($argv[$i]);
		return $b if $want{$b};
	}
	return '';
}

sub webui_audit_pid_ppid {
	my ($proc_root, $pid) = @_;
	return undef unless defined $pid && "$pid" =~ /^\d+$/;
	my $stat = '';
	if (open(my $fh, '<', "$proc_root/$pid/stat")) {
		local $/;
		$stat = <$fh> // '';
		close $fh;
	}
	return 0 + $1 if $stat =~ /\)\s+\S+\s+(\d+)\b/;
	return undef;
}

# Find the running local JawnOS client roots in a /proc-shaped tree. A
# launcher and the child it starts (jawnos-desktop -> jawnos-qt) are one tree,
# so only the ancestor is a root; the Qt WebEngine children are not roots, they
# come along in the ancestor's power_audit sample.
sub webui_audit_client_roots {
	my ($proc_root) = @_;
	$proc_root = '/proc' unless defined $proc_root && length $proc_root;
	my $self = $$;
	opendir(my $dh, $proc_root) or return [];
	my @pids = sort { $a <=> $b } grep { /^\d+$/ } readdir($dh);
	closedir $dh;
	my (@found, %matched);
	for my $pid ( @pids ) {
		next if $pid == $self;
		my $cmdline = '';
		if (open(my $fh, '<:raw', "$proc_root/$pid/cmdline")) {
			local $/;
			$cmdline = <$fh> // '';
			close $fh;
		}
		next unless length $cmdline;
		my @argv = grep { length } split /\0/, $cmdline;
		next unless @argv;
		my $name = &webui_audit_client_name_from_argv(@argv);
		next unless length $name;
		push @found, { pid => 0 + $pid, name => $name, cmd => join(' ', @argv) };
		$matched{0 + $pid} = 1;
	}
	my @roots;
	for my $c ( @found ) {
		my $ppid = &webui_audit_pid_ppid($proc_root, $c->{'pid'});
		my $under = 0;
		my %guard;
		while (defined $ppid && $ppid > 1 && !$guard{$ppid}++) {
			if ($matched{$ppid}) { $under = 1; last; }
			$ppid = &webui_audit_pid_ppid($proc_root, $ppid);
		}
		push @roots, $c unless $under;
	}
	return \@roots;
}

# Sample each local client tree with power_audit.pl --pid (no log: the manager
# log belongs to the server context).
sub webui_audit_clients {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	return [] if $opt->{'no_clients'};
	my $interval = (defined $opt->{'power_interval'} && "$opt->{'power_interval'}" =~ /^\d+(?:\.\d+)?$/) ? $opt->{'power_interval'} + 0 : 3;
	return [] if $interval <= 0;
	my $roots = ref $opt->{'roots'} eq 'ARRAY' ? $opt->{'roots'} : &webui_audit_client_roots($opt->{'proc_root'});
	my @clients;
	for my $root ( @$roots ) {
		next unless ref $root eq 'HASH';
		my $pid = $root->{'pid'};
		next unless defined $pid && "$pid" =~ /^\d+$/ && $pid > 0;
		my $sample = &webui_audit_power({
			root => $opt->{'root'},
			power_interval => $interval,
			no_log => 1,
			pid => $pid,
			root_name => $root->{'name'} // 'client',
			power_run => $opt->{'power_run'},
		});
		push @clients, {
			name => $root->{'name'} // 'client',
			pid => 0 + $pid,
			cmd => $root->{'cmd'} // '',
			sample => $sample,
		};
	}
	return \@clients;
}

# ---- A11.2 live jawn-web host measurement ---------------------------------

sub webui_audit_jawn_web_live {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $pid = int($opt->{'pid'} // 0);
	return undef unless $pid > 0;
	my $root = $opt->{'root'} || "$RealBin/..";
	my $shell = "$root/desktop/jawnos_desktop/jawn_web_shell.py";
	return { ok => 0, pid => $pid, error => "shell adapter not found ($shell)" }
		unless -f $shell;
	my $python = ( defined $ENV{'PYTHON'} && length $ENV{'PYTHON'} ) ? $ENV{'PYTHON'} : 'python3';
	my $seconds = 0 + ($opt->{'seconds'} // 4);
	$seconds = 1 if $seconds < 1;
	$seconds = 30 if $seconds > 30;
	local $ENV{'PYTHONPATH'} = ( defined $ENV{'PYTHONPATH'} && length $ENV{'PYTHONPATH'} ? "$ENV{'PYTHONPATH'}:" : '' ) . "$root/desktop";
	my $out = `'$python' -m jawnos_desktop.jawn_web_shell --measure-pid $pid --measure-seconds $seconds 2>&1`;
	my $sample = eval { JSON::PP->new->decode($out) };
	return { ok => 0, pid => $pid, error => "measure helper exited " . ( $? >> 8 ) }
		unless ref $sample eq 'HASH';
	return $sample;
}

# ---- report -----------------------------------------------------------------

sub webui_audit_report {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $snaps = ref $opt->{'snapshots'} eq 'ARRAY' ? $opt->{'snapshots'} : [];
	my @pages = map { &webui_audit_page($_) } @$snaps;
	my $host = defined $opt->{'host'} && length $opt->{'host'} ? $opt->{'host'} : hostname();
	my $power = ref $opt->{'power'} eq 'HASH' ? $opt->{'power'} : {};
	my $clients = ref $opt->{'clients'} eq 'ARRAY' ? $opt->{'clients'} : [];
	return {
		ok => 1,
		at => &webui_audit_round($opt->{'at'} // time(), 0),
		host => $host,
		seconds => 0 + ($opt->{'seconds'} // 4),
		sent => $opt->{'sent'} ? 1 : 0,
		error => $opt->{'error'} // '',
		pages => \@pages,
		power => $power,
		clients => $clients,
		clients_skipped => $opt->{'clients_skipped'} ? 1 : 0,
	};
}

sub webui_audit_human {
	my ($report, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $top = int($opts->{'top'} // 10);
	$top = 1 if $top < 1;

	my $out = 'webui audit - ' . ($report->{'host'} || 'this machine') . "\n";
	my $pages = ref $report->{'pages'} eq 'ARRAY' ? $report->{'pages'} : [];
	$out .= '  pages answered: ' . scalar(@$pages) . "\n";
	if (($report->{'error'} // '') ne '') {
		$out .= '  send note: ' . $report->{'error'} . "\n";
	}
	if (!@$pages) {
		$out .= "  no connected page answered. Open the JawnOS WebUI (jawnos-desktop, jawnos-app or a browser tab) on this machine and run again.\n";
	}

	my $n = 0;
	for my $p ( @$pages ) {
		$n++;
		my $head = '--- page ' . $n . ': ' . ($p->{'surface'} // 'unknown');
		$head .= ' | ' . ($p->{'href'} // '?');
		$head .= ' | ' . $p->{'title'} if ($p->{'title'} // '') ne '';
		$out .= "\n$head ---\n";

		my @meta;
		push @meta, 'visibility ' . (($p->{'visibility'} // '') ne '' ? $p->{'visibility'} : '?');
		push @meta, 'hidden' if $p->{'hidden'};
		push @meta, 'fullscreen' if $p->{'fullscreen'};
		my $vp = $p->{'viewport'} || {};
		if (ref $vp eq 'HASH' && defined $vp->{'width'}) {
			push @meta, sprintf('viewport %dx%d@%s', $vp->{'width'}, $vp->{'height'} // 0, $vp->{'dpr'} // 1);
		}
		my $scr = $p->{'screen'} || {};
		if (ref $scr eq 'HASH' && defined $scr->{'width'}) {
			push @meta, sprintf('screen %dx%d', $scr->{'width'}, $scr->{'height'} // 0);
		}
		$out .= '  ' . join(' | ', @meta) . "\n" if @meta;

		my $w = $p->{'windows'} || {};
		my @apps = map { $_->{'app'} . '(' . $_->{'count'} . ')' } @{ $w->{'apps'} || [] };
		my $app_text = @apps ? ' | apps: ' . join(', ', @apps) : '';
		$out .= sprintf("  windows: %d total, %d open, %d minimized, %d hidden%s\n",
			($w->{'total'} // 0), ($w->{'open'} // 0), ($w->{'minimized'} // 0), ($w->{'hidden'} // 0), $app_text);

		my $tm = $p->{'timers'} || {};
		my $tsec = ($tm->{'window_seconds'} // 0) > 0 ? $tm->{'window_seconds'} : ($p->{'sample_seconds'} // 0);
		$out .= sprintf("  timers: %d intervals live, %d timeouts pending, %d rAF pending | in %ss: %d interval callbacks, %d timeout callbacks, %d rAF callbacks\n",
			($tm->{'intervals'} // 0), ($tm->{'timeouts'} // 0), ($tm->{'rafs'} // 0), $tsec,
			($tm->{'interval_runs'} // 0), ($tm->{'timeout_runs'} // 0), ($tm->{'raf_runs'} // 0));

		my $j = $p->{'jank'} || {};
		if (ref $j eq 'HASH' && %$j) {
			$out .= sprintf("  frame pacing (%ss window): %d frames, %s fps avg, avg frame %sms, p95 %sms, max gap %sms, %d janky (>50ms), %d long (>100ms)\n",
				($p->{'sample_seconds'} // 0), ($j->{'frames'} // 0), ($j->{'fps'} // 0),
				($j->{'avgFrameMs'} // 0), ($j->{'p95FrameMs'} // 0), ($j->{'maxGapMs'} // 0),
				($j->{'jankyFrames'} // 0), ($j->{'longFrames'} // 0));
		}
		my $lt = $p->{'long_tasks'} || {};
		if (ref $lt eq 'HASH' && %$lt) {
			$out .= sprintf("  long tasks in window: %d (%sms total, worst %sms)\n",
				($lt->{'count'} // 0), ($lt->{'totalMs'} // 0), ($lt->{'maxMs'} // 0));
		}
		my $mem = $p->{'memory'} || {};
		my $heap = '';
		if (ref $mem eq 'HASH' && defined $mem->{'usedBytes'}) {
			$heap = sprintf('heap: %.1f MB used of %.1f MB | ', ($mem->{'usedBytes'} // 0) / 1048576, ($mem->{'limitBytes'} // 0) / 1048576);
		}
		my $res = $p->{'resources'} || {};
		$out .= sprintf("  %sDOM nodes: %d | resources: %d (%.1f MB)\n",
			$heap, ($p->{'dom_nodes'} // 0), ($res->{'count'} // 0), ($res->{'transfer_bytes'} // 0) / 1048576);

		my $h = $p->{'history'} || {};
		if (ref $h eq 'HASH' && ($h->{'visible_seconds'} // 0) > 0) {
			$out .= sprintf("  rolling 3m: %d janky second(s) of %d visible, worst fps %s, video dropped +%d, stalls %d\n",
				($h->{'janky_seconds'} // 0), ($h->{'visible_seconds'} // 0),
				(defined $h->{'worst_fps'} ? $h->{'worst_fps'} : '?'),
				($h->{'video_dropped'} // 0), ($h->{'video_stalls'} // 0));
		}
		my $con = $p->{'console'} || {};
		$out .= sprintf("  console: %d error(s), %d warning(s)\n",
			($con->{'errors'} // 0), ($con->{'warnings'} // 0));

		my @client;
		push @client, $p->{'platform'} if ($p->{'platform'} // '') ne '';
		push @client, $p->{'cores'} . ' cores' if defined $p->{'cores'};
		push @client, $p->{'device_memory_gb'} . ' GB' if defined $p->{'device_memory_gb'};
		my $ua = substr(($p->{'user_agent'} // ''), 0, 160);
		$out .= '  client: ' . $ua . (@client ? ' (' . join(', ', @client) . ')' : '') . "\n";
	}

	my $clients = ref $report->{'clients'} eq 'ARRAY' ? $report->{'clients'} : [];
	$out .= "\n";
	if ($report->{'clients_skipped'}) {
		$out .= "local client processes: skipped (--no-clients)\n";
	}
	elsif (!@$clients) {
		$out .= "local client processes: none found (no jawnos-desktop/jawnos-qt/jawnos-browse on this machine)\n";
	}
	else {
		$out .= "local client processes\n";
		for my $c ( @$clients ) {
			my $s = ref $c->{'sample'} eq 'HASH' ? $c->{'sample'} : {};
			my $label = ($c->{'name'} // 'client') . ' pid ' . ($c->{'pid'} // 0);
			if ($s->{'ok'}) {
				my $t = $s->{'totals'} || {};
				my $cores = $s->{'cores'} || 1;
				$out .= sprintf("  %s: %d process(es), CPU %.2f%% of one core (%.2f%% of %d cores), wakeups %.1f/s, %s %.0f MB\n",
					$label, ($t->{'processes'} // 0), ($t->{'cpu_pct'} // 0), ($t->{'cpu_pct_of_machine'} // 0), $cores,
					($t->{'wakeups_per_s'} // 0),
					($t->{'pss_available'} && defined $t->{'pss_mb'} ? 'PSS' : 'RSS'),
					($t->{'pss_available'} && defined $t->{'pss_mb'} ? $t->{'pss_mb'} : ($t->{'rss_mb'} // 0)));
				my @procs = @{ $s->{'processes'} || [] };
				if (@procs) {
					my $n = @procs > $top ? $top : scalar @procs;
					$out .= '    top processes: ' . join('; ', map {
						sprintf('%s pid %d %.2f%% cpu', ($_->{'name'} // '?'), ($_->{'pid'} // 0), ($_->{'cpu_pct'} // 0))
					} @procs[ 0 .. $n - 1 ]) . "\n";
				}
			}
			else {
				$out .= '  ' . $label . ': ' . ($s->{'error'} // 'no sample') . "\n";
			}
		}
	}

	my $jw = ref $report->{'jawn_web_live'} eq 'HASH' ? $report->{'jawn_web_live'} : {};
	if (%$jw) {
		if ($jw->{'ok'}) {
			my $meets = ref $jw->{'meets_targets'} eq 'HASH' ? $jw->{'meets_targets'} : {};
			$out .= sprintf("live jawn-web host pid %d (%.1fs window): CPU %.2f%% of one core, PSS %.1f MB, RSS %.1f MB, wakeups %.1f/s | targets: idle CPU <3%% %s, PSS <800 MB %s\n",
				($jw->{'pid'} // 0), ($jw->{'seconds'} // 0), ($jw->{'cpu_pct'} // 0), ($jw->{'pss_mb'} // 0), ($jw->{'rss_mb'} // 0), ($jw->{'wakeups_per_s'} // 0),
				($meets->{'idle_cpu'} ? 'pass' : 'fail'), ($meets->{'pss'} ? 'pass' : 'fail'));
		}
		else {
			$out .= 'live jawn-web host pid ' . ($jw->{'pid'} // 0) . ': ' . ($jw->{'error'} // 'no sample') . "\n";
		}
	}

	my $power = ref $report->{'power'} eq 'HASH' ? $report->{'power'} : {};
	$out .= "\n";
	if ($power->{'ok'}) {
		my $t = $power->{'totals'} || {};
		my $cores = $power->{'cores'} || 1;
		$out .= sprintf("server context (power_audit, %.1f s window, %d cores)\n",
			($power->{'window_seconds'} // 0), $cores);
		$out .= sprintf("  tree: %d process(es), CPU %.2f%% of one core (%.2f%% of %d cores), wakeups %.1f/s, %s %.0f MB\n",
			($t->{'processes'} // 0), ($t->{'cpu_pct'} // 0), ($t->{'cpu_pct_of_machine'} // 0), $cores,
			($t->{'wakeups_per_s'} // 0),
			($t->{'pss_available'} && defined $t->{'pss_mb'} ? 'PSS' : 'RSS'),
			($t->{'pss_available'} && defined $t->{'pss_mb'} ? $t->{'pss_mb'} : ($t->{'rss_mb'} // 0)));
		my @groups = @{ $power->{'groups'} || [] };
		if (@groups) {
			my $n = @groups > $top ? $top : scalar @groups;
			$out .= '  top groups: ' . join('; ', map {
				sprintf('%s %.2f%% cpu, %.0f MB', ($_->{'name'} // '?'), ($_->{'cpu_pct'} // 0),
					(defined $_->{'pss_mb'} ? $_->{'pss_mb'} : ($_->{'rss_mb'} // 0)))
			} @groups[ 0 .. $n - 1 ]) . "\n";
		}
		my @procs = @{ $power->{'processes'} || [] };
		if (@procs) {
			my $n = @procs > $top ? $top : scalar @procs;
			$out .= '  top processes: ' . join('; ', map {
				sprintf('%s pid %d %.2f%% cpu', ($_->{'name'} // '?'), ($_->{'pid'} // 0), ($_->{'cpu_pct'} // 0))
			} @procs[ 0 .. $n - 1 ]) . "\n";
		}
		my $log = ref $power->{'log'} eq 'HASH' ? $power->{'log'} : {};
		my @jobs = @{ $log->{'jobs'} || [] };
		if (@jobs) {
			my $n = @jobs > 5 ? 5 : scalar @jobs;
			$out .= '  log jobs: ' . join('; ', map {
				sprintf('%s %.2fs (%d run(s))', ($_->{'name'} // '?'), ($_->{'total_cpu_s'} // 0), ($_->{'runs'} // 0))
			} @jobs[ 0 .. $n - 1 ]) . "\n";
		}
	}
	elsif ($power->{'skipped'}) {
		$out .= "server context: skipped (--no-power)\n";
	}
	else {
		$out .= 'server context: ' . ($power->{'error'} // 'unavailable') . "\n";
	}
	return $out;
}

# ---- CLI --------------------------------------------------------------------

sub main {
	my @argv = @_;
	my %opt = (
		seconds => 4,
		wait => undef,
		power => 3,
		no_power => 0,
		no_clients => 0,
		client_pids => [],
		jawn_web_pid => undef,
		log_hours => 1,
		top => 10,
		root => "$RealBin/..",
		json => 0,
		help => 0,
	);
	for (my $i = 0; $i < @argv; $i++) {
		my $a = $argv[$i];
		if ($a eq '--help' || $a eq '-h') { $opt{'help'} = 1; }
		elsif ($a eq '--json') { $opt{'json'} = 1; }
		elsif ($a eq '--no-power') { $opt{'no_power'} = 1; }
		elsif ($a eq '--no-clients') { $opt{'no_clients'} = 1; }
		elsif ($a =~ /^--client-pid=(\d+)$/) { push @{ $opt{'client_pids'} }, $1; }
		elsif ($a eq '--client-pid' && defined $argv[$i + 1] && $argv[$i + 1] =~ /^\d+$/) { push @{ $opt{'client_pids'} }, $argv[++$i]; }
		elsif ($a =~ /^--jawn-web-pid=(\d+)$/) { $opt{'jawn_web_pid'} = 0 + $1; }
		elsif ($a eq '--jawn-web-pid' && defined $argv[$i + 1] && $argv[$i + 1] =~ /^\d+$/) { $opt{'jawn_web_pid'} = 0 + $argv[++$i]; }
		elsif ($a =~ /^--seconds=(.+)$/) { $opt{'seconds'} = $1; }
		elsif ($a eq '--seconds' && defined $argv[$i + 1]) { $opt{'seconds'} = $argv[++$i]; }
		elsif ($a =~ /^--wait=(.+)$/) { $opt{'wait'} = $1; }
		elsif ($a eq '--wait' && defined $argv[$i + 1]) { $opt{'wait'} = $argv[++$i]; }
		elsif ($a =~ /^--power=(.+)$/) { $opt{'power'} = $1; }
		elsif ($a eq '--power' && defined $argv[$i + 1]) { $opt{'power'} = $argv[++$i]; }
		elsif ($a =~ /^--log-hours=(\d+)$/) { $opt{'log_hours'} = $1; }
		elsif ($a eq '--log-hours' && defined $argv[$i + 1]) { $opt{'log_hours'} = $argv[++$i]; }
		elsif ($a =~ /^--top=(\d+)$/) { $opt{'top'} = $1; }
		elsif ($a eq '--top' && defined $argv[$i + 1]) { $opt{'top'} = $argv[++$i]; }
		elsif ($a =~ /^--root=(.+)$/) { $opt{'root'} = $1; }
		elsif ($a eq '--root' && defined $argv[$i + 1]) { $opt{'root'} = $argv[++$i]; }
		elsif ($a eq '--') { last; }
		else { print STDERR "webui_audit: unknown option $a (try --help)\n"; return 2; }
	}
	if ($opt{'help'}) { print &webui_audit_usage(); return 0; }
	if ("$opt{'seconds'}" !~ /^\d+(?:\.\d+)?$/ || $opt{'seconds'} <= 0 || $opt{'seconds'} > 15) {
		print STDERR "webui_audit: --seconds must be between 1 and 15\n";
		return 2;
	}
	if (defined $opt{'wait'} && ("$opt{'wait'}" !~ /^\d+(?:\.\d+)?$/ || $opt{'wait'} <= 0 || $opt{'wait'} > 30)) {
		print STDERR "webui_audit: --wait must be between 1 and 30\n";
		return 2;
	}
	if ("$opt{'power'}" !~ /^\d+(?:\.\d+)?$/ || $opt{'power'} < 0 || $opt{'power'} > 300) {
		print STDERR "webui_audit: --power must be between 0 and 300 seconds\n";
		return 2;
	}

	my $asked = &webui_audit_ask({
		root => $opt{'root'},
		seconds => $opt{'seconds'},
		wait => $opt{'wait'},
	});
	my $power = &webui_audit_power({
		root => $opt{'root'},
		no_power => $opt{'no_power'} || $opt{'power'} <= 0 ? 1 : 0,
		power_interval => $opt{'power'},
		log_hours => $opt{'log_hours'},
	});
	my $clients_skipped = ($opt{'no_clients'} || $opt{'power'} <= 0) ? 1 : 0;
	my @client_roots = map { { pid => 0 + $_, name => 'client', cmd => '' } } @{ $opt{'client_pids'} || [] };
	my $clients = $clients_skipped ? [] : &webui_audit_clients({
		root => $opt{'root'},
		power_interval => $opt{'power'},
		roots => (@client_roots ? \@client_roots : undef),
	});
	my $report = &webui_audit_report({
		snapshots => $asked->{'snapshots'},
		power => $power,
		clients => $clients,
		clients_skipped => $clients_skipped,
		seconds => $asked->{'seconds'},
		sent => $asked->{'sent'},
		error => $asked->{'error'},
	});

	if (defined $opt{'jawn_web_pid'}) {
		$report->{'jawn_web_live'} = &webui_audit_jawn_web_live({
			root => $opt{'root'},
			pid => $opt{'jawn_web_pid'},
			seconds => ($opt{'power'} > 0 ? $opt{'power'} : $opt{'seconds'}),
		});
	}

	if ($opt{'json'}) {
		print JSON::PP->new->canonical->encode($report), "\n";
		return 0;
	}
	print &webui_audit_human($report, { top => $opt{'top'} });
	return 0;
}

exit(main(@ARGV)) unless caller;

1;
