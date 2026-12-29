#!/usr/bin/perl
# tests-for: scripts/eta_refresh.pl scripts/agent_jobs.pl perl/utility_jobs.pl perl/gb/01_state_and_defaults.pl
# covers:    the nightly ETA refresh: roadmap top-line totals rewrite only
#            when values change (a second run is a no-op), dry-run writes
#            nothing, a >20% move and a diverging label calibration land
#            in one report job, and the daily utility slot is wired.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Path qw(make_path);
use File::Slurp qw(write_file read_file);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX ();
use Symbol qw(gensym);
use Test::More;

my $root     = abs_path("$FindBin::Bin/..");
my $JSON     = JSON::PP->new->utf8;

sub sh {
	delete local $ENV{'GIT_DIR'};
	delete local $ENV{'GIT_WORK_TREE'};
	delete local $ENV{'GIT_INDEX_FILE'};
	delete local $ENV{'GIT_OBJECT_DIRECTORY'};
	delete local $ENV{'GIT_COMMON_DIR'};
	delete local $ENV{'JAWNOS_CLAIM_TTL'};
	delete local $ENV{'JAWNOS_AGENT'};
	my @cmd = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = open3($in, $out, $err, @cmd);
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $o . $e);
}

sub perl_cmd {
	my ($dir, $script, @args) = @_;
	my $cwd = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my ($code, $out) = sh($^X, $script, @args);
	chdir $cwd or die "chdir back to $cwd: $!";
	return ($code, $out);
}

my $dir  = tempdir(CLEANUP => 1);
my $repo = "$dir/repo";
make_path("$repo/scripts");
$repo = abs_path($repo);
require File::Copy;
File::Copy::copy("$root/scripts/agent_jobs.pl", "$repo/scripts/agent_jobs.pl") or die "copy jobs: $!";
File::Copy::copy("$root/scripts/eta_refresh.pl", "$repo/scripts/eta_refresh.pl") or die "copy refresh: $!";
chmod(0755, "$repo/scripts/agent_jobs.pl", "$repo/scripts/eta_refresh.pl");

my ($rc) = sh('git', 'init', '-q', '-b', 'working', $repo);
is($rc, 0, 'fixture repo initialised');
sh('git', '-C', $repo, 'config', 'user.email', '[PII_EMAIL_ADDRESS]');
sh('git', '-C', $repo, 'config', 'user.name', 'eta refresh test');
write_file("$repo/README", "base\n");
sh('git', '-C', $repo, 'add', '.');
sh('git', '-C', $repo, 'commit', '-q', '-m', 'base');

my $jobs_dir = "$repo/.git/agent-claims/jobs";
make_path($jobs_dir);
my $now = time;

sub seed_job {
	my ($id, $job) = @_;
	$job->{'id'} = $id;
	write_file("$jobs_dir/$id.json", $JSON->encode($job));
}
sub read_job {
	my ($id) = @_;
	my $text = read_file("$jobs_dir/$id.json");
	return $JSON->decode($text);
}
sub refresh {
	my (@args) = @_;
	return perl_cmd($repo, "$repo/scripts/eta_refresh.pl", '--root', $repo, @args);
}

# Calibration samples: six slice jobs at ratio 1.5, three bug jobs at 6.
my $n = 20;
for my $i (1 .. 6) {
	my $id = sprintf('%08d', $n++);
	seed_job($id, {
		title => "done slice $i", labels => ['slice'], paths => [], status => 'done',
		estimate_s => 7200, claimed_at => $now - 10800, completed_at => $now,
		created_at => $now - 20000, created_by => 'tester',
	});
}
for my $i (1 .. 3) {
	my $id = sprintf('%08d', $n++);
	seed_job($id, {
		title => "done bug $i", labels => ['bug'], paths => [], status => 'done',
		estimate_s => 3600, claimed_at => $now - 21600, completed_at => $now,
		created_at => $now - 30000, created_by => 'tester',
	});
}

# One roadmap, two estimated slices (suggested x1.5: 10800 + 5400), and
# one open bug slice whose label calibrates at x6 against overall x1.5.
seed_job('00000010', {
	title => 'Roadmap: fixture', labels => ['roadmap'], paths => ['docs/x.md'],
	status => 'open', body => "Status: active\n\nSource: docs/x.md",
	created_at => $now - 40000, created_by => 'tester',
});
seed_job('00000011', {
	title => 'slice one', labels => ['slice'], paths => [], parent_id => '00000010',
	status => 'open', estimate_s => 7200, body => 'work one',
	created_at => $now - 39000, created_by => 'tester',
});
seed_job('00000012', {
	title => 'slice two', labels => ['slice'], paths => [], parent_id => '00000010',
	status => 'open', estimate_s => 3600, body => 'work two',
	created_at => $now - 38000, created_by => 'tester',
});
seed_job('00000030', {
	title => 'buggy slice', labels => ['bug'], paths => [],
	status => 'open', estimate_s => 3600, body => 'diverges',
	created_at => $now - 37000, created_by => 'tester',
});

my $today = POSIX::strftime('%Y-%m-%d', localtime);
my ($code, $out) = refresh('--json');
is($code, 0, 'first refresh works') or diag($out);
my $first = $JSON->decode($out);
is_deeply($first->{'refreshed'}, ['00000010'], 'roadmap top line refreshed');
is($first->{'divergences'}[0]{'id'}, '00000030', 'diverging bug slice reported');

my $body = read_job('00000010')->{'body'};
my $want_line = "ETA remaining: ~4h30m (sum of 2 estimated open slices of 2 open; calibration x1.5 from 9 done job(s), $today).";
is((split /\n/, $body)[0], $want_line, 'top line carries the calibrated total');
like($body, qr/\n\nStatus: active\n\nSource: docs\/x\.md\z/, 'original body preserved below the line');

# Second run: no values changed, nothing rewritten.
my $before = read_file("$jobs_dir/00000010.json");
($code, $out) = refresh('--json');
is($code, 0, 'second refresh works') or diag($out);
my $second = $JSON->decode($out);
is_deeply($second->{'refreshed'}, [], 'second run refreshes nothing');
is_deeply($second->{'unchanged'}, ['00000010'], 'second run reports the roadmap unchanged');
is(read_file("$jobs_dir/00000010.json"), $before, 'job file byte-identical after a no-op run');

# Grow a slice hugely: dry-run sees the move but writes nothing.
my $s1 = read_job('00000011');
$s1->{'estimate_s'} = 72000;
write_file("$jobs_dir/00000011.json", $JSON->encode($s1));
($code, $out) = refresh('--json', '--dry-run');
is($code, 0, 'dry-run works') or diag($out);
my $dry = $JSON->decode($out);
is($dry->{'moved'}[0]{'id'}, '00000010', 'dry-run flags the >20% move');
is(read_file("$jobs_dir/00000010.json"), $before, 'dry-run writes nothing');

# Real run: line updates and one report job collects move + divergence.
($code, $out) = refresh('--json');
is($code, 0, 'real run works') or diag($out);
my $third = $JSON->decode($out);
my $report_id = $third->{'report_job'} // '';
ok(length $report_id, 'report job posted for the move') or diag($out);
my $report_body = length $report_id ? (read_job($report_id)->{'body'} // '') : '';
like($report_body, qr/job 00000010 /, 'report names the moved roadmap');
like($report_body, qr/job 00000030 /, 'report names the diverging slice');
like((split /\n/, read_job('00000010')->{'body'})[0], qr/^ETA remaining: ~1d7h30m /, 'top line shows the new total');

# The daily utility wiring is in place.
my $util = read_file("$root/perl/utility_jobs.pl");
like($util, qr/\$gb::timeouts->\{'eta_refresh'\}->\{'subroutine'\}/, 'utility slot subroutine registered');
like($util, qr/scripts\/eta_refresh\.pl/, 'utility slot runs the refresh script');
my $gb = read_file("$root/perl/gb/01_state_and_defaults.pl");
like($gb, qr/'eta_refresh' => \{ interval => 24 \* 60 \* 60, toggle => 'on', timeout => 300, group => 'daily' \}/,
	'daily on-by-default timeout registered');

done_testing();
