#!/usr/bin/perl
# tests-for: templates/apps/intelligence/claim_job.html.ep templates/apps/intelligence/claim_job_node.html.ep docs/roadmap-slices.md scripts/roadmap_slices.pl
# covers:    the Roadmap slice detail reader and its templates: the domain rejects a bad id,
#            the detail partial shows acceptance/verify/tree, the node partial recurses,
#            and the design doc keeps its status and phase plan.

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use JawnOSTest;
use RepoSource;

subs::preload('intelligence_claim_job');

my $root = repo_root();
my $detail = read_file("$root/templates/apps/intelligence/claim_job.html.ep");
my $node   = read_file("$root/templates/apps/intelligence/claim_job_node.html.ep");
my $board  = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
my $ide    = read_file("$root/templates/ide.html.ep");
my $doc    = read_file("$root/docs/roadmap-slices.md");
my $help   = read_file("$root/perl/help/topics_apps.pl");

# The reader refuses a malformed id before it runs the job script.
my $no_id = &subs::intelligence_claim_job('');
is($no_id->{'ok'}, 0, 'the job detail reader refuses an empty id');
like($no_id->{'error'}, qr/job id is required/, 'the refusal names the id');
my $bad = &subs::intelligence_claim_job('not-an-id');
is($bad->{'ok'}, 0, 'the job detail reader refuses a non-numeric id');
like($bad->{'error'}, qr/job id is required/, 'the non-numeric refusal names the id');

# The detail partial renders the job facts and walks the tree.
like($detail, qr/claim_job_detail_inner/, 'the detail partial has its inner panel');
like($detail, qr/Done when/, 'the detail partial labels acceptance');
like($detail, qr/Verify/, 'the detail partial labels verify commands');
like($detail, qr/Source/, 'the detail partial labels the source reference');
like($detail, qr/Depends on/, 'the detail partial labels dependencies');
like($detail, qr/Thread/, 'the detail partial labels the linked thread');
like($detail, qr/Prompt/, 'the detail partial offers the stored prompt');
like($detail, qr/claim_job_ancestor/, 'the detail partial offers the ancestor path');
like($detail, qr/include 'apps\/intelligence\/claim_job_node'/, 'the detail partial renders slice nodes');
like($detail, qr/No slices yet/, 'the detail partial explains an empty tree');

like($node, qr/claim_slice_open/, 'a slice node opens its own detail');
like($node, qr/data-job-id=/, 'a slice node carries its job id');
like($node, qr/include 'apps\/intelligence\/claim_job_node'/, 'a slice node recurses for children');

# The roadmap board only shows roots in the columns and opens detail on click.
like($board, qr/data-job-detail=/, 'a roadmap card opens its detail');
like($board, qr/role="button" tabindex="0"/, 'a roadmap card is a keyboard button');
like($board, qr/eq 'slice'/, 'slice-labelled children stay out of the whiteboard');
like($board, qr/slice_children/, 'the roadmap counts slice children');

# The IDE carries a stable drawer beside the polled board.
like($ide, qr/id="ide_claim_detail"/, 'the IDE carries the detail drawer');
like($ide, qr/id="ide_claim_detail"[^>]*hidden/, 'the drawer starts hidden');
like($ide, qr/#ide_claim_detail \.claim_job_title/, 'the drawer has its own styles');

# The help topic describes the Roadmap click-through in the on-screen words.
like($help, qr/Clicking a Roadmap card|Press a Roadmap card/i, 'the IDE help names opening a Roadmap card');

# The design doc keeps its implemented status and remaining phases.
like($doc, qr/\*\*Status:\*\* active/, 'the design doc is active');
like($doc, qr/Phases 1–3 landed/, 'the design doc records the landed phases');
like($doc, qr/### Phase 3 — Doc slicer \(landed\)/, 'the design doc marks the doc slicer landed');
like($doc, qr/### Phase 4/, 'the design doc keeps the model decomposition phase');
like($doc, qr/### Phase 5/, 'the design doc keeps the prompt/thread phase');
like($doc, qr/### Phase 6/, 'the design doc keeps the scheduling phase');
like($doc, qr/00000005/, 'the design doc names the first roadmap example');

# ---- the deterministic doc slicer -----------------------------------------
my $slicer = abs_path("$FindBin::Bin/../scripts/roadmap_slices.pl");
my $jobs_script = abs_path("$FindBin::Bin/../scripts/agent_jobs.pl");
ok(-f $slicer, 'roadmap_slices.pl exists');
ok(-f $jobs_script, 'agent_jobs.pl exists');

my $JSON = JSON::PP->new->utf8;
my $dir = tempdir(CLEANUP => 1);
my $repo = abs_path($dir) . '/repo';
make_path("$repo/scripts", "$repo/docs");
my ($rc) = sh('git', 'init', '-q', '-b', 'working', $repo);
is($rc, 0, 'slicer fixture repo initialised');
sh('git', '-C', $repo, 'config', 'user.email', 'slicer@example.test');
sh('git', '-C', $repo, 'config', 'user.name', 'slicer test');
copy($jobs_script, "$repo/scripts/agent_jobs.pl") or die "copy jobs: $!";
copy($slicer, "$repo/scripts/roadmap_slices.pl") or die "copy slicer: $!";
chmod(0755, "$repo/scripts/agent_jobs.pl", "$repo/scripts/roadmap_slices.pl");

my $fixture_doc = <<'MD';
# Fixture roadmap

### Slice 0 — Inventory and baselines
- first open bullet that spans
  two lines
- **First piece landed 2026-12-24:** already done
- Remaining: do the next thing
**Exit:** the matrix is measured

### Slice 1 — Another slice
- **Started thing started 2026-12-24:** partial
- real open work
**Exit:** exit one
spanning two lines

### Not a slice
nothing here
MD
write_file("$repo/docs/fixture-roadmap.md", $fixture_doc);
sh('git', '-C', $repo, 'add', '-A');
sh('git', '-C', $repo, '-c', 'user.name=slicer test', '-c', 'user.email=slicer@example.test',
	'commit', '-q', '-m', 'fixture');
my $jobs_dir = "$repo/.git/agent-claims/jobs";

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

sub in_repo_cmd {
	my ($script, @args) = @_;
	my $old = getcwd();
	chdir($repo) or die "chdir $repo: $!";
	my ($code, $out) = sh($^X, $script, @args);
	chdir($old) or die "chdir back: $!";
	return ($code, $out);
}

sub job_cmd   { my (@args) = @_; in_repo_cmd($jobs_script, @args); }
sub slicer_cmd { my (@args) = @_; in_repo_cmd($slicer, @args); }

sub job_files {
	opendir(my $dh, $jobs_dir) or return ();
	my @f = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	return @f;
}

sub job_by_id {
	my ($id) = @_;
	my $text = read_file("$jobs_dir/$id.json");
	return $JSON->decode($text);
}

my ($code, $out) = job_cmd('post', '--json', '--agent', 'slicer-test',
	'--title', 'fixture roadmap', '--task', 'roadmap-fixture',
	'--body', 'Source: docs/fixture-roadmap.md');
is($code, 0, 'fixture roadmap job posted');
my $root_job = $JSON->decode($out)->{job};
my $root_id = $root_job->{id};

($code, $out) = slicer_cmd('--job', $root_id, '--root', $repo, '--agent', 'slicer-test', '--json');
is($code, 0, 'slicer run exits 0');
my $ans = $JSON->decode($out);
is($ans->{parsed}, 2, 'the slicer parses the two numbered Slice sections');
is(scalar(@{ $ans->{posted} }), 2, 'the slicer posts one child per slice');
is(scalar(job_files()), 3, 'the root and two slice jobs exist');

my $s0 = job_by_id($ans->{posted}[0]{id});
my $s1 = job_by_id($ans->{posted}[1]{id});
is($s0->{parent_id}, $root_id, 'slice 0 is a child of the roadmap job');
is($s0->{task}, 'roadmap-fixture-slice-0', 'slice 0 task slug comes from the parent task and key');
is($s0->{title}, 'Slice 0 - Inventory and baselines', 'slice 0 title');
like($s0->{acceptance}, qr/the matrix is measured/, 'Exit becomes acceptance');
is($s0->{source_ref}, 'docs/fixture-roadmap.md#slice-0', 'source ref names the doc anchor');
is($s0->{order}, 0, 'slice 0 keeps its number as order');
is_deeply($s0->{labels}, [ 'slice' ], 'slice jobs carry the slice label so the whiteboard hides them');
is($s0->{generated_by}, 'doc-slicer', 'the generator is recorded');
ok(length($s0->{source_hash}) >= 16, 'the section hash is recorded');
like($s0->{body}, qr/Landed items summarised: 1/, 'the body summarises landed items');
like($s0->{body}, qr/first open bullet that spans two lines/, 'continuation lines join the open bullet');
like($s0->{body}, qr/Remaining: do the next thing/, 'Remaining stays in open work');
like($s1->{acceptance}, qr/exit one spanning two lines/, 'Exit continuation joins acceptance');
is($s1->{source_ref}, 'docs/fixture-roadmap.md#slice-1', 'slice 1 source ref');

($code, $out) = slicer_cmd('--job', $root_id, '--root', $repo, '--agent', 'slicer-test', '--json');
is($code, 0, 'second slicer run exits 0');
$ans = $JSON->decode($out);
is(scalar(@{ $ans->{posted} }), 0, 'a re-run posts nothing');
is(scalar(@{ $ans->{updated} }), 0, 'a re-run updates nothing');
is(scalar(@{ $ans->{skipped} }), 2, 'a re-run skips both present slices');
is(scalar(job_files()), 3, 'a re-run creates no duplicate files');

my $new_doc = $fixture_doc;
$new_doc =~ s/the matrix is measured/the matrix and baseline are measured/;
write_file("$repo/docs/fixture-roadmap.md", $new_doc);
($code, $out) = slicer_cmd('--job', $root_id, '--root', $repo, '--agent', 'slicer-test', '--json');
is($code, 0, 'changed-doc run exits 0');
$ans = $JSON->decode($out);
is(scalar(@{ $ans->{updated} }), 1, 'one unclaimed open child is updated');
is(scalar(@{ $ans->{skipped} }), 1, 'the unchanged child is skipped');
$s0 = job_by_id($s0->{id});
like($s0->{acceptance}, qr/the matrix and baseline are measured/, 'the updated child carries the new acceptance');

# A claimed child is never replaced when its source changes.
($code, $out) = job_cmd('take', '--id', $s0->{id}, '--status', 'planning', '--agent', 'slicer-test', '--json');
is($code, 0, 'slice 0 is now claimed');
my $claimed_title = $s0->{title};
$new_doc =~ s/Slice 0 — Inventory and baselines/Slice 0 — Changed after claim/;
$new_doc =~ s/Slice 1 — Another slice/Slice 1 — Changed and unclaimed/;
write_file("$repo/docs/fixture-roadmap.md", $new_doc);
($code, $out) = slicer_cmd('--job', $root_id, '--root', $repo, '--agent', 'slicer-test', '--json');
is($code, 0, 'claimed-change run exits 0');
$ans = $JSON->decode($out);
is(scalar(@{ $ans->{updated} }), 1, 'only the unclaimed changed child is updated');
is(scalar(@{ $ans->{skipped} }), 1, 'the claimed changed child is skipped');
$s0 = job_by_id($s0->{id});
is($s0->{title}, $claimed_title, 'the claimed child keeps its title');
$s1 = job_by_id($s1->{id});
is($s1->{title}, 'Slice 1 - Changed and unclaimed', 'the unclaimed child takes the new title');
like($ans->{skipped}[0]{reason}, qr/claimed/, 'the skip names the claim');

# A dry run previews a new slice without writing it.
$new_doc .= "\n### Slice 2 — A third slice\n- open work\n**Exit:** three done\n";
write_file("$repo/docs/fixture-roadmap.md", $new_doc);
($code, $out) = slicer_cmd('--job', $root_id, '--root', $repo, '--dry-run', '--json');
is($code, 0, 'dry-run exits 0');
$ans = $JSON->decode($out);
is($ans->{dry_run}, 1, 'dry-run is marked in the answer');
is(scalar(@{ $ans->{posted} }), 1, 'dry-run previews the new slice');
is(scalar(job_files()), 3, 'dry-run writes no job file');
($code, $out) = slicer_cmd('--job', $root_id, '--root', $repo, '--agent', 'slicer-test', '--json');
is($code, 0, 'real run posts the new slice');
$ans = $JSON->decode($out);
is(scalar(@{ $ans->{posted} }), 1, 'the new slice is posted');
is(scalar(job_files()), 4, 'the new slice file exists');

# Usage and missing inputs.
($code, $out) = slicer_cmd('--root', $repo);
is($code, 2, 'slicer without --job is a usage error');
like($out, qr/--job JOB_ID is required/, 'the usage names --job');
($code, $out) = slicer_cmd('--job', '999999', '--root', $repo, '--json');
is($code, 1, 'slicer refuses a missing job');
like($out, qr/no job 0*999999/, 'the refusal names the missing job');
write_file("$repo/docs/no-slices.md", "# No slices\n\njust prose\n");
($code, $out) = job_cmd('post', '--json', '--agent', 'slicer-test',
	'--title', 'no slices job', '--task', 'roadmap-noslices',
	'--body', 'Source: docs/no-slices.md');
my $nosec_id = $JSON->decode($out)->{job}{id};
($code, $out) = slicer_cmd('--job', $nosec_id, '--root', $repo, '--json');
is($code, 1, 'a doc with no Slice headings is refused');
like($out, qr/no '### Slice' sections/, 'the refusal names the missing headings');

done_testing;
