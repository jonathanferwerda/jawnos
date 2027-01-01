#!/usr/bin/perl
# tests-for: templates/apps/intelligence/claim_job.html.ep templates/apps/intelligence/claim_job_node.html.ep templates/apps/intelligence/claim_job_proposal.html.ep templates/apps/intelligence/claim_job_ready.html.ep templates/apps/intelligence/claim_progress_node.html.ep docs/roadmap-slices.md scripts/roadmap_slices.pl
# covers:    the Roadmap slice detail reader and templates, the doc slicer,
#            the model decomposition parser/prompt/seams, and the prompt builder,
#            local/remote coding thread start and job link.

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Mojo::Template;
use Symbol qw(gensym);
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use JawnOSTest;
use RepoSource;

subs::preload(qw(
	intelligence_claim_job intelligence_claim_doc_section intelligence_claim_slices_validate
	intelligence_claim_slices_parse intelligence_claim_decompose_prompt
	intelligence_claim_job_decompose intelligence_claim_slices_post
	intelligence_claim_prompt intelligence_claim_thread_start intelligence_claim_thread_link
	intelligence_claim_slice_gate intelligence_claim_ready_slices intelligence_claim_ready_start
	_claim_thread_agent
));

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
like($node, qr/data-thread=/, 'a slice node carries its linked thread for the View Agent menu');
like($node, qr/data-host=/, 'a slice node carries its linked host');
like($node, qr/include 'apps\/intelligence\/claim_job_node'/, 'a slice node recurses for children');

# The Progress panel is the consolidated project report: project cards with
# rolled-up done/total counts, slice rows through the recursive partial, and
# the menu actions on each row.
my $prog_node = read_file("$root/templates/apps/intelligence/claim_progress_node.html.ep");
like($board, qr/data-claim-pill="progress"/, 'the Progress pill exists');
like($board, qr/data-claim-panel="progress"/, 'the Progress panel exists');
like($board, qr/claim_progress_project/, 'the panel draws a project card per project');
like($board, qr/data-project-id=/, 'each project card names its job id');
like($board, qr/claim_progress_bar/, 'the project carries a progress bar');
like($board, qr/claim_progress_ratio/, 'the project carries a done / total ratio');
like($board, qr/prog_rollup/, 'the panel rolls slice counts up through the tree');
like($board, qr/prog_kids/, 'the panel groups jobs by parent_id');
like($board, qr!include 'apps/intelligence/claim_progress_node'!, 'the panel nests slices through the progress node partial');
like($board, qr/claim_progress_summary/, 'the report has an overall summary');
like($board, qr/claim_progress_others/, 'single root jobs live in the other jobs list');
like($board, qr/claim_progress_menu_btn/, 'each project and slice has a visible job menu button');
like($board, qr/data-panel-filter-bar="progress"/, 'Progress carries the search and filter bar');
like($board, qr/data-panel-filter-status="active" data-panel-filter-for="progress"/, 'Progress filters by status');
like($prog_node, qr/claim_progress_node/, 'a progress node is a slice row');
like($prog_node, qr/data-job-detail=/, 'a progress node opens its detail');
like($prog_node, qr/role="button" tabindex="0"/, 'a progress node is a keyboard button');
like($prog_node, qr!include 'apps/intelligence/claim_progress_node'!, 'a progress node recurses for sub-slices');
like($prog_node, qr/claim_progress_depth_/, 'nested sub-slices carry their depth');
like($prog_node, qr/claim_progress_order/, 'a slice row shows its order badge when it has one');
like($prog_node, qr/claim_graph_blocked/, 'a slice row names the jobs blocking it');
like($prog_node, qr/claim_graph_ready/, 'a slice whose dependencies are done reads Ready');
like($prog_node, qr/Blocked by/, 'the blocker line names the blocked wording');
like($prog_node, qr/depends_on/, 'the card reads the job depends_on list');
like($prog_node, qr/claim_progress_children/, 'sub-slices sit in an expandable details list');
like($prog_node, qr/claim_progress_menu_btn/, 'a slice row has a visible job menu button');
like($prog_node, qr/data-thread=/, 'a slice row carries its thread for the menu');
like($board, qr/rollup => \$prog_rollup/, 'the panel passes the roll-up to the slice partial');

# The real partials render with a synthetic project tree: the project rolls
# done/active/open counts through the subtree, a nested slice nests inside its
# details, dependencies read Ready or Blocked by, and the menu button is there.
{
	my $mt = Mojo::Template->new(vars => 1, namespace => 'ClaimProgressRenderTest');
	{
		no warnings 'redefine';
		*ClaimProgressRenderTest::include = sub {
			my ($name, @pairs) = @_;
			my %stash = @pairs;
			my $part = Mojo::Template->new(vars => 1, namespace => 'ClaimProgressRenderTest');
			return $part->render(scalar read_file("$root/templates/$name.html.ep"), \%stash);
		};
	}
	# A job timestamp is epoch seconds (the board's stored unit): the project's
	# "last" age is a real age, never 20799 days from a seconds/ms mix-up.
	my $now = int(time);
	my $last_at = $now - 7230;
	my @jobs = (
		{ id => '00000013', title => 'Roadmap: stage-roadmap (under way)', status => 'open', labels => [ 'roadmap' ], updated_at => $last_at },
		{ id => '00000014', title => 'Slice 1 - one', status => 'done', labels => [ 'slice' ], parent_id => '00000013', order => 1 },
		{ id => '00000015', title => 'Slice 2 - two', status => 'open', labels => [ 'slice' ], parent_id => '00000013', order => 2, depends_on => [ '00000014' ] },
		{ id => '00000016', title => 'Slice 3 - three', status => 'building', labels => [ 'slice' ], parent_id => '00000013', order => 3, depends_on => [ '00000015' ] },
		{ id => '00000017', title => 'Slice 4 - jawn-web', status => 'open', labels => [ 'slice' ], parent_id => '00000013', order => 4 },
		{ id => '00000018', title => 'Sub-slice - nested', status => 'done', labels => [ 'slice' ], parent_id => '00000017', order => 1 },
	);
	my $html = eval {
		$mt->render(scalar read_file("$root/templates/apps/intelligence/claim_board.html.ep"), {
			board => { ok => 1, active => [], stale => [], overlaps => [], worktrees => [], teams => [], peasants => [], counts => {}, jobs => \@jobs, ttl => 3600 },
		});
	};
	is($@, '', 'the claim board with the Progress panel renders');
	like($html // '', qr/data-claim-panel="progress"/, 'the Progress panel is on the rendered board');
	like($html // '', qr/2 \/ 6/, 'the stage project rolls up 2 done of 6 jobs');
	like($html // '', qr/claim_progress_project/, 'the stage project card is rendered');
	like($html // '', qr/data-job-detail="00000013"/, 'a project card opens its detail modal');
	unlike($html // '', qr/claim_progress_slices/, 'no slice tree is rendered inline on the card');
	unlike($html // '', qr/claim_progress_children/, 'no nested slice group is rendered inline');
	like($html // '', qr/claim_progress_kind/, 'project cards carry a root-job badge');
	like($html // '', qr/data-updated=/, 'project cards carry the last-worked-on time the sort reads');
	like($html // '', qr/claim_progress_updated/, 'project cards show when they were last worked on');
	like($html // '', qr/data-sort-id="00000013"/, 'the project carries a stable sort id');
	like($html // '', qr/claim_progress_bar[^>]*title="2 \/ 6"/, 'the project draws its own progress bar');
	like($html // '', qr/claim_progress_menu_btn/, 'each row carries the job menu button');
	like($html // '', qr/claim_progress_updated[^>]*>last 2h</, 'the project last-worked age reads a real age (2h) from an epoch-seconds timestamp');
	unlike($html // '', qr/20799d/, 'the seconds/ms mix-up age is gone');
	like($html // '', qr/data-updated="$last_at"/, 'the sort attribute carries the seconds timestamp the age reads');
	{
		my @ms_jobs = map { $_->{'id'} eq '00000013' ? { %$_, updated_at => $last_at * 1000 } : $_ } @jobs;
		my $ms_html = eval {
			$mt->render(scalar read_file("$root/templates/apps/intelligence/claim_board.html.ep"), {
				board => { ok => 1, active => [], stale => [], overlaps => [], worktrees => [], teams => [], peasants => [], counts => {}, jobs => \@ms_jobs, ttl => 3600 },
			});
		};
		like($ms_html // '', qr/claim_progress_updated[^>]*>last 2h</, 'an epoch-milliseconds timestamp reads the same 2h age');
		like($ms_html // '', qr/data-updated="$last_at"/, 'the millisecond timestamp is normalised to seconds for the sort too');
	}
}

# The Claims panel renders declared per-file areas: an areas line under the
# paths, a disjoint-areas badge and banner (never a hot share), and the areas
# in the pane search text.
{
	my $mt = Mojo::Template->new(vars => 1, namespace => 'ClaimAreasRenderTest');
	{
		no warnings 'redefine';
		*ClaimAreasRenderTest::include = sub {
			my ($name, @pairs) = @_;
			my %stash = @pairs;
			my $part = Mojo::Template->new(vars => 1, namespace => 'ClaimAreasRenderTest');
			return $part->render(scalar read_file("$root/templates/$name.html.ep"), \%stash);
		};
	}
	my $now = time;
	my @claims = (
		{ id => '00000001', agent => 'agent-a', task => 'alpha', goal => 'alpha area work', paths => [ 'lib/BigFile.pm' ], areas => [ 'lib/BigFile.pm#alphaSym' ], worktree => '/tmp/areaone', branch => 'agent/areaone', updated => $now - 60, started => $now - 120, age => 60, percent => '0.2' },
		{ id => '00000002', agent => 'agent-b', task => 'beta', goal => 'beta area work', paths => [ 'lib/BigFile.pm' ], areas => [ 'lib/BigFile.pm#betaSym' ], worktree => '/tmp/areatwo', branch => 'agent/areatwo', updated => $now - 90, started => $now - 180, age => 90, percent => '0.3' },
		{ id => '00000003', agent => 'agent-c', task => 'plain', goal => 'no areas here', paths => [ 'lib/Plain.pm' ], worktree => '/tmp/plainwt', branch => 'agent/plain', updated => $now - 30, started => $now - 60, age => 30, percent => '0.1' },
	);
	my $html = eval {
		$mt->render(scalar read_file("$root/templates/apps/intelligence/claim_board.html.ep"), {
			board => { ok => 1, active => \@claims, stale => [], overlaps => [
				{ kind => 'area', a => '00000001', b => '00000002', a_agent => 'agent-a', a_task => 'alpha', b_agent => 'agent-b', b_task => 'beta', paths => [ 'lib/BigFile.pm areas alphaSym vs betaSym (disjoint)' ], tasks => [] },
			], worktrees => [], teams => [], peasants => [], counts => {}, jobs => [], ttl => 3600 },
		});
	};
	is($@, '', 'the claim board with claim areas renders');
	like($html // '', qr/class="claim_paths claim_areas"/, 'an areas line is rendered under the paths');
	is(scalar(() = ($html // '') =~ /claim_areas"/g), 2, 'only the two claims with areas get an areas line');
	like($html // '', qr/lib\/BigFile\.pm#alphaSym/, 'the first declared area is shown');
	like($html // '', qr/lib\/BigFile\.pm#betaSym/, 'the second declared area is shown');
	like($html // '', qr/>Disjoint areas<\/span>/, 'the claim row badge names the disjoint areas');
	like($html // '', qr/<b>Disjoint areas<\/b>/, 'the overlap banner names the disjoint areas');
	unlike($html // '', qr/Hot share/, 'a disjoint-area pair is not badged as a hot share');
	unlike($html // '', qr/Shared hot path/, 'a disjoint-area pair is not bannered as a hot share');
	like($html // '', qr/data-search="[^"]*lib\/bigfile\.pm#alphasym/, 'the areas are in the pane search text');
}

like($ide, qr/id="ide_claim_detail"/, 'the IDE carries the detail drawer');
like($ide, qr/id="ide_claim_detail"[^>]*hidden/, 'the drawer starts hidden');
like($ide, qr/#ide_claim_detail \.claim_job_title/, 'the drawer has its own styles');

# The help topic describes the Roadmap click-through in the on-screen words.
like($help, qr/Press a Progress project or slice/i, 'the IDE help names opening a Progress row');

# The design doc keeps its implemented status and remaining phases.
like($doc, qr/\*\*Status:\*\* complete/, 'the design doc is complete');
like($doc, qr/all six phases landed/, 'the design doc records all six phases landed');
like($doc, qr/### Phase 3 — Doc slicer \(landed\)/, 'the design doc marks the doc slicer landed');
like($doc, qr/### Phase 4 — Model decomposition \(landed\)/, 'the design doc marks model decomposition landed');
like($doc, qr/### Phase 5 — Prompt builder and thread start \(landed\)/, 'the design doc marks the prompt/thread phase landed');
like($doc, qr/### Phase 6 — Scheduling \(landed\)/, 'the design doc marks the scheduling phase landed');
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

# ---- document section extraction ------------------------------------------
my $sample_doc = "# Title\n\n## Section A\nAlpha line.\n\n### Sub A\nSub text.\n\n## Section B\nBeta.\n";
my $sec_a = &subs::intelligence_claim_doc_section($sample_doc, 'section-a');
like($sec_a, qr/^## Section A/, 'an anchor returns its heading section');
like($sec_a, qr/Sub text/, 'a section keeps its subheadings');
unlike($sec_a, qr/Beta/, 'a section stops at the next same-level heading');
like(&subs::intelligence_claim_doc_section($sample_doc, 'slice-4'), qr/^# Title/, 'an unmatched anchor falls back to the whole doc');
like(&subs::intelligence_claim_doc_section($sample_doc, ''), qr/Alpha line/, 'an empty anchor returns the whole doc');

# ---- model answer parsing and validation ----------------------------------
my $fenced = "```json\n{\"slices\":[{\"key\":\"One\",\"title\":\"First slice\",\"goal\":\"do it\",\"paths\":[\"lib/Foo.pm\",\"docs/x.md\"],\"acceptance\":\"tests pass\",\"verify\":[\"perl t/1.t\"],\"depends_on\":[\"missing\",\"one\"]},{\"title\":\"Second\",\"depends_on\":[\"one\"]},{\"key\":\"one\",\"title\":\"Duplicate key\"}]}\n```";
my $parsed = &subs::intelligence_claim_slices_parse($fenced, max => 2);
is($parsed->{ok}, 1, 'fenced JSON parses');
is(scalar(@{ $parsed->{slices} }), 2, 'max caps the number of slices');
is($parsed->{slices}[0]{key}, 'one', 'a slice key is slugified');
is_deeply($parsed->{slices}[0]{paths}, [ 'lib/Foo.pm', 'docs/x.md' ], 'safe paths are kept');
is_deeply($parsed->{slices}[0]{depends_on}, [], 'missing and self dependencies are dropped');
is($parsed->{slices}[1]{key}, 'second', 'a missing key comes from the title');
is_deeply($parsed->{slices}[1]{depends_on}, [ 'one' ], 'a known dependency is kept');

my $dups = &subs::intelligence_claim_slices_parse('[{"key":"one","title":"A"},{"key":"one","title":"B"}]');
is($dups->{ok}, 1, 'bare JSON array parses');
is($dups->{slices}[1]{key}, 'one-2', 'a duplicate key is made unique');

my $unsafe = &subs::intelligence_claim_slices_parse('[{"key":"x","title":"Bad path","paths":["../secret"]}]');
is($unsafe->{ok}, 0, 'a parent-directory path is refused');
like($unsafe->{error}, qr/unsafe path/, 'the refusal names the path');
my $abs_path = &subs::intelligence_claim_slices_parse('[{"key":"x","title":"Absolute","paths":["/etc/passwd"]}]');
is($abs_path->{ok}, 0, 'an absolute path is refused');
my $bad_json = &subs::intelligence_claim_slices_parse('not json at all');
is($bad_json->{ok}, 0, 'non-JSON is refused');
like($bad_json->{error}, qr/not valid JSON/, 'the refusal names the JSON problem');
my $empty = &subs::intelligence_claim_slices_parse('{"slices":[]}');
is($empty->{ok}, 0, 'an empty slice list is refused');
my $no_title = &subs::intelligence_claim_slices_parse('[{"key":"x"}]');
is($no_title->{ok}, 0, 'a slice without a title is refused');

# ---- the decomposition prompt and model seam ------------------------------
my $decomp_detail = {
	ok => 1, id => '00000123',
	ancestors => [ { id => '00000001', title => 'Roadmap root', status => 'open' } ],
	job => {
		id => '00000123', title => 'Slice 4 - Web engine', status => 'open',
		body => 'Build the jawn-web engine.', acceptance => 'parity on all three machines',
		paths => [ 'engine/crates/jawn-web' ], source_ref => 'docs/x.md#slice-4',
		children => [ { id => '00000124', title => 'Existing landed part', status => 'done' } ],
	},
};
my @seen;
my $decomposed = &subs::intelligence_claim_job_decompose('00000123',
	detail => $decomp_detail, section => "### Slice 4\n- open work on the engine\n",
	model_call => sub {
		my ($messages, $role, $thinking, $prompt) = @_;
		push @seen, { messages => $messages, role => $role, thinking => $thinking, prompt => $prompt };
		return '{"slices":[{"key":"dom","title":"DOM slice","goal":"add the DOM","paths":["engine/crates/jawn-web/src/dom.rs"],"acceptance":"DOM tests pass","verify":["cargo test -p jawn-web"],"depends_on":[]}]}';
	});
is($decomposed->{ok}, 1, 'the decomposition seam returns a preview');
is($decomposed->{id}, '00000123', 'the preview names the job');
is(scalar(@{ $decomposed->{slices} }), 1, 'the preview carries the proposed slice');
is($decomposed->{slices}[0]{title}, 'DOM slice', 'the preview carries the slice title');
is(scalar(@seen), 1, 'the model seam ran once');
is($seen[0]{role}, 'coding_assistant', 'the decomposition uses the coding-assistant role');
my $user_msg = $seen[0]{messages}[1]{content} // '';
like($user_msg, qr/Slice 4 - Web engine/, 'the prompt names the job');
like($user_msg, qr/Roadmap root/, 'the prompt names the roadmap path');
like($user_msg, qr/Existing landed part/, 'the prompt lists existing children');
like($user_msg, qr/open work on the engine/, 'the prompt carries the source section');
like($user_msg, qr/Return only JSON/, 'the prompt asks for strict JSON');
like($user_msg, qr/at most 6 child slices/, 'the prompt bounds the slice count');

my $model_bad = &subs::intelligence_claim_job_decompose('00000123',
	detail => $decomp_detail, section => '', model_call => sub { return 'not json' });
is($model_bad->{ok}, 0, 'a malformed model answer is refused');
like($model_bad->{error}, qr/not valid JSON/, 'the malformed refusal says JSON');
my $model_down = &subs::intelligence_claim_job_decompose('00000123',
	detail => $decomp_detail, section => '', model_call => sub { return { error => 'model down' } });
is($model_down->{ok}, 0, 'a model error is refused');
like($model_down->{error}, qr/model down/, 'the model error is reported');
is(&subs::intelligence_claim_job_decompose('', detail => $decomp_detail)->{ok}, 0, 'decompose refuses a missing id');

# ---- accepting a preview posts children idempotently --------------------->
($code, $out) = job_cmd('post', '--json', '--agent', 'model-test',
	'--title', 'model parent', '--task', 'roadmap-model-parent', '--body', 'parent body');
my $mp_id = $JSON->decode($out)->{job}{id};
my $repo_ref = { root => $repo, common => "$repo/.git" };
my $proposal = [
	{ key => 'two', title => 'Second', goal => 'second goal', paths => [ 'lib/Two.pm' ],
		acceptance => 'two done', verify => [ 'perl t/2.t' ], depends_on => [ 'one' ], order => 1 },
	{ key => 'one', title => 'First', goal => 'first goal', paths => [ 'lib/One.pm' ],
		acceptance => 'one done', verify => [ 'perl t/1.t', 'cargo test' ], depends_on => [], order => 0 },
];
my $posted = &subs::intelligence_claim_slices_post($mp_id, $proposal,
	repo => $repo_ref, agent => 'model-test', generated_by => 'model:test');
is($posted->{ok}, 1, 'accepting a preview posts its slices');
is(scalar(@{ $posted->{posted} }), 2, 'both approved slices are posted');
is($posted->{posted}[0]{key}, 'one', 'dependencies post first');
is($posted->{posted}[1]{key}, 'two', 'the dependent slice posts after its dependency');
my $one_id = $posted->{posted}[0]{id};
my $two_id = $posted->{posted}[1]{id};
my $one_job = job_by_id($one_id);
my $two_job = job_by_id($two_id);
is($one_job->{task}, 'roadmap-model-parent-one', 'the child task slug comes from the parent task and key');
is($one_job->{parent_id}, $mp_id, 'the approved slice is a child of the parent job');
is_deeply($one_job->{labels}, [ 'slice' ], 'the approved slice carries the slice label');
is_deeply($one_job->{verify}, [ 'perl t/1.t', 'cargo test' ], 'verify commands are stored');
is($one_job->{generated_by}, 'model:test', 'the generator is recorded');
is($one_job->{source_ref}, "job:$mp_id", 'a parent with no source ref falls back to the job');
is_deeply($two_job->{depends_on}, [ $one_id ], 'depends_on keys resolve to the posted job id');
my $again = &subs::intelligence_claim_slices_post($mp_id, $proposal,
	repo => $repo_ref, agent => 'model-test', generated_by => 'model:test');
is($again->{ok}, 1, 'accepting the same preview again succeeds');
is(scalar(@{ $again->{posted} }), 0, 'a second accept posts nothing');
is(scalar(@{ $again->{skipped} }), 2, 'a second accept skips both present slices');
my $no_parent = &subs::intelligence_claim_slices_post('999999', $proposal, repo => $repo_ref);
is($no_parent->{ok}, 0, 'accepting under a missing parent is refused');

# The proposal template renders the review controls.
my $proposal_tpl = read_file("$root/templates/apps/intelligence/claim_job_proposal.html.ep");
like($proposal_tpl, qr/claim_proposal_check/, 'the proposal template tick-boxes each slice');
like($proposal_tpl, qr/claim_proposal_accept/, 'the proposal template has an accept button');
like($proposal_tpl, qr/Add selected slices/, 'the accept button is named');
like($proposal_tpl, qr/claim_proposal_cancel/, 'the proposal template has a cancel button');

# The design doc keeps its Phase 6 completion status.
like($doc, qr/all six phases landed/, 'the design doc records all six phases landed');
like($doc, qr/### Phase 6 — Scheduling \(landed\)/, 'the design doc marks the scheduling phase landed');

# ---- the prompt builder ----------------------------------------------------
my $prompt_detail = {
	ok => 1, id => '00000123',
	ancestors => [ { id => '00000001', title => 'Roadmap root', status => 'open' } ],
	job => {
		id => '00000123', title => 'Slice 4 - Web engine', status => 'planning',
		body => 'Build the jawn-web engine.', acceptance => 'parity on all three machines',
		paths => [ 'engine/crates/jawn-web' ], verify => [ 'cargo test -p jawn-web', 'perl scripts/tests_for.pl --staged --run' ],
		source_ref => 'docs/x.md#slice-4', children => [],
	},
};
my $built = &subs::intelligence_claim_prompt('00000123', detail => $prompt_detail);
is($built->{ok}, 1, 'the prompt builder succeeds');
my $pt = $built->{prompt} // '';
like($pt, qr/Job: 00000123 - Slice 4 - Web engine/, 'the prompt names the job');
like($pt, qr/Roadmap path: Roadmap root/, 'the prompt carries the roadmap path');
like($pt, qr/Build the jawn-web engine\./, 'the prompt carries the goal');
like($pt, qr/parity on all three machines/, 'the prompt carries acceptance');
like($pt, qr/engine\/crates\/jawn-web/, 'the prompt carries the scope path');
like($pt, qr/cargo test -p jawn-web/, 'the prompt carries a verify command');
like($pt, qr/docs\/x\.md#slice-4/, 'the prompt carries the source ref');
like($pt, qr/Work in a worktree on a branch from origin\/working/, 'the prompt carries the worktree rule');
like($pt, qr/perl scripts\/land_enqueue\.pl --trunk working --wait/, 'the prompt carries the landing rule');
like($pt, qr/take with id 00000123/, 'the prompt names taking the job');
like($pt, qr/complete with id 00000123/, 'the prompt names completing the job');
my $built_again = &subs::intelligence_claim_prompt('00000123', detail => $prompt_detail);
is($built_again->{prompt}, $pt, 'the slice prompt is byte-identical on a second build for prompt caching');
unlike($pt, qr/Right now it is/, 'the slice prompt carries no changing clock line');
is(&subs::intelligence_claim_prompt('', detail => $prompt_detail)->{ok}, 0, 'the prompt builder refuses a missing id');

# ---- starting a coding thread (local, existing, errors, remote) -----------
($code, $out) = job_cmd('post', '--json', '--agent', 'thread-test',
	'--title', 'thread slice', '--task', 'roadmap-thread-slice',
	'--body', 'thread goal', '--acceptance', 'thread done',
	'--verify', 'perl t/1.t', '--paths', 'lib/Thread.pm');
my $th_job = $JSON->decode($out)->{job};
my $th_id = $th_job->{id};
my $th_detail = { ok => 1, id => $th_id, ancestors => [], job => {
	id => $th_id, title => 'thread slice', status => 'open', body => 'thread goal',
	acceptance => 'thread done', verify => [ 'perl t/1.t' ], paths => [ 'lib/Thread.pm' ], children => [],
} };
my (@enq, @notes);
my $started = &subs::intelligence_claim_thread_start($th_id,
	repo => $repo_ref, detail => $th_detail,
	host_resolve => sub { return ('local', undef); },
	signatorial => '',
	config_get => sub { return { model => 'test-model', thinking => 'on', thinking_level => 1, folder => '' } },
	enqueue => sub { my ($p, $c) = @_; push @enq, [ $p, $c ]; return 77 },
	registry_note => sub { my ($c, $p) = @_; push @notes, [ $c, $p ]; });
is($started->{ok}, 1, 'local thread start succeeds');
is($started->{conversation}, 'slice-' . $th_id, 'the conversation is named slice-<jobid>');
is($started->{host}, 'local', 'the thread runs locally');
is($started->{run}, 77, 'the enqueue result is returned');
is($started->{queued}, 1, 'the run is marked queued');
is(scalar(@enq), 1, 'the coding queue was called once');
is($enq[0][1], 'slice-' . $th_id, 'the enqueue used the slice conversation');
like($enq[0][0], qr/thread slice/, 'the enqueue used the built prompt');
like($enq[0][0], qr/thread goal/, 'the prompt carries the goal');
is(scalar(@notes), 1, 'the coding rail was noted once');
my $th_after = job_by_id($th_id);
is($th_after->{thread}, 'slice-' . $th_id, 'the job records its thread');
is($th_after->{host}, 'local', 'the job records the host');
is($th_after->{status}, 'planning', 'the job moves to planning');
is($th_after->{claimed_by}, &subs::_claim_thread_agent('slice-' . $th_id),
	'the started slice is owned by its coding thread agent');
like($th_after->{claimed_by}, qr/^coding-agent\//, 'not by the synthetic slice-thread label');
like($th_after->{prompt}, qr/thread slice/, 'the job stores the prompt');
my $existing = &subs::intelligence_claim_thread_start($th_id,
	repo => $repo_ref,
	detail => { ok => 1, id => $th_id, ancestors => [], job => { id => $th_id, title => 'thread slice', thread => 'slice-' . $th_id, host => 'local', status => 'planning' } },
	host_resolve => sub { return ('local', undef); },
	enqueue => sub { push @enq, [ 'again', 'again' ]; return 78 });
is($existing->{ok}, 1, 'an existing thread is returned');
is($existing->{existing}, 1, 'the answer marks it existing');
is($existing->{queued}, 0, 'an existing thread queues nothing');
is($existing->{conversation}, 'slice-' . $th_id, 'the existing conversation is named');
is(scalar(@enq), 1, 'no second run was queued');

# ---- linking a Prompt-to-Agent conversation to its slice on send -----------
($code, $out) = job_cmd('post', '--json', '--agent', 'prompt-test',
	'--title', 'prompt linked slice', '--task', 'roadmap-prompt-link', '--body', 'link goal');
my $lk_id = $JSON->decode($out)->{job}{id};
my $lk_detail = { ok => 1, id => $lk_id, ancestors => [], job => {
	id => $lk_id, title => 'prompt linked slice', status => 'open', body => 'link goal', children => [],
} };
my $lk = &subs::intelligence_claim_thread_link($lk_id, repo => $repo_ref, detail => $lk_detail,
	conversation => 'ide_agent_123', host => 'local', prompt => 'prompt from plugin');
is($lk->{ok}, 1, 'thread link succeeds');
is($lk->{linked}, 1, 'thread link marks the job linked');
is($lk->{conversation}, 'ide_agent_123', 'the linked conversation is returned');
my $lk_after = job_by_id($lk_id);
is($lk_after->{thread}, 'ide_agent_123', 'the job records the Prompt-to-Agent conversation');
is($lk_after->{host}, 'local', 'the job records the host');
is($lk_after->{status}, 'planning', 'the linked job moves to planning');
is($lk_after->{prompt}, 'prompt from plugin', 'the linked job stores the prompt');
is($lk_after->{claimed_by}, &subs::_claim_thread_agent('ide_agent_123'),
	'the linked Prompt to Agent slice is owned by its coding thread agent');
like($lk_after->{claimed_by}, qr/^coding-agent\//, 'not by the synthetic prompt-to-agent label');
my $lk_other = &subs::intelligence_claim_thread_link($lk_id, repo => $repo_ref,
	detail => { ok => 1, id => $lk_id, ancestors => [], job => {
		id => $lk_id, thread => 'ide_agent_123', host => 'local', status => 'planning',
	} }, conversation => 'ide_agent_999', host => 'local');
is($lk_other->{ok}, 1, 'a link to another conversation returns the existing thread');
is($lk_other->{existing}, 1, 'the existing thread is flagged');
is($lk_other->{linked}, 0, 'the different conversation is not linked');
is($lk_other->{conversation}, 'ide_agent_123', 'the existing conversation is returned');
is(job_by_id($lk_id)->{thread}, 'ide_agent_123', 'the existing thread is kept');
is(&subs::intelligence_claim_thread_link('', conversation => 'x')->{ok}, 0, 'thread link refuses a missing id');
is(&subs::intelligence_claim_thread_link($lk_id, repo => $repo_ref, conversation => '')->{ok}, 0, 'thread link refuses a missing conversation');

($code, $out) = job_cmd('post', '--json', '--agent', 'thread-test',
	'--title', 'no model slice', '--task', 'roadmap-no-model', '--body', 'x');
my $nm_id = $JSON->decode($out)->{job}{id};
my $no_model = &subs::intelligence_claim_thread_start($nm_id,
	repo => $repo_ref,
	detail => { ok => 1, id => $nm_id, ancestors => [], job => { id => $nm_id, title => 'no model slice', status => 'open' } },
	host_resolve => sub { return ('local', undef); },
	signatorial => '',
	config_get => sub { return { model => '' } },
	enqueue => sub { return 1 }, registry_note => sub {});
is($no_model->{ok}, 0, 'a missing coding model is refused');
like($no_model->{error}, qr/No Coding model is set/, 'the missing model error is named');

my $bad_host = &subs::intelligence_claim_thread_start($nm_id,
	repo => $repo_ref,
	detail => { ok => 1, id => $nm_id, ancestors => [], job => { id => $nm_id, title => 'no model slice', status => 'open' } },
	host_resolve => sub { return ('local', undef, 'unknown agent host: nope'); });
is($bad_host->{ok}, 0, 'an unknown host is refused');
like($bad_host->{error}, qr/unknown agent host/, 'the unknown host error is named');

my (@fwd, @host_sets, @run_sets, @remote_notes);
my $remote_detail = { ok => 1, id => $nm_id, ancestors => [], job => { id => $nm_id, title => 'remote slice', status => 'open', body => 'remote goal', children => [] } };
my $remote = &subs::intelligence_claim_thread_start($nm_id,
	repo => $repo_ref, detail => $remote_detail,
	host_resolve => sub { return ('dev', { manager => 'https://dev.invalid' }, undef); },
	config_get => sub { return { model => 'test-model', thinking => 'on', thinking_level => 1, folder => '' } },
	host_forward => sub { my ($h, $m, $p, $params) = @_; push @fwd, [ $h, $m, $p, $params ]; return { ok => 1, run => 55 } },
	host_set => sub { push @host_sets, [ @_ ]; },
	run_set => sub { push @run_sets, [ @_ ]; },
	enqueue => sub { push @enq, [ 'remote', 'remote' ]; return 99 },
	registry_note => sub { my ($c, $p) = @_; push @remote_notes, [ $c, $p ]; });
is($remote->{ok}, 1, 'remote thread start succeeds');
is($remote->{host}, 'dev', 'the remote host is returned');
is($remote->{run}, 55, 'the peer run id is returned');
is(scalar(@fwd), 1, 'the peer heal route is forwarded once');
is($fwd[0][0], 'dev', 'the forward names the peer');
is($fwd[0][2], '/manager/agent/host/heal', 'the forward uses the heal route');
is($fwd[0][3]{conversation}, 'slice-' . $nm_id, 'the forward carries the slice conversation');
is(scalar(@host_sets), 1, 'the conversation host is stored');
is($host_sets[0][1], 'dev', 'the stored host is the peer');
is(scalar(@run_sets), 1, 'the run host is stored');
is($run_sets[0][0], 55, 'the stored run is the peer run');
is(scalar(@enq), 1, 'no local run was queued for the remote thread');
is(scalar(@remote_notes), 1, 'the rail was noted for the remote thread');
my $rm_after = job_by_id($nm_id);
is($rm_after->{thread}, 'slice-' . $nm_id, 'the remote job records its thread');
is($rm_after->{host}, 'dev', 'the remote job records the peer host');
is($rm_after->{status}, 'planning', 'the remote job moves to planning');

# An edited prompt is stored and queued instead of the built one.
($code, $out) = job_cmd('post', '--json', '--agent', 'thread-test',
	'--title', 'edited prompt slice', '--task', 'roadmap-edited-prompt', '--body', 'x');
my $ep_id = $JSON->decode($out)->{job}{id};
my @ep_enq;
my $edited = &subs::intelligence_claim_thread_start($ep_id,
	repo => $repo_ref,
	detail => { ok => 1, id => $ep_id, ancestors => [], job => { id => $ep_id, title => 'edited prompt slice', status => 'open', children => [] } },
	prompt => "edited prompt text\n",
	host_resolve => sub { return ('local', undef); },
	signatorial => '',
	config_get => sub { return { model => 'test-model' } },
	enqueue => sub { my ($p, $c) = @_; push @ep_enq, [ $p, $c ]; return 88 },
	registry_note => sub {});
is($edited->{ok}, 1, 'starting with an edited prompt succeeds');
is($ep_enq[0][0], 'edited prompt text', 'the edited prompt is queued verbatim');
is(job_by_id($ep_id)->{prompt}, 'edited prompt text', 'the edited prompt is stored on the job');
is(&subs::intelligence_claim_thread_start('', detail => $remote_detail)->{ok}, 0, 'thread start refuses a missing id');

# ---- starting a ready slice as a team worker --------------------------------
my ($team, $team_err) = &subs::agent_team_create($repo_ref->{common},
	leader => 'lead-team', root_job => '00000035', agent => 'lead-team');
my $tid_team = $team && $team->{id} ? $team->{id} : '';
ok(length $tid_team, 'team fixture created') or diag("team err: " . ($team_err // ''));

($code, $out) = job_cmd('post', '--json', '--agent', 'thread-test',
	'--title', 'team worker slice', '--task', 'roadmap-team-worker',
	'--body', 'team goal', '--paths', 'lib/TeamWorker.pm');
my $tw_id = $JSON->decode($out)->{job}{id};
my $tw_detail = { ok => 1, id => $tw_id, ancestors => [], job => {
	id => $tw_id, title => 'team worker slice', status => 'open', body => 'team goal',
	paths => [ 'lib/TeamWorker.pm' ], children => [],
} };
my @tw_enq;
{
	&subs::preload('coding_privacy_scope');
	&subs::preload('coding_claim_agent');
	no warnings 'redefine';
	local *subs::coding_privacy_scope = sub { my ($conv) = @_; return 'scope-' . $conv; };
	local *subs::coding_claim_agent = sub { my ($scope) = @_; return "coding-agent/$scope"; };
	my $tw_start = &subs::intelligence_claim_thread_start($tw_id,
		repo => $repo_ref, detail => $tw_detail, team => $tid_team,
		host_resolve => sub { return ('local', undef); },
		signatorial => '', config_get => sub { return { model => 'm' } },
		enqueue => sub { my ($p, $c) = @_; push @tw_enq, [ $p, $c ]; return 401 },
		registry_note => sub {});
	my $worker = 'coding-agent/scope-slice-' . $tw_id;
	is($tw_start->{ok}, 1, 'a team slice thread starts');
	is($tw_start->{conversation}, 'slice-' . $tw_id, 'the team slice conversation is named');
	my $join = $tw_start->{team} || {};
	is($join->{ok}, 1, 'the started slice joins the team');
	is($join->{agent}, $worker, 'the slice worker is the Coding thread identity');
	is($join->{added}, 1, 'the slice worker is newly added');
	my ($tr) = &subs::agent_team_load($repo_ref->{common}, $tid_team);
	ok(ref $tr eq 'HASH' && $tr->{members}{$worker}, 'the roster holds the slice worker');
	is($tr->{members}{$worker}{thread}, 'slice-' . $tw_id, 'the roster links the slice thread');
	is($tr->{members}{$worker}{role}, 'worker', 'the slice worker is rostered as a worker');
	is($tr->{members}{$worker}{host}, 'local', 'the roster links the slice host');
	my ($lead_msgs) = &subs::agent_team_receive($repo_ref->{common}, $tid_team, 'lead-team');
	my ($note) = grep { ($_->{type} // '') eq 'join' } @{ $lead_msgs || [] };
	ok($note, 'the leader got the join note for the slice thread');
	is($note->{priority}, 'high', 'the slice join note is high priority');
	is_deeply($note->{to_agents}, ['lead-team'], 'the slice join note resolves to the leader');
	like($note->{text}, qr/worker \Q$worker\E joined/, 'the note names the slice worker');
	like($note->{text}, qr/for slice job \Q$tw_id\E/, 'the note names the slice job');
	like($note->{text}, qr/team:\Q$tid_team\E\/\Q$worker\E/, 'the note gives the assign address');

	# Re-opening the existing thread keeps its member and sends no second note.
	my $tw_existing = &subs::intelligence_claim_thread_start($tw_id,
		repo => $repo_ref, team => $tid_team,
		detail => { ok => 1, id => $tw_id, ancestors => [], job => {
			id => $tw_id, title => 'team worker slice', thread => 'slice-' . $tw_id,
			host => 'local', status => 'planning' } });
	is($tw_existing->{ok}, 1, 'the existing team thread opens');
	is($tw_existing->{existing}, 1, 'the answer marks it existing');
	my $ejoin = $tw_existing->{team} || {};
	is($ejoin->{agent}, $worker, 'the existing thread reports its worker');
	is($ejoin->{already}, 1, 'the existing member is not added twice');
	my ($lead_msgs2) = &subs::agent_team_receive($repo_ref->{common}, $tid_team, 'lead-team');
	is(scalar(grep { ($_->{type} // '') eq 'join' } @{ $lead_msgs2 || [] }), 1,
		'no second join note on the existing thread');

	# An unknown team still starts the thread and warns instead of failing it.
	my ($mcode, $mout) = job_cmd('post', '--json', '--agent', 'thread-test',
		'--title', 'team missing slice', '--task', 'roadmap-team-missing', '--body', 'x');
	my $tm_id = $JSON->decode($mout)->{job}{id};
	my $tm_start = &subs::intelligence_claim_thread_start($tm_id,
		repo => $repo_ref, team => '00009999',
		detail => { ok => 1, id => $tm_id, ancestors => [], job => { id => $tm_id, title => 'team missing slice', status => 'open', children => [] } },
		host_resolve => sub { return ('local', undef); },
		signatorial => '', config_get => sub { return { model => 'm' } },
		enqueue => sub { return 402 }, registry_note => sub {});
	is($tm_start->{ok}, 1, 'a missing team does not stop the thread start');
	is(($tm_start->{team} || {})->{ok}, 0, 'the missing team is reported');
	like($tm_start->{warning} // '', qr/team:/, 'the answer carries a team warning');
}

# ---- scheduling: gate, ready list, blocked start and batch start ----------
($code, $out) = job_cmd('post', '--json', '--agent', 'sched-test',
	'--title', 'sched root', '--task', 'roadmap-sched-root');
my $sroot = $JSON->decode($out)->{job};
my $srid = $sroot->{id};
($code, $out) = job_cmd('post', '--json', '--agent', 'sched-test', '--title', 'sched A',
	'--parent', $srid, '--order', '0', '--paths', 'lib/SchedA.pm', '--task', 'roadmap-sched-root-a');
my $sa = $JSON->decode($out)->{job};
($code, $out) = job_cmd('post', '--json', '--agent', 'sched-test', '--title', 'sched B',
	'--parent', $srid, '--order', '1', '--paths', 'lib/SchedB.pm',
	'--depends-on', $sa->{id}, '--task', 'roadmap-sched-root-b');
my $sb = $JSON->decode($out)->{job};
($code, $out) = job_cmd('post', '--json', '--agent', 'sched-test', '--title', 'sched C',
	'--parent', $srid, '--order', '2', '--paths', 'lib/SchedA.pm', '--task', 'roadmap-sched-root-c');
my $sc = $JSON->decode($out)->{job};
my $sched_parent_detail = { ok => 1, id => $srid, ancestors => [], job => {
	id => $srid, title => 'sched root', status => 'open', children => [
		{ id => $sa->{id}, title => 'sched A', status => 'open', body => 'A goal', acceptance => 'A done', paths => [ 'lib/SchedA.pm' ], children => [] },
		{ id => $sb->{id}, title => 'sched B', status => 'open', body => 'B goal', acceptance => 'B done', paths => [ 'lib/SchedB.pm' ], depends_on => [ $sa->{id} ], children => [] },
		{ id => $sc->{id}, title => 'sched C', status => 'open', body => 'C goal', acceptance => 'C done', paths => [ 'lib/SchedA.pm' ], children => [] },
	],
} };
my $ready = &subs::intelligence_claim_ready_slices($srid, repo => $repo_ref, detail => $sched_parent_detail);
is($ready->{ok}, 1, 'the ready list succeeds');
my %ready_id = map { ($_->{id} // '') => 1 } @{ $ready->{ready} };
ok($ready_id{$sa->{id}}, 'A is listed ready');
ok(!$ready_id{$sb->{id}}, 'B is not ready while its dependency is open');
ok($ready_id{$sc->{id}}, 'C is ready while A is still open');
my ($blocked_b) = grep { ($_->{id} // '') eq $sb->{id} } @{ $ready->{blocked} };
is($blocked_b->{blockers}[0]{kind}, 'dependency', 'the ready list names B dependency blocker');
my $prompt_a = (grep { ($_->{id} // '') eq $sa->{id} } @{ $ready->{ready} })[0]{prompt} // '';
like($prompt_a, qr/sched A/, 'a ready slice carries its reviewable prompt');

my $gate_b = &subs::intelligence_claim_slice_gate($sb->{id}, repo => $repo_ref);
is($gate_b->{ok}, 1, 'the slice gate answers');
is($gate_b->{ready}, 0, 'B is blocked by its dependency');
is($gate_b->{blockers}[0]{kind}, 'dependency', 'the gate names the dependency');
my @sched_enq;
my $blocked_start = &subs::intelligence_claim_thread_start($sb->{id},
	repo => $repo_ref, detail => { ok => 1, id => $sb->{id}, ancestors => [], job => $sb },
	host_resolve => sub { return ('local', undef); },
	signatorial => '', config_get => sub { return { model => 'm' } },
	enqueue => sub { my ($p, $c) = @_; push @sched_enq, [ $p, $c ]; return 1 },
	registry_note => sub {});
is($blocked_start->{ok}, 0, 'starting a blocked slice is refused');
like($blocked_start->{error}, qr/Not ready/, 'the refusal says not ready');
like($blocked_start->{error}, qr/waiting on/, 'the refusal names the dependency');
is(scalar(@sched_enq), 0, 'no run was queued for the blocked slice');

($code, $out) = job_cmd('take', '--id', $sa->{id}, '--status', 'planning', '--agent', 'sched-test', '--json');
is($code, 0, 'A starts planning');
my $gate_c = &subs::intelligence_claim_slice_gate($sc->{id}, repo => $repo_ref);
is($gate_c->{ready}, 0, 'C is blocked by the active path overlap');
is($gate_c->{blockers}[0]{kind}, 'path', 'the gate names the path overlap');
is_deeply($gate_c->{blockers}[0]{paths}, [ 'lib/SchedA.pm' ], 'the overlapping path is named');
my $ready2 = &subs::intelligence_claim_ready_slices($srid, repo => $repo_ref, detail => $sched_parent_detail);
is(scalar(@{ $ready2->{ready} }), 0, 'no slice is ready while A is planning');
my ($blocked_c) = grep { ($_->{id} // '') eq $sc->{id} } @{ $ready2->{blocked} };
is($blocked_c->{blockers}[0]{kind}, 'path', 'the ready list names C path blocker');

($code, $out) = job_cmd('complete', '--id', $sa->{id}, '--agent', 'sched-test', '--json');
is($code, 0, 'A completes');
my $ready3 = &subs::intelligence_claim_ready_slices($srid, repo => $repo_ref, detail => $sched_parent_detail);
my %ready3_id = map { ($_->{id} // '') => 1 } @{ $ready3->{ready} };
ok($ready3_id{$sb->{id}}, 'B is ready after A is done');
ok($ready3_id{$sc->{id}}, 'C is ready after A is done');

my @batch_enq;
my $batch = &subs::intelligence_claim_ready_start($srid,
	[ { id => $sb->{id}, prompt => 'edited B prompt' }, { id => $sc->{id} } ],
	repo => $repo_ref, detail => $sched_parent_detail,
	host_resolve => sub { return ('local', undef); },
	signatorial => '', config_get => sub { return { model => 'm' } },
	enqueue => sub { my ($p, $c) = @_; push @batch_enq, [ $p, $c ]; return 100 + scalar(@batch_enq) },
	registry_note => sub {});
is($batch->{ok}, 1, 'starting selected ready slices succeeds');
is(scalar(@{ $batch->{started} }), 2, 'both selected slices started');
is(scalar(@{ $batch->{failed} }), 0, 'no ready slice failed');
is(scalar(@batch_enq), 2, 'two coding runs were queued');
is($batch_enq[0][0], 'edited B prompt', 'the reviewed B prompt is queued verbatim');
like($batch_enq[1][0], qr/sched C/, 'the default C prompt is built and queued');
my $b_after = job_by_id($sb->{id});
my $c_after = job_by_id($sc->{id});
is($b_after->{thread}, 'slice-' . $sb->{id}, 'B is linked to its thread');
is($b_after->{status}, 'planning', 'B moves to planning');
is($b_after->{prompt}, 'edited B prompt', 'B stores the reviewed prompt');
is($c_after->{thread}, 'slice-' . $sc->{id}, 'C is linked to its thread');
is($c_after->{status}, 'planning', 'C moves to planning');

my $not_child = &subs::intelligence_claim_ready_start($srid, [ { id => $srid } ],
	repo => $repo_ref, detail => $sched_parent_detail);
is($not_child->{ok}, 0, 'a non-child slice is refused in a batch');
like($not_child->{failed}[0]{error}, qr/not a child/, 'the batch failure names the non-child');
is(&subs::intelligence_claim_ready_start($srid, [], repo => $repo_ref)->{ok}, 0, 'an empty batch is refused');

# Two ready siblings with the same path cannot both start in one batch.
my $both_detail = { ok => 1, id => $srid, ancestors => [], job => {
	id => $srid, title => 'sched root', status => 'open', children => [
		{ id => $sb->{id}, title => 'sched B', status => 'open', body => 'B', children => [] },
		{ id => $sc->{id}, title => 'sched C', status => 'open', body => 'C', children => [] },
	],
} };
# B and C already have threads; a fresh pair exercises the same-batch overlap.
($code, $out) = job_cmd('post', '--json', '--agent', 'sched-test', '--title', 'sched D',
	'--parent', $srid, '--paths', 'lib/Same.pm', '--task', 'roadmap-sched-root-d');
my $sd = $JSON->decode($out)->{job};
($code, $out) = job_cmd('post', '--json', '--agent', 'sched-test', '--title', 'sched E',
	'--parent', $srid, '--paths', 'lib/Same.pm', '--task', 'roadmap-sched-root-e');
my $se = $JSON->decode($out)->{job};
my $pair_detail = { ok => 1, id => $srid, ancestors => [], job => {
	id => $srid, title => 'sched root', status => 'open', children => [
		{ id => $sd->{id}, title => 'sched D', status => 'open', body => 'D', paths => [ 'lib/Same.pm' ], children => [] },
		{ id => $se->{id}, title => 'sched E', status => 'open', body => 'E', paths => [ 'lib/Same.pm' ], children => [] },
	],
} };
my @pair_enq;
my $pair;
{
	no warnings 'redefine';
	local *subs::coding_privacy_scope = sub { my ($conv) = @_; return 'scope-' . $conv; };
	local *subs::coding_claim_agent = sub { my ($scope) = @_; return "coding-agent/$scope"; };
	$pair = &subs::intelligence_claim_ready_start($srid, [ { id => $sd->{id} }, { id => $se->{id} } ],
		repo => $repo_ref, detail => $pair_detail, team => $tid_team,
		host_resolve => sub { return ('local', undef); }, signatorial => '',
		config_get => sub { return { model => 'm' } },
		enqueue => sub { my ($p, $c) = @_; push @pair_enq, [ $p, $c ]; return 200 + scalar(@pair_enq) },
		registry_note => sub {});
}
is($pair->{ok}, 0, 'a same-batch path overlap makes the batch partial');
is(scalar(@{ $pair->{started} }), 1, 'only the first overlapping slice starts');
is(scalar(@{ $pair->{failed} }), 1, 'the second overlapping slice fails');
like($pair->{failed}[0]{error}, qr/path overlap/, 'the second slice names the path overlap');
is(scalar(@pair_enq), 1, 'only one run was queued for the overlapping pair');
my $pair_team = $pair->{started}[0]{team} || {};
is($pair_team->{ok}, 1, 'a batch-started slice joins the team');
is($pair_team->{agent}, 'coding-agent/scope-slice-' . $sd->{id}, 'the batch slice worker is the Coding thread identity');
is($pair_team->{added}, 1, 'the batch slice worker is newly added');
my ($pmsgs) = &subs::agent_team_receive($repo_ref->{common}, $tid_team, 'lead-team');
ok(scalar(grep { ($_->{type} // '') eq 'join' && ($_->{text} // '') =~ /\Q$sd->{id}\E/ } @{ $pmsgs || [] }),
	'the leader was notified of the batch slice worker');

done_testing;
