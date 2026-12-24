#!/usr/bin/perl
# tests-for: templates/apps/intelligence/claim_job.html.ep templates/apps/intelligence/claim_job_node.html.ep docs/roadmap-slices.md
# covers:    the Roadmap slice detail reader and its templates: the domain rejects a bad id,
#            the detail partial shows acceptance/verify/tree, the node partial recurses,
#            and the design doc keeps its status and phase plan.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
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
like($doc, qr/Phases 1–2 landed/, 'the design doc records the landed phases');
like($doc, qr/### Phase 3/, 'the design doc keeps the doc slicer phase');
like($doc, qr/### Phase 4/, 'the design doc keeps the model decomposition phase');
like($doc, qr/### Phase 5/, 'the design doc keeps the prompt/thread phase');
like($doc, qr/### Phase 6/, 'the design doc keeps the scheduling phase');
like($doc, qr/00000005/, 'the design doc names the first roadmap example');

done_testing;
