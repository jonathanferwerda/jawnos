#!/usr/bin/perl
# tests-for: scripts/roadmap_jobs_seed.pl
# covers:    seeding the shared job board from docs/roadmap.md - open season steps
#            and active/under-way docs become jobs, closed or paused docs are
#            skipped, and a re-run is idempotent

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $seed = abs_path("$FindBin::Bin/../scripts/roadmap_jobs_seed.pl");
my $jobs = abs_path("$FindBin::Bin/../scripts/agent_jobs.pl");
ok(-f $seed, 'roadmap_jobs_seed.pl exists');
ok(-f $jobs, 'agent_jobs.pl exists');

my $JSON = JSON::PP->new->utf8;

sub sh {
	delete local $ENV{'GIT_DIR'};
	delete local $ENV{'GIT_WORK_TREE'};
	delete local $ENV{'GIT_INDEX_FILE'};
	delete local $ENV{'GIT_OBJECT_DIRECTORY'};
	delete local $ENV{'GIT_COMMON_DIR'};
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

my $dir = tempdir(CLEANUP => 1);
my $repo = abs_path($dir) . '/repo';
make_path("$repo/scripts", "$repo/docs");
my ($rc) = sh('git', 'init', '-q', '-b', 'working', $repo);
is($rc, 0, 'fixture repo initialised');
sh('git', '-C', $repo, 'config', 'user.email', 'seed-test@example.invalid');
sh('git', '-C', $repo, 'config', 'user.name', 'seed test');
copy($jobs, "$repo/scripts/agent_jobs.pl") or die "copy jobs: $!";
write_file("$repo/docs/roadmap.md", <<'MD');
# Roadmap — fixture

## This season — three finishable steps

| # | Step | Done when |
|---|---|---|
| 1 | Define "great" with numbers | the table below has targets and a review date |
| 2 | Battery/process experiment | idle CPU < 3% and PSS < 800 MB |
| 3 | Desktop install on a clean VM | **done 2026-12-02** — installed |

## Documents, by status

| Doc | Status | Read it for |
|---|---|---|
| `docs/platform-roadmap.md` | **active** | Windows native install |
| `docs/desktop-wayland.md` | **under way** | the Sway desktop session |
| `docs/infrastructure-roadmap.md` | **active but off-path** | hub/VPS/tailnet move |
| `docs/transcription-roadmap.md` | **complete — 2026-11-27** | whisper roles |
| `docs/refresh-roadmap.md` | **done — forward floor 0** | refresh metric |
| `docs/migration-roadmap.md` | **paused** | per-worker port reference |
| `docs/memory-index.md` | **built — first slice** | Guide note index |
| `docs/platform-p0.md` | **historical** | the P0 record |
MD
sh('git', '-C', $repo, 'add', '-A');
sh('git', '-C', $repo, '-c', 'user.name=seed test', '-c', 'user.email=seed-test@example.invalid', 'commit', '-q', '-m', 'seed');

my $jobs_dir = "$repo/.git/agent-claims/jobs";

sub seed_cmd {
	my (@args) = @_;
	my $old = getcwd();
	chdir($repo) or die "chdir: $!";
	my ($code, $out) = sh($^X, $seed, @args);
	chdir($old);
	return ($code, $out);
}

sub job_files {
	opendir(my $dh, $jobs_dir) or return ();
	my @f = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	return @f;
}

sub job_by_task {
	my ($task) = @_;
	for my $f (job_files()) {
		my $text = read_file("$jobs_dir/$f");
		my $j = eval { $JSON->decode($text) };
		next unless ref $j eq 'HASH';
		return $j if ($j->{'task'} // '') eq $task;
	}
	return undef;
}

# help
my $out;
($rc, $out) = seed_cmd('--help');
is($rc, 0, 'help exits 0');
like($out, qr/roadmap_jobs_seed\.pl/, 'help names the script');

# dry run writes nothing
($rc, $out) = seed_cmd('--root', $repo, '--agent', 'seed-test', '--dry-run');
is($rc, 0, 'dry run exits 0');
like($out, qr/would post.*season-step-1/s, 'dry run previews the open season step');
is(scalar(job_files()), 0, 'dry run writes no job files');

# first run posts the open season steps and active docs
($rc, $out) = seed_cmd('--root', $repo, '--agent', 'seed-test');
is($rc, 0, 'seed exits 0');
like($out, qr/posted 00000001/s, 'seed prints posted ids');
is(scalar(job_files()), 5, 'five jobs posted: two season steps and three active docs');

my $s1 = job_by_task('season-step-1');
ok($s1, 'open season step 1 is a job');
is($s1->{'title'}, 'This season: Define "great" with numbers', 'season step title');
is_deeply($s1->{'labels'}, [ 'roadmap', 'season' ], 'season labels');
is_deeply($s1->{'paths'}, [ 'docs/roadmap.md' ], 'season paths');
like($s1->{'body'}, qr/a review date/, 'season body carries the done-when');
ok(job_by_task('season-step-2'), 'open season step 2 is a job');
ok(!job_by_task('season-step-3'), 'a done season step is skipped');

my $p = job_by_task('roadmap-platform-roadmap');
ok($p, 'the active platform roadmap is a job');
is($p->{'title'}, 'Roadmap: platform-roadmap (active)', 'active roadmap title');
is_deeply($p->{'labels'}, [ 'roadmap' ], 'roadmap label');
is_deeply($p->{'paths'}, [ 'docs/platform-roadmap.md' ], 'roadmap path');
like($p->{'body'}, qr/Windows native install/, 'roadmap body carries the read-it-for');
my $w = job_by_task('roadmap-desktop-wayland');
ok($w, 'an under-way roadmap is a job');
is($w->{'title'}, 'Roadmap: desktop-wayland (under way)', 'under-way title');
my $o = job_by_task('roadmap-infrastructure-roadmap');
ok($o, 'an active off-path roadmap is a job');
is($o->{'title'}, 'Roadmap: infrastructure-roadmap (active but off-path)', 'off-path title');

for my $skip (qw(roadmap-transcription-roadmap roadmap-refresh-roadmap roadmap-migration-roadmap roadmap-memory-index roadmap-platform-p0)) {
	ok(!job_by_task($skip), "closed or paused $skip is not a job");
}

# idempotent re-run
($rc, $out) = seed_cmd('--root', $repo, '--agent', 'seed-test', '--json');
is($rc, 0, 're-run exits 0');
my $ans = $JSON->decode($out);
is(scalar(@{ $ans->{'posted'} }), 0, 're-run posts nothing');
is(scalar(@{ $ans->{'skipped'} }), 5, 're-run skips the five present jobs');
is(scalar(job_files()), 5, 're-run does not duplicate job files');
like($ans->{'skipped'}[0]{'title'}, qr/./, 're-run names an existing job');

done_testing;
