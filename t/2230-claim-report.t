#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Intelligence.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm templates/apps/intelligence/claim_board.html.ep templates/apps/intelligence/claim_progress_node.html.ep templates/ide.html.ep public/js/manager/ide_agent.js perl/help/topics_apps.pl docs/roadmap-slices.md
# covers:    the IDE Claims report overlay: posting a bug or feature as an
#            ordinary job with its type and priority labels, optionally queueing
#            it on a team, validation and duplicate refusal, and the Progress
#            priority filter wiring in the template, JS, route and domain.
#
# suite: fresh-perl

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
delete $ENV{'JAWNOS_AGENT'};
require "$root/lib/JawnOS/Domain/Loader.pm";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";
require "$root/lib/JawnOS/Domain/Intelligence.pm";

my $JSON = JSON::PP->new->utf8;
sub slurp {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}
sub read_json {
	my ($path) = @_;
	my $data = eval { $JSON->decode(slurp($path)) };
	return ref $data eq 'HASH' ? $data : {};
}
sub job_count {
	my ($dir) = @_;
	opendir(my $dh, $dir) or return 0;
	my @names = grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	return scalar @names;
}

my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
plan skip_all => 'git is required' unless length $git;

my $tmp = tempdir(CLEANUP => 1);
my $repo_root = "$tmp/repo";
make_path("$repo_root/scripts");
{
	local %ENV = %ENV;
	delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	system($git, 'init', '-q', $repo_root) == 0 or die 'git init failed';
}
copy("$root/scripts/agent_jobs.pl", "$repo_root/scripts/agent_jobs.pl")
	or die "copy agent_jobs.pl: $!";
chmod 0755, "$repo_root/scripts/agent_jobs.pl";
my $common = "$repo_root/.git";
my $jobs_dir = "$common/agent-claims/jobs";
make_path($jobs_dir);
my $repo = { root => $repo_root, common => $common, dir => "$common/agent-claims" };

my ($team, $terr) = subs::agent_team_create($common, id => 'web', leader => 'lead-report', task => 'reports');
ok(ref $team eq 'HASH', 'a team exists for the report team picker') or diag($terr // '');

# ---- a bug report becomes an ordinary labelled job --------------------------
my $bug = subs::intelligence_claim_job_report(
	type => 'bug', title => 'Camera shutter sticks', body => 'The preview stays open.',
	priority => 'high', repo => $repo,
);
ok(ref $bug eq 'HASH' && $bug->{ok}, 'a bug report posts a job') or diag($bug->{error} // '');
like($bug->{id} // '', qr/^\d{8}$/, 'the report returns the new job id');
is($bug->{type}, 'bug', 'the report keeps its type');
is($bug->{priority}, 'high', 'the report keeps its priority');
is_deeply([ sort @{ $bug->{labels} || [] } ], ['bug', 'priority-high'], 'the job carries the bug and priority-high labels');
my $j1 = read_json("$jobs_dir/$bug->{id}.json");
is($j1->{title}, 'Camera shutter sticks', 'the job stores the title');
is($j1->{body}, 'The preview stays open.', 'the job stores the details');
is($j1->{created_by}, 'owner', 'the report is created by the owner');
ok((grep { lc($_) eq 'bug' } @{ $j1->{labels} || [] }), 'the job file carries the bug label');

# ---- a feature report with a team is queued on that team --------------------
my $feat = subs::intelligence_claim_job_report(
	type => 'feature', title => 'Add a dark mode toggle', body => 'A night reading theme.',
	priority => 'critical', team => 'web', repo => $repo,
);
ok(ref $feat eq 'HASH' && $feat->{ok}, 'a feature report posts a job') or diag($feat->{error} // '');
is($feat->{type}, 'feature', 'the feature report keeps its type');
is($feat->{priority}, 'critical', 'the feature report keeps its priority');
is($feat->{team}, 'web', 'the report names the chosen team');
ok(!$feat->{team_error}, 'queueing the report on the team succeeded');
ok($feat->{queued}, 'the report is marked queued');
is_deeply([ sort @{ $feat->{labels} || [] } ], ['feature', 'priority-critical'], 'the feature job carries the feature and priority-critical labels');
my ($qlist) = subs::agent_team_queue_list($common, 'web');
is_deeply([ map { $_->{job} } @{ $qlist || [] } ], [ $feat->{id} ], 'the team queue names the new job');

# ---- validation -------------------------------------------------------------
my $bad_type = subs::intelligence_claim_job_report(type => 'question', title => 'Something', repo => $repo);
is($bad_type->{ok}, 0, 'an unknown type is refused');
like($bad_type->{error} // '', qr/bug or feature/i, 'the type refusal says what is allowed');
my $no_title = subs::intelligence_claim_job_report(type => 'bug', title => '  ', repo => $repo);
is($no_title->{ok}, 0, 'an empty title is refused');
like($no_title->{error} // '', qr/title/i, 'the title refusal names the title');
my $bad_prio = subs::intelligence_claim_job_report(type => 'bug', title => 'Priority check', priority => 'urgent', repo => $repo);
is($bad_prio->{ok}, 0, 'an unknown priority is refused');
like($bad_prio->{error} // '', qr/priority/i, 'the priority refusal names the priority');
my $before_bad_team = job_count($jobs_dir);
my $bad_team = subs::intelligence_claim_job_report(type => 'bug', title => 'Bad team report', team => 'no-such-team', repo => $repo);
is($bad_team->{ok}, 0, 'an unknown team is refused before posting');
like($bad_team->{error} // '', qr/no team/i, 'the team refusal names the team');
is(job_count($jobs_dir), $before_bad_team, 'a refused team posts no job');

# ---- priority medium aliases to normal --------------------------------------
my $med = subs::intelligence_claim_job_report(type => 'feature', title => 'Small tweak', priority => 'medium', repo => $repo);
ok(ref $med eq 'HASH' && $med->{ok}, 'a medium priority is accepted') or diag($med->{error} // '');
is($med->{priority}, 'normal', 'medium is stored as normal');

# ---- duplicate title refusal -------------------------------------------------
my $dup = subs::intelligence_claim_job_report(type => 'bug', title => 'Camera shutter sticks', repo => $repo);
is($dup->{ok}, 0, 'a duplicate report title is refused');
like($dup->{error} // '', qr/duplicate/i, 'the duplicate refusal says why');

# ---- route, domain, loader and UI wiring -------------------------------------
my $routes = slurp("$root/lib/JawnOS/Routes/manager_intelligence.pm");
like($routes, qr/\[92041, 'post', '\/manager\/intelligence\/claims\/report', 'action_92041'\]/, 'the report route is registered');
my $ctrl = slurp("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($ctrl, qr/sub action_92041\b/, 'the report action exists');
like($ctrl, qr/intelligence_claim_job_report/, 'the report action calls the domain');
my $loader = slurp("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/\bintelligence_claim_job_report\b/, 'the loader maps the report domain sub');
my $domain = slurp("$root/lib/JawnOS/Domain/Intelligence.pm");
like($domain, qr/sub intelligence_claim_job_report\b/, 'the domain defines the report sub');
like($domain, qr/priority-\$priority/, 'the report adds a priority label');

my $board = slurp("$root/templates/apps/intelligence/claim_board.html.ep");
like($board, qr/ide_claim_report_btn/, 'the pill row carries the Report button');
like($board, qr/data-claim-report="open"/, 'the Report button opens the overlay');
like($board, qr/data-panel-filter-priority="all" data-panel-filter-for="progress"/, 'the Progress panel has a Priority filter row');
like($board, qr/data-panel-filter-priority="<%= \$pl->\{'key'\} %>"/, 'the Priority filter has a chip per level');
like($board, qr/data-priority-level=/, 'progress rows carry a priority level for the filter');
like($board, qr/claim_priority_chip/, 'progress rows show a priority chip');
my $node = slurp("$root/templates/apps/intelligence/claim_progress_node.html.ep");
like($node, qr/data-priority-level=/, 'slice rows carry a priority level for the filter');
like($node, qr/claim_priority_chip/, 'slice rows show a priority chip');
my $ide = slurp("$root/templates/ide.html.ep");
like($ide, qr/id="ide_claim_report"/, 'the report overlay lives beside the board');
like($ide, qr/name="priority"/, 'the overlay has a priority field');
like($ide, qr/name="team"/, 'the overlay has a team field');
like($ide, qr/#ide_claim_report\[hidden\]/, 'the report overlay is styled');
my $js = slurp("$root/public/js/manager/ide_agent.js");
like($js, qr/function ideClaimReportOpen\b/, 'the overlay has an open function');
like($js, qr/function ideClaimReportSubmit\b/, 'the overlay has a submit function');
like($js, qr{/manager/intelligence/claims/report}, 'the overlay posts the report route');
like($js, qr/ide_claim_report_btn/, 'the Report button click is bound by delegation');
like($js, qr/claim_audit_chip\[data-panel-filter-priority\]/, 'the Priority filter clicks are bound');
like($js, qr/data-priority-level/, 'the panel matcher reads the priority level');
like($js, qr/data-panel-filter-priority/, 'the panel filter paints the priority chips');
my $help = slurp("$root/perl/help/topics_apps.pl");
like($help, qr/'Report'/, 'the help controls list the Report button');
like($help, qr/'Report a bug or request a feature'/, 'the help controls name the report overlay');
like($help, qr/'Filter by priority'/, 'the help controls name the Priority filter');
like($help, qr/'Critical'/, 'the help controls list the Critical priority');
my $docs = slurp("$root/docs/roadmap-slices.md");
like($docs, qr/claims\/report/, 'the roadmap doc names the report route');
like($docs, qr/priority-<key>/, 'the roadmap doc names the priority labels');
like($docs, qr/Priority filter/i, 'the roadmap doc describes the Priority filter');

done_testing();
