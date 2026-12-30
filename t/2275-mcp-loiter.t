#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl lib/JawnOS/Domain/Loiter.pm lib/JawnOS/Domain/McpSurvey.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/AgentTeamsAssign.pm docs/agent-write-mcp.md
# covers:    the MCP jawnos_loiter tool and the Domain/Loiter.pm rules: durations
#            and absolute times parse as documented; landing ticket states are
#            live or terminal and the queue index/fallback lookup picks the
#            newest ticket for a branch; a file condition is changed, exists or
#            finish (quiet) and its signature comparison holds; the server
#            advertises jawnos_loiter with its schema, refuses bad arguments,
#            waits for a file change, a file finish, a clock time, a new message
#            and a landing verdict, returns message text and landing details,
#            and yields with a job id that jawnos_run collects

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use JSON::PP ();
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;
use Time::HiRes ();
use Time::Local qw(timegm);

my $root = abs_path("$FindBin::Bin/..");
require "$root/lib/JawnOS/Domain/Loiter.pm";

sub put_file {
	my ($path, $content) = @_;
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>:raw', $tmp) or die "open $tmp: $!";
	print $fh $content;
	close $fh;
	rename($tmp, $path) or die "rename $tmp -> $path: $!";
}

# --- pure rules: durations, times, landing states and file conditions --------
is(subs::loiter_parse_duration(30), 30, 'a bare number of seconds is a duration');
is(subs::loiter_parse_duration('90s'), 90, 'a seconds suffix is honoured');
is(subs::loiter_parse_duration('5m'), 300, 'a minutes suffix is honoured');
is(subs::loiter_parse_duration('1h30m'), 5400, 'compound hours and minutes sum');
is(subs::loiter_parse_duration('2d'), 172800, 'a days suffix is honoured');
is(subs::loiter_parse_duration('bad'), undef, 'a bad duration is undef');
is(subs::loiter_parse_duration(''), undef, 'an empty duration is undef');
is(subs::loiter_parse_duration('-5'), undef, 'a negative duration is undef');

my $z = subs::loiter_parse_at('2026-12-28T22:30:00Z');
is($z->{ok}, 1, 'an ISO Z time parses');
is($z->{is_local}, 0, 'an ISO Z time is not house-local');
is($z->{epoch}, timegm(0, 30, 22, 28, 11, 2026), 'and is the UTC instant');
my $off = subs::loiter_parse_at('2026-12-28T22:30:00-05:00');
is($off->{ok}, 1, 'an ISO time with an offset parses');
is($off->{epoch}, timegm(0, 30, 3, 29, 11, 2026), 'the offset is applied');
my $ms = subs::loiter_parse_at('1767000000000');
is($ms->{ok}, 1, 'epoch milliseconds parse');
is($ms->{epoch}, 1767000000, 'and divide to seconds');
my $local = subs::loiter_parse_at('2026-12-28 22:30');
is($local->{ok}, 1, 'a house-local date-time parses');
is($local->{is_local}, 1, 'and is marked house-local');
is($local->{local}{hour}, 22, 'carrying its hour');
is($local->{local}{minute}, 30, 'and its minute');
my $tonly = subs::loiter_parse_at('22:30');
is($tonly->{ok}, 1, 'a bare HH:MM parses');
is($tonly->{time_only}, 1, 'as a time-only value');
is(subs::loiter_parse_at('not-a-time')->{ok}, 0, 'a bad at value is refused');
is(subs::loiter_parse_at('2026-13-40')->{ok}, 0, 'an impossible date is refused');

is(subs::loiter_landing_terminal('landed'), 1, 'a landed ticket is terminal');
is(subs::loiter_landing_terminal('refused'), 1, 'a refused ticket is terminal');
is(subs::loiter_landing_terminal('blocked'), 1, 'a blocked ticket is terminal');
is(subs::loiter_landing_terminal('superseded'), 1, 'a superseded ticket is terminal');
is(subs::loiter_landing_terminal('queued'), 0, 'a queued ticket is live');
is(subs::loiter_landing_terminal('running'), 0, 'a running ticket is live');
is(subs::loiter_landing_terminal(undef), 0, 'an absent state is not terminal');

my $a = { ino => 1, size => 10, mtime => 100.5 };
my $b = { ino => 1, size => 11, mtime => 100.5 };
is_deeply([ subs::loiter_file_done('changed', $a, $a, 200, 0, undef) ], [ 0, '' ], 'an unchanged file is not changed');
is_deeply([ subs::loiter_file_done('changed', $a, $b, 200, 0, undef) ], [ 1, 'changed' ], 'a changed size is a change');
is_deeply([ subs::loiter_file_done('changed', undef, $a, 200, 0, undef) ], [ 1, 'changed' ], 'a new file is a change');
is_deeply([ subs::loiter_file_done('changed', $a, undef, 200, 0, undef) ], [ 1, 'removed' ], 'a removed file is a change');
is_deeply([ subs::loiter_file_done('exists', undef, $a, 200, 0, undef) ], [ 1, 'exists' ], 'an existing file satisfies exists');
is_deeply([ subs::loiter_file_done('exists', undef, undef, 200, 0, undef) ], [ 0, '' ], 'a missing file does not');
is_deeply([ subs::loiter_file_done('finish', undef, undef, 200, 5, undef) ], [ 0, '' ], 'a missing file is not finished');
is_deeply([ subs::loiter_file_done('finish', undef, { ino => 1, size => 5, mtime => 195 }, 200, 5, 195) ], [ 1, 'finished' ], 'a quiet file is finished');
is_deeply([ subs::loiter_file_done('finish', undef, { ino => 1, size => 5, mtime => 198 }, 200, 5, 198) ], [ 0, '' ], 'a fresh write is not finished yet');

my $unit_tmp = tempdir(CLEANUP => 1);
put_file("$unit_tmp/one.txt", "one\n");
my $sig = subs::loiter_file_signature("$unit_tmp/one.txt");
ok(ref $sig eq 'HASH' && $sig->{size} == 4, 'a file signature reports its size');
is(subs::loiter_file_signature("$unit_tmp/missing.txt"), undef, 'a missing file has no signature');

# --- landing queue lookup: newest ticket per branch and index ---------------
my $qdir = "$unit_tmp/land-queue";
make_path($qdir);
my $J = JSON::PP->new->canonical;
put_file("$qdir/00000001.json", $J->encode({
	id => '00000001', state => 'landed', branch => 'agent/x', submitted_at => 100,
	result => { version => '1.0.0', message => 'old landing' },
}));
put_file("$qdir/00000002.json", $J->encode({
	id => '00000002', state => 'queued', branch => 'agent/x', submitted_at => 200,
}));
put_file("$qdir/00000003.json", $J->encode({
	id => '00000003', state => 'queued', branch => 'agent/idx', submitted_at => 150,
}));
my $qcache = {};
my $newest = subs::loiter_landing_lookup($qdir, undef, 'agent/x', $qcache);
is($newest->{id} // '', '00000002', 'branch lookup picks the newest ticket');
is($newest->{state} // '', 'queued', 'with its live state');
my $by_id = subs::loiter_landing_lookup($qdir, '1', undef, {});
is($by_id->{id} // '', '00000001', 'id lookup pads a short id to eight digits');
is($by_id->{state} // '', 'landed', 'and returns that ticket state');

# A fresh summary index answers the branch lookup without decoding every file.
my $dstamp = sprintf('%.6f', (Time::HiRes::stat($qdir))[9]);
my @ilines = ("landq\t2\t$dstamp\t3");
for my $id (qw(00000001 00000002 00000003)) {
	my $t = subs::loiter_read_json("$qdir/$id.json");
	my @st = Time::HiRes::stat("$qdir/$id.json");
	my $br = $t->{branch} // '';
	$br =~ s/\\/\\\\/g;
	$br =~ s/\t/\\t/g;
	push @ilines, join("\t", $id, ($t->{state} // 'queued'), ($t->{submitted_at} // 0),
		$br, sprintf('%.6f', $st[9]), $st[7]);
}
put_file("$qdir.index", join("\n", @ilines) . "\n");
my $idx = subs::loiter_landing_index($qdir);
is($idx->{rows}{'00000003'}{state} // '', 'queued', 'the landing index parses its rows');
my $from_idx = subs::loiter_landing_lookup($qdir, undef, 'agent/idx', {});
is($from_idx->{id} // '', '00000003', 'a fresh index answers a branch lookup');

# An in-place update is seen on the next poll even with a stale index.
put_file("$qdir/00000002.json", $J->encode({
	id => '00000002', state => 'refused', branch => 'agent/x', submitted_at => 200,
	reason => 'the suite was red',
	result => { message => 't/fake.t failed' },
}));
my $refused = subs::loiter_landing_lookup($qdir, undef, 'agent/x', $qcache);
is($refused->{state} // '', 'refused', 'a changed ticket reconciles to its new state');
is($refused->{reason} // '', 'the suite was red', 'and carries its refusal reason');
is(subs::loiter_landing_lookup("$unit_tmp/no-queue", undef, 'agent/x', {}), undef,
	'a missing queue has no ticket');

# --- job board rules: ids, status specs, lookup and scan --------------------
is(subs::loiter_job_pad('5'), '00000005', 'a short job id pads to eight digits');
is(subs::loiter_job_pad('000000050'), '00000050', 'an over-padded job id normalizes');
is(subs::loiter_job_pad('#647'), '00000647', 'a hashed job id normalizes');
is(subs::loiter_job_pad('abc'), '', 'a non-numeric job id is refused');
is(subs::loiter_job_pad(''), '', 'an empty job id is refused');
my $jdef = subs::loiter_job_status_spec(undef, 'done');
ok($jdef->{ok}, 'a default status spec parses');
is($jdef->{text}, 'done', 'and defaults to the requested fallback');
my $jasg = subs::loiter_job_status_spec('assigned');
ok($jasg->{ok}, 'the assigned alias parses');
is($jasg->{text}, 'claimed,planning,building,testing', 'as the in-progress states');
my $jany = subs::loiter_job_status_spec('any');
is($jany->{text}, 'open,claimed,planning,building,testing,done', 'any expands to every job state');
my $jmulti = subs::loiter_job_status_spec('planning, done');
is($jmulti->{text}, 'planning,done', 'a comma list narrows to those states');
my $jbad = subs::loiter_job_status_spec('bogus');
ok(!$jbad->{ok}, 'an unknown status is refused');
like($jbad->{error} // '', qr/status must be/, 'and names the accepted states');
ok(subs::loiter_job_status_match('claimed', 'assigned'), 'a claimed job matches assigned');
ok(!subs::loiter_job_status_match('open', 'assigned'), 'an open job does not match assigned');
ok(subs::loiter_job_status_match('done', 'finished'), 'finished is an alias for done');

my $jobs_tmp = "$unit_tmp/jobs";
make_path($jobs_tmp);
put_file("$jobs_tmp/00000001.json", $J->encode({
	id => '00000001', title => 'first job', status => 'claimed', claimed_by => 'worker-a',
	claim_id => '00000001', worktree => '/tmp/wt-a', task => 'task-a', paths => [ 'lib/A.pm' ], updated_at => 100,
}));
put_file("$jobs_tmp/00000002.json", $J->encode({
	id => '00000002', title => 'second job', status => 'open', updated_at => 200,
}));
put_file("$jobs_tmp/00000005.json", $J->encode({
	id => '00000005', title => 'fifth job', status => 'done', claimed_by => 'worker-b', updated_at => 300,
}));
my $jc = {};
my $jl = subs::loiter_job_lookup($jobs_tmp, '1', $jc);
ok(ref $jl eq 'HASH', 'job lookup finds a padded id');
is($jl->{title} // '', 'first job', 'and returns its title');
is($jl->{status} // '', 'claimed', 'and its status');
is(subs::loiter_job_lookup($jobs_tmp, '99', $jc), undef, 'a missing job lookup is undef');
my $snap = subs::loiter_job_snapshot(
	[
		{ id => '00000001', status => 'claimed', claimed_by => 'worker-a' },
		{ id => '00000002', status => 'open', claimed_by => '' },
		{ id => '00000005', status => 'done', claimed_by => 'worker-a' },
		{ id => '00000006', status => 'building', claimed_by => 'worker-b' },
	], 'assigned', sub { $_[0] eq 'worker-a' }
);
is_deeply([ keys %$snap ], [ '00000001' ],
	'job snapshot holds only the agent\'s already-assigned live jobs');
my $jrows2 = subs::loiter_job_scan($jobs_tmp, $jc);
is(scalar(@$jrows2), 3, 'job scan still returns every job after the snapshot call');
my $jrows = subs::loiter_job_scan($jobs_tmp, $jc);
is(scalar(@$jrows), 3, 'job scan returns every job');
is($jrows->[0]{id} // '', '00000005', 'sorted newest updated first');
is($jrows->[0]{status} // '', 'done', 'with its status');
is($jrows->[1]{id} // '', '00000002', 'then the next newest');
select(undef, undef, undef, 0.02);
put_file("$jobs_tmp/00000001.json", $J->encode({
	id => '00000001', title => 'first job', status => 'done', claimed_by => 'worker-a', updated_at => 400,
}));
$jrows = subs::loiter_job_scan($jobs_tmp, $jc);
is($jrows->[0]{id} // '', '00000001', 'a changed job reconciles to the top');
is($jrows->[0]{status} // '', 'done', 'with its new status');

# --- MCP server fixture -----------------------------------------------------
my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;

my $tmp = tempdir(CLEANUP => 1);
my $mrepo = "$tmp/jawnos";
make_path("$mrepo/scripts", "$mrepo/lib/JawnOS/Domain");

sub git_in {
	my ($dir, @args) = @_;
	my $old = getcwd();
	chdir($dir) or die "chdir $dir: $!";
	my $rc = system({ $git } $git, @args);
	chdir($old);
	return $rc >> 8;
}

sub copy_exe {
	my ($src, $dst) = @_;
	copy($src, $dst) or die "copy $src -> $dst: $!";
	chmod(0755, $dst);
}

put_file("$mrepo/.gitignore", "/.worktrees/\n.shots/\n");
put_file("$mrepo/README", "fixture\n");
put_file("$mrepo/lib/Thing.txt", "line one\n");
copy_exe("$root/scripts/agent_write_mcp.pl", "$mrepo/scripts/agent_write_mcp.pl");
copy_exe("$root/scripts/agent_claim.pl", "$mrepo/scripts/agent_claim.pl");
copy_exe("$root/scripts/agent_teams.pl", "$mrepo/scripts/agent_teams.pl");
copy_exe("$root/scripts/agent_jobs.pl", "$mrepo/scripts/agent_jobs.pl");
for my $mod (qw(PrivacyFilter.pm ClaimMessages.pm McpSurvey.pm Loiter.pm ClaimPulse.pm AgentTeams.pm AgentTeamsFeedback.pm AgentTeamsAssign.pm)) {
	copy("$root/lib/JawnOS/Domain/$mod", "$mrepo/lib/JawnOS/Domain/$mod")
		or die "copy $mod: $!";
}
is(git_in($mrepo, 'init', '-q'), 0, 'temp repo initialised');
git_in($mrepo, 'config', 'user.email', 'loiter@example.invalid');
git_in($mrepo, 'config', 'user.name', 'loiter test');
git_in($mrepo, 'checkout', '-q', '-b', 'working');
git_in($mrepo, 'add', '.');
is(git_in($mrepo, 'commit', '-q', '-m', 'seed'), 0, 'seed commit');

sub mcp_line { return JSON::PP->new->utf8->encode($_[0]) . "\n"; }

sub mcp_start {
	my ($cwd, $env) = @_;
	$env = {} unless ref $env eq 'HASH';
	my %want = (
		JAWNOS_MCP_LOG_OFF => '1',
		JAWNOS_WHERE_DB => undef,
		JAWNOS_MCP_KEEP_WARM_SECONDS => '0',
		JAWNOS_LOITER_POLL => '0.05',
	);
	$want{$_} = $env->{$_} for keys %$env;
	my @saved;
	for my $k (keys %want) {
		push @saved, [ $k, defined $ENV{$k} ? $ENV{$k} : undef ];
		if (defined $want{$k}) { $ENV{$k} = $want{$k} } else { delete $ENV{$k} }
	}
	my $old = getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $in;
	my $out = gensym();
	my $err = gensym();
	my $pid = open3($in, $out, $err, $^X, "$cwd/scripts/agent_write_mcp.pl");
	chdir($old);
	for my $s (@saved) {
		if (defined $s->[1]) { $ENV{$s->[0]} = $s->[1] } else { delete $ENV{$s->[0]} }
	}
	binmode($in, ':raw');
	binmode($out, ':raw');
	binmode($err, ':raw');
	return { in => $in, out => $out, err => $err, pid => $pid, buf => '', se => '' };
}

sub mcp_send {
	my ($s, $req) = @_;
	my $line = mcp_line($req);
	my $off = 0;
	while ($off < length $line) {
		my $n = syswrite($s->{'in'}, $line, length($line) - $off, $off);
		die "write mcp request: $!" unless defined $n && $n > 0;
		$off += $n;
	}
	my $sel = IO::Select->new($s->{'out'}, $s->{'err'});
	while (index($s->{'buf'}, "\n") < 0) {
		my @ready = $sel->can_read(25);
		die 'timed out waiting for MCP response' unless @ready;
		for my $fh (@ready) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == fileno($s->{'out'})) { $s->{'buf'} .= $chunk; }
			else { $s->{'se'} .= $chunk; }
		}
	}
	my ($one, $rest) = split /\n/, $s->{'buf'}, 2;
	$s->{'buf'} = defined $rest ? $rest : '';
	my $msg = eval { JSON::PP->new->utf8->decode($one) };
	return defined $msg ? $msg : { parse_error => $@ };
}

sub mcp_close {
	my ($s) = @_;
	close $s->{'in'};
	my $sel = IO::Select->new($s->{'out'}, $s->{'err'});
	my $deadline = Time::HiRes::time() + 10;
	while ($sel->count && Time::HiRes::time() < $deadline) {
		for my $fh ($sel->can_read(2)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			$s->{'se'} .= $chunk if fileno($fh) == fileno($s->{'err'});
		}
	}
	waitpid($s->{'pid'}, 0);
	return ($? >> 8, $s->{'se'});
}

sub call {
	my ($id, $name, $args) = @_;
	return {
		jsonrpc => '2.0', id => $id, method => 'tools/call',
		params => { name => $name, arguments => $args },
	};
}

sub text { my ($m) = @_; return $m && ref $m eq 'HASH' ? ($m->{result}{content}[0]{text} // '') : '' }

sub fork_writer {
	my ($delay, $sub) = @_;
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if (!$pid) {
		open(STDOUT, '>', '/dev/null');
		open(STDERR, '>', '/dev/null');
		select(undef, undef, undef, $delay) if $delay;
		eval { $sub->(); 1 } or warn "writer: $@";
		exit(0);
	}
	return $pid;
}

sub mcp_loiter_start {
	my ($s, $req_id, $args) = @_;
	my $r = mcp_send($s, call($req_id, 'jawnos_loiter', $args));
	my $t = text($r);
	my ($job) = $t =~ /\(jawnos_loiter, job ([0-9a-fx]+)\)/;
	return (defined $job ? $job : undef, $t, $r);
}

sub mcp_collect_job {
	my ($s, $job, $base_id) = @_;
	return '' unless defined $job && length $job;
	for my $i (1 .. 60) {
		my $r = mcp_send($s, call($base_id + $i, 'jawnos_run', { job => $job }));
		my $t = text($r);
		return $t unless $t =~ /still running/;
	}
	return '';
}

# --- the tool is advertised and refuses bad arguments -----------------------
my $S = 'loiterscope01';
my $s = mcp_start($mrepo, {});
my $list = mcp_send($s, { jsonrpc => '2.0', id => 1, method => 'tools/list' });
my ($lt) = grep { ($_->{name} // '') eq 'jawnos_loiter' } @{ $list->{result}{tools} || [] };
ok($lt, 'tools/list offers jawnos_loiter');
like($lt->{description} // '', qr/landing/, 'the description names the landing condition');
like($lt->{description} // '', qr/job assignment/, 'and the job assignment condition');
like($lt->{description} // '', qr/survey budget/, 'and says the wait is exempt from the survey budget');
like($lt->{description} // '', qr/default 1800/, 'and names the 30-minute default timeout');
my $props = (ref $lt->{inputSchema} eq 'HASH' ? $lt->{inputSchema}{properties} : {}) || {};
my @for_enum = @{ ($props->{for}{enum} || []) };
is_deeply(\@for_enum, [ 'message', 'landing', 'file', 'time', 'job' ], 'the schema offers the five conditions');
for my $k (qw(timeout agent from since_id path mode quiet branch id status seconds duration at worktree cwd scope)) {
	ok($props->{$k}, "the schema offers $k");
}
like($props->{timeout}{description} // '', qr/default 1800/, 'the timeout schema says 30 minutes');
my $bad = mcp_send($s, call(2, 'jawnos_loiter', { for => 'bogus', scope => $S }));
ok($bad->{error}, 'an unknown for is a protocol error');
like($bad->{error}{message} // '', qr/loiter wants for: message, landing, file, time or job/, 'and names the five conditions');
my $nopath = mcp_send($s, call(3, 'jawnos_loiter', { for => 'file', scope => $S }));
ok($nopath->{error}, 'a file condition without path is a protocol error');
like($nopath->{error}{message} // '', qr/path/, 'and names path');
my $notime = mcp_send($s, call(4, 'jawnos_loiter', { for => 'time', scope => $S }));
ok($notime->{error}, 'a time condition without a target is a protocol error');
my $exists_now = mcp_send($s, call(5, 'jawnos_loiter', {
	for => 'file', path => 'lib/Thing.txt', mode => 'exists', timeout => 5, scope => $S,
}));
is($exists_now->{result}{isError} // 1, 0, 'an existing file satisfies exists immediately') or diag(text($exists_now));
like(text($exists_now), qr/loiter: file lib\/Thing\.txt exists after [\d.]+s/, 'and names the file and elapsed seconds');
my ($s_code, $s_err) = mcp_close($s);
is($s_code, 0, 'schema/value session exits 0') or diag("stderr: $s_err");

# --- a file change, a quiet finish and a message wait -----------------------
# Each wait is started as a yielded job before the writer runs, so the
# condition is snapshotted before the change even when the box is busy.
my $fs = mcp_start($mrepo, { JAWNOS_MCP_KEEP_WARM_SECONDS => '0.5' });
my ($cj1, $cy1) = mcp_loiter_start($fs, 10, {
	for => 'file', path => 'lib/Drop.txt', mode => 'changed', timeout => 8, scope => $S,
});
ok(defined $cj1 && length $cj1, 'the file change loiter yields a job id') or diag($cy1);
my $w1 = fork_writer(0.2, sub { put_file("$mrepo/lib/Drop.txt", "dropped\n"); });
my $t0 = Time::HiRes::time();
my $changed_text = mcp_collect_job($fs, $cj1, 100);
my $el_changed = Time::HiRes::time() - $t0;
waitpid($w1, 0);
like($changed_text, qr/loiter: file lib\/Drop\.txt changed after [\d.]+s/, 'a new file satisfies changed') or diag($changed_text);
like($changed_text, qr/size 8 bytes/, 'and reports its size');
cmp_ok($el_changed, '<', 7, 'the call returned when the file appeared, not at the timeout');

my ($cj2, $cy2) = mcp_loiter_start($fs, 11, {
	for => 'file', path => 'lib/Stream.txt', mode => 'finish', quiet => 1, timeout => 8, scope => $S,
});
ok(defined $cj2 && length $cj2, 'the file finish loiter yields a job id') or diag($cy2);
my $w2 = fork_writer(0.2, sub {
	put_file("$mrepo/lib/Stream.txt", "a\n");
	select(undef, undef, undef, 0.25);
	put_file("$mrepo/lib/Stream.txt", "a\nb\n");
});
my $t1 = Time::HiRes::time();
my $finished_text = mcp_collect_job($fs, $cj2, 200);
my $el_finish = Time::HiRes::time() - $t1;
waitpid($w2, 0);
like($finished_text, qr/loiter: file lib\/Stream\.txt finished after [\d.]+s/, 'a quiet file finishes') or diag($finished_text);
like($finished_text, qr/quiet 1s/, 'and names the quiet window');
cmp_ok($el_finish, '>', 1.0, 'finish waited for the quiet window after the last write');

my ($mj, $my) = mcp_loiter_start($fs, 12, {
	for => 'message', agent => 'loiter-peer', from => 'sender-agent', timeout => 8, scope => $S,
});
ok(defined $mj && length $mj, 'the message loiter yields a job id') or diag($my);
my $w3 = fork_writer(0.2, sub {
	chdir($mrepo) or exit 2;
	system($^X, "$mrepo/scripts/agent_claim.pl", 'message',
		'--to', 'loiter-peer', '--agent', 'other-agent', '--priority', 'normal', '--text', 'not for us');
});
my $w4 = fork_writer(0.5, sub {
	chdir($mrepo) or exit 2;
	system($^X, "$mrepo/scripts/agent_claim.pl", 'message',
		'--to', 'loiter-peer', '--agent', 'sender-agent', '--priority', 'normal', '--text', 'hello loiter');
});
my $msg_text = mcp_collect_job($fs, $mj, 300);
waitpid($w3, 0);
waitpid($w4, 0);
like($msg_text, qr/loiter: new message for loiter-peer after [\d.]+s:/, 'a new matching message is reported') or diag($msg_text);
like($msg_text, qr/from sender-agent/, 'with its sender');
like($msg_text, qr/hello loiter/, 'and its text');
unlike($msg_text, qr/not for us/, 'a message from a filtered sender does not wake the wait');
# A leader/team message addressed to a loitering worker wakes its job-loiter
# even when it is not an assign-with-job (a normal note here).
my ($jj, $jy) = mcp_loiter_start($fs, 13, {
	for => 'job', agent => 'loiter-peer', timeout => 8, scope => $S,
});
ok(defined $jj && length $jj, 'the job loiter yields a job id') or diag($jy);
my $w8 = fork_writer(0.4, sub {
	chdir($mrepo) or exit 2;
	system($^X, "$mrepo/scripts/agent_claim.pl", 'message',
		'--to', 'loiter-peer', '--agent', 'leader-x', '--priority', 'normal', '--text', 'leader note while loitering');
});
my $job_note_text = mcp_collect_job($fs, $jj, 400);
waitpid($w8, 0);
like($job_note_text, qr/loiter: new message for loiter-peer after [\d.]+s \(waiting for a job\)/,
	'a normal leader note wakes the job-loiter') or diag($job_note_text);
like($job_note_text, qr/from leader-x/, 'naming the leader');
like($job_note_text, qr/leader note while loitering/, 'and carrying the message text');
like($job_note_text, qr/next: read and act now/, 'telling the worker to act');
my ($fs_code, $fs_err) = mcp_close($fs);
is($fs_code, 0, 'file/message session exits 0') or diag("stderr: $fs_err");

# An unread high-priority note interrupts any other loiter early and rides the
# normal one-time piggyback on the result.
my $hs = mcp_start($mrepo, {});
my $H = 'loiterhighscope';
my $claim = mcp_send($hs, call(40, 'jawnos_claim', {
	action => 'claim', goal => 'high interrupt test', task => 'loopertask',
	paths => [ 'lib/Loop.py' ], scope => $H,
}));
is($claim->{result}{isError} // 1, 0, 'the high-interrupt session claims its task') or diag(text($claim));
my $w7 = fork_writer(0.35, sub {
	chdir($mrepo) or exit 2;
	system($^X, "$mrepo/scripts/agent_claim.pl", 'message',
		'--to', 'loopertask', '--agent', 'other-agent', '--priority', 'high', '--text', 'urgent note');
});
my $h0 = Time::HiRes::time();
my $interrupted = mcp_send($hs, call(41, 'jawnos_loiter', {
	for => 'file', path => 'lib/Never.txt', mode => 'exists', timeout => 8, scope => $H,
}));
my $el_high = Time::HiRes::time() - $h0;
waitpid($w7, 0);
is($interrupted->{result}{isError} // 1, 0, 'the interrupted loiter result is not an error') or diag(text($interrupted));
like(text($interrupted), qr/loiter interrupted: unread high-priority\/emergency message/, 'a high note interrupts a file loiter');
like(text($interrupted), qr/urgent note/, 'the piggyback carries the note text');
cmp_ok($el_high, '<', 7, 'the interrupted loiter returned before its timeout');
my ($hs_code, $hs_err) = mcp_close($hs);
is($hs_code, 0, 'high-interrupt session exits 0') or diag("stderr: $hs_err");

# --- a clock time, the landing verdict and a yielded wait -------------------
my $ts = mcp_start($mrepo, {});
my $tt0 = Time::HiRes::time();
my $timed = mcp_send($ts, call(20, 'jawnos_loiter', {
	for => 'time', seconds => 1, timeout => 8, scope => $S,
}));
my $el_time = Time::HiRes::time() - $tt0;
is($timed->{result}{isError} // 1, 0, 'a time condition succeeds') or diag(text($timed));
like(text($timed), qr/loiter: time reached after [\d.]+s/, 'a clock wait reports the time was reached');
cmp_ok($el_time, '>=', 0.8, 'and waited for the time');
my $timed_dur = mcp_send($ts, call(21, 'jawnos_loiter', {
	for => 'time', duration => '0s', timeout => 8, scope => $S,
}));
is($timed_dur->{result}{isError} // 1, 0, 'a zero duration time condition succeeds') or diag(text($timed_dur));
like(text($timed_dur), qr/loiter: time reached/, 'a duration is accepted for time');
my $timed_at = mcp_send($ts, call(21, 'jawnos_loiter', {
	for => 'time', at => '2000-01-01T00:00:00Z', timeout => 8, scope => $S,
}));
is($timed_at->{result}{isError} // 1, 0, 'a past at time condition succeeds') or diag(text($timed_at));
like(text($timed_at), qr/loiter: time reached/, 'an ISO at time already passed is reached');

my $q = "$mrepo/.git/land-queue";
make_path($q);
my $land_t0 = time();
put_file("$q/00000001.json", $J->encode({
	id => '00000001', state => 'queued', branch => 'working', submitted_at => $land_t0,
	base => '0000000000000000000000000000000000000000', sha => '1111111111111111111111111111111111111111',
}));
my $w5 = fork_writer(0.4, sub {
	put_file("$q/00000001.json", $J->encode({
		id => '00000001', state => 'landed', branch => 'working', submitted_at => $land_t0,
		base => '0000000000000000000000000000000000000000', sha => '1111111111111111111111111111111111111111',
		result => { version => '9.9.9', message => 'landed in test' },
	}));
});
my $landed = mcp_send($ts, call(22, 'jawnos_loiter', {
	for => 'landing', timeout => 8, scope => $S,
}));
waitpid($w5, 0);
is($landed->{result}{isError} // 1, 0, 'a landing wait succeeds') or diag(text($landed));
like(text($landed), qr/loiter: landing landed for branch working \(ticket 00000001\) after [\d.]+s/,
	'the landing verdict names the branch, state and ticket');
like(text($landed), qr/version: 9\.9\.9/, 'and the landed version');
like(text($landed), qr/result: landed in test/, 'and the landing result message');

my $w6 = fork_writer(0.3, sub {
	put_file("$q/00000002.json", $J->encode({
		id => '00000002', state => 'refused', branch => 'agent/loiter-refused', submitted_at => time(),
		reason => 'the suite failed', result => { message => 't/fake.t failed', excerpt => "not ok 1\nfailed\n" },
	}));
});
my $ref = mcp_send($ts, call(23, 'jawnos_loiter', {
	for => 'landing', branch => 'agent/loiter-refused', timeout => 8, scope => $S,
}));
waitpid($w6, 0);
is($ref->{result}{isError} // 1, 0, 'a refused landing is reported') or diag(text($ref));
like(text($ref), qr/loiter: landing refused for branch agent\/loiter-refused \(ticket 00000002\)/,
	'a refused ticket is terminal and named');
like(text($ref), qr/reason: the suite failed/, 'carrying the refusal reason');
like(text($ref), qr/excerpt:/, 'and the refusal excerpt');
my ($ts_code, $ts_err) = mcp_close($ts);
is($ts_code, 0, 'time/landing session exits 0') or diag("stderr: $ts_err");

# --- job condition: board assignment, a specific id and a team assign --------
my $jobsdir = "$mrepo/.git/agent-claims/jobs";
make_path($jobsdir);
my $jbs = mcp_start($mrepo, {});
put_file("$jobsdir/00000001.json", $J->encode({
	id => '00000001', title => 'job board slice', body => 'take it',
	status => 'open', task => 'jobtask', labels => [ 'job' ], paths => [ 'lib/JobWork.py' ],
	created_at => time(), updated_at => time(),
}));
my $jw1 = fork_writer(0.8, sub {
	put_file("$jobsdir/00000001.json", $J->encode({
		id => '00000001', title => 'job board slice', body => 'take it',
		status => 'claimed', claimed_by => 'job-worker', claim_id => '00000001',
		worktree => '/tmp/job-wt', branch => 'agent/job-worker', task => 'jobtask',
		labels => [ 'job' ], paths => [ 'lib/JobWork.py' ],
		created_at => time(), updated_at => time(),
	}));
});
my $jgot = mcp_send($jbs, call(70, 'jawnos_loiter', {
	for => 'job', agent => 'job-worker', timeout => 8, scope => $S,
}));
waitpid($jw1, 0);
is($jgot->{result}{isError} // 1, 0, 'a job assignment wait succeeds') or diag(text($jgot));
like(text($jgot), qr/loiter: job 00000001 assigned to job-worker after [\d.]+s \(job board slice\)/,
	'a board job claimed by the agent wakes the wait');
like(text($jgot), qr/title: job board slice/, 'returning the job title');
like(text($jgot), qr/paths: lib\/JobWork\.py/, 'and its paths');
like(text($jgot), qr/claimed_by: job-worker/, 'and the claim owner');

put_file("$jobsdir/00000002.json", $J->encode({
	id => '00000002', title => 'finish this slice', status => 'open', paths => [ 'lib/Done.py' ],
	created_at => time(), updated_at => time(),
}));
my $jw2 = fork_writer(0.35, sub {
	put_file("$jobsdir/00000002.json", $J->encode({
		id => '00000002', title => 'finish this slice', status => 'done',
		claimed_by => 'job-worker', completed_by => 'job-worker', paths => [ 'lib/Done.py' ],
		created_at => time(), updated_at => time(),
	}));
});
my $jdone = mcp_send($jbs, call(71, 'jawnos_loiter', {
	for => 'job', id => '2', timeout => 8, scope => $S,
}));
waitpid($jw2, 0);
is($jdone->{result}{isError} // 1, 0, 'a specific job status wait succeeds') or diag(text($jdone));
like(text($jdone), qr/loiter: job 00000002 done after [\d.]+s \(finish this slice\)/,
	'a short id is padded and the done state wakes');
like(text($jdone), qr/title: finish this slice/, 'with the job title');
like(text($jdone), qr/status: done/, 'and its state');
my ($jbs_code, $jbs_err) = mcp_close($jbs);
is($jbs_code, 0, 'job board session exits 0') or diag("stderr: $jbs_err");

# Team assignment carrying a job id via jawnos_team send, collected by a yielded loiter.
my $ls = mcp_start($mrepo, {});
my $ws = mcp_start($mrepo, { JAWNOS_MCP_KEEP_WARM_SECONDS => '0.8' });
my $tc = mcp_send($ls, call(80, 'jawnos_team', {
	action => 'create', id => 'jobteam', leader => 'leader-1', scope => $S,
}));
is($tc->{result}{isError} // 1, 0, 'a team is created for job assignment') or diag(text($tc));
my $ta = mcp_send($ls, call(81, 'jawnos_team', {
	action => 'add', id => 'jobteam', member => 'team-worker', scope => $S,
}));
is($ta->{result}{isError} // 1, 0, 'the worker joins the team') or diag(text($ta));
put_file("$jobsdir/00000003.json", $J->encode({
	id => '00000003', title => 'team assigned slice', body => 'do the work',
	status => 'open', paths => [ 'lib/TeamJob.py' ], created_at => time(), updated_at => time(),
}));
my $jyield = mcp_send($ws, call(82, 'jawnos_loiter', {
	for => 'job', agent => 'team-worker', timeout => 8, scope => $S,
}));
my $ytext2 = text($jyield);
like($ytext2, qr/still running after \d+s \(jawnos_loiter, job ([0-9a-fx]+)\)/, 'the job loiter yields before assignment')
	or diag("yield answer: $ytext2");
my ($jjob) = $ytext2 =~ /\(jawnos_loiter, job ([0-9a-fx]+)\)/;
my $sent = mcp_send($ls, call(83, 'jawnos_team', {
	action => 'send', id => 'jobteam', to => 'team:jobteam/team-worker', type => 'assign',
	job => '00000003', text => 'please take this slice', agent => 'leader-1', scope => $S,
}));
is($sent->{result}{isError} // 1, 0, 'the leader sends a team assign with a job id') or diag(text($sent));
like(text($sent), qr/"job"\s*:\s*"00000003"/, 'the sent team message carries the job id');
my $jfinal = '';
my $jpolls = 0;
if (defined $jjob && length $jjob) {
	for (1 .. 40) {
		$jpolls++;
		my $r = mcp_send($ws, call(84 + $jpolls, 'jawnos_run', { job => $jjob }));
		my $t = text($r);
		if ($t =~ /still running/) { next; }
		$jfinal = $t;
		last;
	}
}
like($jfinal, qr/loiter: job 00000003 assigned to team-worker after [\d.]+s \(team assigned slice\)/,
	'a team assign message carrying a job wakes the job loiter') or diag("final: $jfinal; yield: $ytext2");
like($jfinal, qr/assigned by leader-1 team jobteam corr \S+ \(message #\d+\): please take this slice/,
	'with the sender, team, correlation and note');
like($jfinal, qr/next: take it with jawnos_jobs take id 00000003/,
	'and the take instruction');
my ($ls_code, $ls_err) = mcp_close($ls);
is($ls_code, 0, 'leader session exits 0') or diag("stderr: $ls_err");
my ($ws_code, $ws_err) = mcp_close($ws);
is($ws_code, 0, 'worker session exits 0') or diag("stderr: $ws_err");

# A long loiter yields a job id and jawnos_run collects the final result.
my $ys = mcp_start($mrepo, { JAWNOS_MCP_KEEP_WARM_SECONDS => '0.4' });
my $y0 = Time::HiRes::time();
my $yielded = mcp_send($ys, call(30, 'jawnos_loiter', {
	for => 'time', seconds => 2, timeout => 8, scope => 'yieldscope01',
}));
my $ytext = text($yielded);
like($ytext, qr/still running after \d+s \(jawnos_loiter, job ([0-9a-fx]+)\)/, 'a long loiter yields with a job id')
	or diag("yield answer: $ytext");
my ($job) = $ytext =~ /\(jawnos_loiter, job ([0-9a-fx]+)\)/;
ok(defined $job && length $job, 'the job id is parsed') or diag("yield answer: $ytext");
my $final = '';
my $polls = 0;
if (defined $job && length $job) {
	for (1 .. 30) {
		$polls++;
		my $r = mcp_send($ys, call(30 + $polls, 'jawnos_run', { job => $job }));
		my $t = text($r);
		if ($t =~ /still running/) { next; }
		$final = $t;
		last;
	}
}
like($final, qr/loiter: time reached after [\d.]+s/, 'the yielded loiter job result is collected by jawnos_run')
	or diag("final: $final; yield: $ytext");
my $el_yield = Time::HiRes::time() - $y0;
cmp_ok($el_yield, '>=', 1.5, 'the yielded wait lasted until its time');
my ($ys_code, $ys_err) = mcp_close($ys);
is($ys_code, 0, 'yield session exits 0') or diag("stderr: $ys_err");

# An agent that already owns a claimed job does not get it back at 0s: loiter
# for job waits for a new assignment and wakes when one appears.
my $sns = mcp_start($mrepo, {});
put_file("$jobsdir/00000010.json", $J->encode({
	id => '00000010', title => 'current job', status => 'claimed', claimed_by => 'snap-worker',
	created_at => time(), updated_at => time(),
}));
my $snw = fork_writer(0.8, sub {
	put_file("$jobsdir/00000011.json", $J->encode({
		id => '00000011', title => 'next job', status => 'claimed', claimed_by => 'snap-worker',
		created_at => time(), updated_at => time(),
	}));
});
my $sn_t0 = Time::HiRes::time();
my $sngot = mcp_send($sns, call(90, 'jawnos_loiter', {
	for => 'job', agent => 'snap-worker', timeout => 8, scope => $S,
}));
my $sn_el = Time::HiRes::time() - $sn_t0;
waitpid($snw, 0);
is($sngot->{result}{isError} // 1, 0, 'a job wait with an already-claimed job succeeds') or diag(text($sngot));
like(text($sngot), qr/loiter: job 00000011 assigned to snap-worker after [\d.]+s \(next job\)/,
	'a new assignment wakes the wait');
unlike(text($sngot), qr/00000010/, 'the job the agent already owned is not returned');
cmp_ok($sn_el, '>=', 0.25, 'the wait did not exit at 0s with the existing job');

# A high/emergency note already pending before the wait starts rides the normal
# piggyback and does not cut the wait short; only a new note interrupts it.
my $HN = 'loiteroldnote1';
my $cl = mcp_send($sns, call(92, 'jawnos_claim', {
	action => 'claim', goal => 'old note wait', task => 'oldnotetask',
	paths => [ 'lib/OldNote.py' ], force => JSON::PP::true, scope => $HN,
}));
is($cl->{result}{isError} // 1, 0, 'the old-note scope claims its task') or diag(text($cl));
my $cid = '';
for my $cf (glob("$mrepo/.git/agent-claims/*.json")) {
	my ($n) = $cf =~ m{/(\d+)\.json$};
	next unless defined $n;
	my $c = eval { JSON::PP->new->decode(do { local (@ARGV, $/) = ($cf); <> }) };
	next unless ref $c eq 'HASH';
	my $ca = defined $c->{'agent'} ? "$c->{'agent'}" : '';
	$cid = $n if length $ca && $ca =~ /\Q$HN\E$/;
}
put_file("$mrepo/.git/agent-claims/messages/00000090.json", $J->encode({
	from => 'other-agent', to => $cid, priority => 'high', type => 'note',
	time => time() - 120, text => 'old urgent note',
}));
my $hnt = mcp_send($sns, call(93, 'jawnos_loiter', {
	for => 'time', seconds => 1, timeout => 5, scope => $HN,
}));
is($hnt->{result}{isError} // 1, 0, 'a wait with an old pending high note still completes') or diag(text($hnt));
like(text($hnt), qr/loiter: time reached after [\d.]+s/, 'an already-pending high note does not end the wait early');
unlike(text($hnt), qr/loiter interrupted/, 'the old note does not interrupt the wait');
like(text($hnt), qr/old urgent note/, 'the old note still rides the normal result piggyback');
my ($sns_code, $sns_err) = mcp_close($sns);
is($sns_code, 0, 'snapshot/high-note session exits 0') or diag("stderr: $sns_err");

# --- a team lead's loiter and team wait return a status digest ----------------
my $lss = mcp_start($mrepo, {});
my $lteam = mcp_send($lss, call(300, 'jawnos_team', {
	action => 'create', id => 'leadstatusteam', leader => 'lead-status', scope => $S,
}));
is($lteam->{result}{isError} // 1, 0, 'the lead status team is created') or diag(text($lteam));
for my $m (qw(worker-waiting worker-busy worker-idle)) {
	my $ad = mcp_send($lss, call(301, 'jawnos_team', {
		action => 'add', id => 'leadstatusteam', member => $m, role => 'worker', scope => $S,
	}));
	is($ad->{result}{isError} // 1, 0, "$m joins the lead status team") or diag(text($ad));
}
put_file("$jobsdir/00000077.json", $J->encode({
	id => '00000077', title => 'status slice', status => 'building', paths => [ 'lib/LeadStatus.pm' ],
	created_at => time(), updated_at => time(),
}));
my $lroster_path = "$mrepo/.git/agent-claims/teams/leadstatusteam.json";
my $lroster = $J->decode(do { local (@ARGV, $/) = ($lroster_path); <> });
$lroster->{members}{'worker-waiting'}{name} = 'Waiting Worker';
$lroster->{members}{'worker-waiting'}{status} = 'busy';
$lroster->{members}{'worker-waiting'}{loitering} = 1;
$lroster->{members}{'worker-waiting'}{loiter_since} = time() - 100;
$lroster->{members}{'worker-busy'}{name} = 'Busy Worker';
$lroster->{members}{'worker-busy'}{status} = 'busy';
$lroster->{members}{'worker-idle'}{name} = 'Idle Worker';
$lroster->{members}{'worker-idle'}{status} = 'ready';
$lroster->{assignments}{'corrstatus1'} = {
	corr => 'corrstatus1', state => 'acked', worker => 'worker-busy',
	job => '00000077', created_at => time() - 30, updated_at => time() - 10,
};
put_file($lroster_path, $J->encode($lroster));
my $lwait = mcp_send($lss, call(310, 'jawnos_loiter', {
	for => 'time', seconds => 1, timeout => 6, agent => 'lead-status', scope => $S,
}));
my $lwtext = text($lwait);
is($lwait->{result}{isError} // 1, 0, 'the lead loiter returns') or diag($lwtext);
like($lwtext, qr/loiter: time reached after [\d.]+s/, 'the lead loiter reached its time');
like($lwtext, qr/team lead status: team leadstatusteam \(leader lead-status\): 3 agent\(s\)/,
	'a team lead loiter appends the team status digest') or diag($lwtext);
like($lwtext, qr/Waiting Worker \(worker-waiting\) \[busy\] loitering for \d+s/,
	'naming the loitering agent and its duration');
like($lwtext, qr/Busy Worker \(worker-busy\) \[busy\] job 00000077 acked \(status slice\)/,
	'naming the busy agent and its job');
like($lwtext, qr/Idle Worker \(worker-idle\) \[ready\] no job, waiting for one/,
	'naming the idle agent');
like($lwtext, qr/loitering: Waiting Worker \(worker-waiting\) for \d+s/, 'and a loitering summary line');
like($lwtext, qr/waiting for a job: Idle Worker \(worker-idle\), Waiting Worker \(worker-waiting\) \(loitering \d+s\)/,
	'and a waiting-for-a-job summary line');
unlike($lwtext, qr/^  lead-status/m, 'the lead itself is not listed as an agent');
my $lto = mcp_send($lss, call(320, 'jawnos_loiter', {
	for => 'time', seconds => 5, timeout => 1, agent => 'lead-status', scope => $S,
}));
my $ltotext = text($lto);
is($lto->{result}{isError} // 1, 0, 'the lead timeout loiter returns') or diag($ltotext);
like($ltotext, qr/loiter: time not reached after [\d.]+s \(timeout/, 'the lead loiter times out');
like($ltotext, qr/team lead status: team leadstatusteam/, 'and still appends the team status digest on timeout');
my $wnotlead = mcp_send($lss, call(330, 'jawnos_loiter', {
	for => 'time', seconds => 1, timeout => 6, agent => 'worker-idle', scope => $S,
}));
like(text($wnotlead), qr/loiter: time reached/, 'a non-lead loiter returns');
unlike(text($wnotlead), qr/team lead status:/, 'a non-lead loiter appends no team status digest');
my $lmsgs = sub {
	map { $J->decode(do { local (@ARGV, $/) = ($_); <> }) } glob("$mrepo/.git/agent-claims/messages/*.json");
};
my @wait_rem = grep { ($_->{from} // '') eq 'worker-idle' && ($_->{type} // '') eq 'ready' } $lmsgs->();
is(scalar(@wait_rem), 1, 'an idle team member reminds the leader it is waiting for a job') or diag(scalar(@wait_rem));
like($wait_rem[0]{text} // '', qr/Idle Worker \(worker-idle\) has no job and is waiting for a job on team leadstatusteam/,
	'with the agent name, team and waiting text');
my $wnotlead2 = mcp_send($lss, call(331, 'jawnos_loiter', {
	for => 'time', seconds => 1, timeout => 6, agent => 'worker-idle', scope => $S,
}));
like(text($wnotlead2), qr/loiter: time reached/, 'the idle member loiters again');
my @wait_rem2 = grep { ($_->{from} // '') eq 'worker-idle' && ($_->{type} // '') eq 'ready' } $lmsgs->();
is(scalar(@wait_rem2), 1, 'a reminder inside the cooldown is not repeated');
my $wbusy = mcp_send($lss, call(332, 'jawnos_loiter', {
	for => 'time', seconds => 1, timeout => 6, agent => 'worker-busy', scope => $S,
}));
like(text($wbusy), qr/loiter: time reached/, 'the busy member loiters');
my @busy_rem = grep { ($_->{from} // '') eq 'worker-busy' } $lmsgs->();
is(scalar(@busy_rem), 0, 'a member with an open assignment sends no reminder');
my $lswait = mcp_send($lss, call(340, 'jawnos_team', {
	action => 'wait', id => 'leadstatusteam', agent => 'lead-status', wait => 1, scope => $S,
}));
my $lswtext = text($lswait);
is($lswait->{result}{isError} // 1, 0, 'the lead team wait returns') or diag($lswtext);
like($lswtext, qr/"messages"/, 'the team wait still answers the mailbox JSON');
like($lswtext, qr/team lead status: team leadstatusteam/, 'a team lead wait appends the team status digest');
like($lswtext, qr/waiting for a job on team leadstatusteam/, 'and the lead wait wakes with the waiting reminder');
my ($lss_code, $lss_err) = mcp_close($lss);
is($lss_code, 0, 'lead status session exits 0') or diag("stderr: $lss_err");

done_testing();
