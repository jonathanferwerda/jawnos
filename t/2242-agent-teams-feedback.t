#!/usr/bin/perl
# suite: fresh-perl
# tests-for: lib/JawnOS/Domain/AgentTeamsFeedback.pm lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/AgentTeamsClose.pm lib/JawnOS/Domain/AgentTeamsPrune.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Intelligence.pm scripts/agent_teams.pl scripts/agent_write_mcp.pl lib/JawnOS/Manager/Part29.pm perl/gb/03_engines_and_tools.pl templates/apps/intelligence/claim_board.html.ep templates/ide.html.ep perl/help/topics_apps.pl docs/agent-teams.md docs/AGENTS-concurrency.md docs/agent-write-mcp.md
# covers:    Team-system feedback (board job 00000477, docs/agent-teams.md):
#            the durable recommendation store, CLI feedback add/list/prune, the
#            join and close nudge, the Coding/MCP/board wiring pins, and the
#            Teams pill list. Runs in a clean interpreter (same reason as
#            t/2124-agent-teams-wake.t).

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/AgentTeamsFeedback.pm";
require "$root/lib/JawnOS/Domain/AgentTeamsClose.pm";
require "$root/lib/JawnOS/Domain/AgentTeamsPrune.pm";

my $JSON = JSON::PP->new->utf8->canonical;

# ---- domain: add, duplicate, refusals ---------------------------------------
my $common = tempdir(CLEANUP => 1);
my ($team, $terr) = subs::agent_team_create($common, id => 'web', leader => 'lead-1', root_job => '00000035');
ok(ref $team eq 'HASH' && !$terr, 'team web created') or diag($terr // '');
subs::agent_team_add_member($common, 'web', 'worker-1', role => 'worker');
subs::agent_team_add_member($common, 'web', 'worker-2', role => 'worker');

my ($f1, $e1) = subs::agent_team_feedback_add($common, from => 'worker-1', team => 'web',
	text => 'The lease default is too short; consider ten minutes.', kind => 'bug');
ok(ref $f1 eq 'HASH' && !$e1, 'feedback added') or diag($e1 // '');
is($f1->{'id'}, '00000001', 'first feedback id is padded 00000001');
is($f1->{'team'}, 'web', 'feedback records the team');
is($f1->{'from'}, 'worker-1', 'feedback records the author');
is($f1->{'role'}, 'worker', 'feedback records the roster role');
is($f1->{'root_job'}, '00000035', 'feedback carries the team root job');
is($f1->{'kind'}, 'bug', 'feedback records the kind');
like($f1->{'text'}, qr/lease default is too short/, 'feedback records the text');
ok($f1->{'created_at'} > 0, 'feedback carries created_at');
ok(-f "$common/agent-claims/team-feedback/00000001.json", 'feedback persisted on the shared board');

my ($f2, $e2) = subs::agent_team_feedback_add($common, from => 'lead-1',
	text => 'Add a roster search command.', kind => 'idea');
ok(ref $f2 eq 'HASH' && !$e2, 'teamless feedback added') or diag($e2 // '');
is($f2->{'kind'}, 'suggestion', 'idea maps to suggestion');
ok(!exists $f2->{'team'}, 'team feedback can omit the team');
is($f2->{'id'}, '00000002', 'feedback ids increment');

my ($dup, $edup) = subs::agent_team_feedback_add($common, from => 'worker-1', team => 'web',
	text => 'The lease default is too short; consider ten minutes.', kind => 'bug');
ok(ref $dup eq 'HASH' && !$edup, 'duplicate feedback call succeeds') or diag($edup // '');
is($dup->{'id'}, '00000001', 'duplicate returns the stored record id');
ok($dup->{'duplicate'}, 'duplicate is flagged');
my @fb_files = glob("$common/agent-claims/team-feedback/*.json");
is(scalar @fb_files, 2, 'duplicate wrote no second record');

my ($bad, $berr) = subs::agent_team_feedback_add($common, from => 'worker-1', text => '');
ok(!$bad && $berr =~ /text required/, 'empty feedback text is refused');
($bad, $berr) = subs::agent_team_feedback_add($common, from => '', text => 'x');
ok(!$bad && $berr =~ /from required/, 'feedback without an author is refused');
($bad, $berr) = subs::agent_team_feedback_add($common, from => 'worker-1', team => 'no-such-team', text => 'x');
ok(!$bad && $berr =~ /no team/, 'feedback for an unknown team is refused');
($bad, $berr) = subs::agent_team_feedback_add($common, from => 'worker-1', text => 'x', kind => 'rant');
ok(!$bad && $berr =~ /unknown feedback kind/, 'an unknown feedback kind is refused');
($bad, $berr) = subs::agent_team_feedback_add($common, from => 'worker-1', text => 'x' x 4001);
ok(!$bad && $berr =~ /too long/, 'over-long feedback text is refused');

# ---- domain: listing and filters ---------------------------------------------
my ($rows, $lerr) = subs::agent_team_feedback_list($common);
ok(ref $rows eq 'ARRAY' && !$lerr, 'feedback list ok') or diag($lerr // '');
is(scalar @$rows, 2, 'both feedback records listed');
is($rows->[0]{'id'}, '00000002', 'newest feedback comes first');
($rows, $lerr) = subs::agent_team_feedback_list($common, team => 'web');
is(scalar @$rows, 1, 'list filters by team');
is($rows->[0]{'id'}, '00000001', 'team filter returns its record');
($rows, $lerr) = subs::agent_team_feedback_list($common, from => 'lead-1');
is(scalar @$rows, 1, 'list filters by author');
is($rows->[0]{'id'}, '00000002', 'author filter returns their record');
($rows, $lerr) = subs::agent_team_feedback_list($common, kind => 'bug');
is(scalar @$rows, 1, 'list filters by kind');
($rows, $lerr) = subs::agent_team_feedback_list($common, limit => 1);
is(scalar @$rows, 1, 'limit caps the list');
($rows, $lerr) = subs::agent_team_feedback_list($common, kind => 'nonsense');
ok($lerr =~ /unknown feedback kind/, 'list refuses an unknown kind');

# ---- nudges: join and close notes remind members to leave feedback ----------
my ($join, $jerr) = subs::agent_team_join($common, 'web', 'worker-3');
ok(!$jerr && ref $join eq 'HASH', 'worker-3 joined') or diag($jerr // '');
ok($join->{'notified'}, 'join note sent to the leader');
like($join->{'notified'}{'text'}, qr/feedback add --id web/, 'join note nudges team-system feedback');

my ($t3) = subs::agent_team_create($common, id => 'closenudge', leader => 'lead-n');
ok($t3, 'team closenudge created');
subs::agent_team_add_member($common, 'closenudge', 'worker-n', role => 'worker');
my ($cres, $cerr) = subs::agent_team_close($common, 'closenudge', from => 'lead-n', text => 'done for the day');
ok(ref $cres eq 'HASH' && !$cerr && $cres->{'ok'}, 'team close ok') or diag($cerr // '');
my ($cmsgs) = subs::agent_team_receive($common, 'closenudge', 'worker-n');
my ($shut) = grep { ($_->{'type'} // '') eq 'shutdown' } @{ $cmsgs || [] };
ok($shut, 'worker received the shutdown note');
like($shut->{'text'}, qr/done for the day/, 'shutdown note keeps the closer text');
like($shut->{'text'}, qr/feedback add --id closenudge/, 'shutdown note nudges team-system feedback');

# ---- prune: old feedback drops, fresh stays, dry run removes nothing --------
my $now = time();
my $old_rel = 'agent-claims/team-feedback/00000099.json';
make_path("$common/agent-claims/team-feedback");
subs::agent_team_write_json_atomic("$common/$old_rel",
	{ id => '00000099', from => 'old-agent', text => 'old idea', kind => 'suggestion', created_at => $now - 100 * 86400 });
my ($dry, $derr) = subs::agent_team_prune($common, now => $now, messages_days => 14, teams_days => 30, feedback_days => 90, dry_run => 1);
ok(ref $dry eq 'HASH' && !$derr, 'dry-run prune ok') or diag($derr // '');
is($dry->{'feedback_removed'}, 1, 'dry run reports one old feedback record');
is($dry->{'feedback_days'}, 90, 'dry run reports the feedback days default');
ok(-f "$common/$old_rel", 'dry run keeps the old feedback file');
my ($res, $rerr) = subs::agent_team_prune($common, now => $now, messages_days => 14, teams_days => 30, feedback_days => 90);
ok(ref $res eq 'HASH' && !$rerr, 'prune ok') or diag($rerr // '');
is($res->{'feedback_removed'}, 1, 'prune removes the old feedback record');
is_deeply($res->{'feedback'}, [ '00000099' ], 'the removed feedback id is reported');
ok(!-f "$common/$old_rel", 'old feedback file removed');
ok(-f "$common/agent-claims/team-feedback/00000001.json", 'fresh feedback kept');

# ---- CLI: feedback add/list, defaults, refusals, nudge in add --notify ------
my $cli_common = tempdir(CLEANUP => 1);
make_path("$cli_common/agent-claims");

sub run_cli {
	my (@args) = @_;
	local $ENV{'AGENT_TEAMS_COMMON'} = $cli_common;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, $^X, '-Ilib', "$root/scripts/agent_teams.pl", @args) };
	return (-1, undef, 'open3 failed: ' . $@) unless $pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	my $rc = $? >> 8;
	my $data = eval { $JSON->decode($stdout) };
	return ($rc, $data, $stderr);
}

my ($rc, $d, $err) = run_cli('create', '--id', 'web-cli', '--leader', 'lead-cli', '--root-job', '00000477', '--json');
is($rc, 0, 'cli create rc=0') or diag($err // '');
run_cli('add', '--id', 'web-cli', '--agent', 'worker-cli', '--role', 'worker', '--from', 'owner', '--json');

($rc, $d, $err) = run_cli('feedback', 'add', '--id', 'web-cli', '--from', 'worker-cli',
	'--text', 'Add a team digest to the ping.', '--kind', 'workflow', '--json');
is($rc, 0, 'cli feedback add rc=0') or diag($err // '');
ok($d && $d->{'ok'}, 'cli feedback add ok');
is($d->{'feedback'}{'team'}, 'web-cli', 'cli feedback records the team');
is($d->{'feedback'}{'from'}, 'worker-cli', 'cli feedback records the author');
is($d->{'feedback'}{'role'}, 'worker', 'cli feedback records the role');
is($d->{'feedback'}{'root_job'}, '00000477', 'cli feedback carries the root job');
is($d->{'feedback'}{'kind'}, 'workflow', 'cli feedback records the kind');

($rc, $d, $err) = run_cli('feedback', 'add', '--id', 'web-cli', '--from', 'worker-cli',
	'--text', 'Add a team digest to the ping.', '--json');
is($rc, 0, 'cli duplicate feedback rc=0');
ok($d->{'feedback'}{'duplicate'}, 'cli duplicate feedback is flagged');

($rc, $d, $err) = run_cli('feedback', '--from', 'lead-cli', '--id', 'web-cli', '--text', 'A shorter join note would help.', '--json');
is($rc, 0, 'cli feedback without an op defaults to add') or diag($err // '');
is($d->{'feedback'}{'kind'}, 'suggestion', 'cli default kind is suggestion');

($rc, $d, $err) = run_cli('feedback', 'list', '--id', 'web-cli', '--json');
is($rc, 0, 'cli feedback list rc=0') or diag($err // '');
is($d->{'count'}, 2, 'cli feedback list returns both team records');
is($d->{'feedback'}[0]{'kind'}, 'suggestion', 'cli feedback list returns newest first');

($rc, $d, $err) = run_cli('feedback', 'list', '--id', 'web-cli', '--kind', 'workflow', '--limit', '1', '--json');
is($rc, 0, 'cli filtered feedback list rc=0');
is($d->{'count'}, 1, 'cli feedback list filters kind');
is($d->{'feedback'}[0]{'kind'}, 'workflow', 'cli feedback list carries the kind');

($rc, $d, $err) = run_cli('feedback', 'list', '--id', 'web-cli', '--from', 'worker-cli', '--json');
is($rc, 0, 'cli author feedback list rc=0');
is($d->{'count'}, 1, 'cli feedback list filters author');

($rc, $d, $err) = run_cli('feedback', 'add', '--id', 'no-team', '--from', 'x', '--text', 'nope', '--json');
cmp_ok($rc, '!=', 0, 'cli feedback refuses an unknown team');
like($d->{'error'} // '', qr/no team/, 'the refusal names the missing team');

($rc, $d, $err) = run_cli('feedback', 'add', '--from', 'x', '--text', 'nope', '--kind', 'rant', '--json');
cmp_ok($rc, '!=', 0, 'cli feedback refuses an unknown kind');

($rc, $d, $err) = run_cli('add', '--id', 'web-cli', '--agent', 'worker-2', '--notify', '--from', 'owner', '--json');
is($rc, 0, 'cli add --notify rc=0') or diag($err // '');
ok($d->{'notified'}, 'cli add --notify sends the join note');
like($d->{'notified'}{'text'}, qr/feedback add --id web-cli/, 'the CLI join note nudges feedback');

($rc, $d, $err) = run_cli('prune', '--feedback-days', '90', '--json');
is($rc, 0, 'cli prune rc=0') or diag($err // '');
ok(exists $d->{'feedback_removed'}, 'cli prune reports feedback_removed');

# ---- wiring, board, template, help and docs pins -----------------------------
sub slurp {
	my ($path) = @_;
	open(my $fh, '<', "$root/$path") or die "cannot read $path: $!";
	local $/;
	my $t = <$fh>;
	close $fh;
	return $t // '';
}

my $loader = slurp('lib/JawnOS/Domain/Loader.pm');
like($loader, qr/JawnOS::Domain::AgentTeamsFeedback.*agent_team_feedback_add/s,
	'Loader maps the feedback subs to AgentTeamsFeedback.pm');

my $script = slurp('scripts/agent_teams.pl');
like($script, qr/qw\([^)]*\bfeedback\b[^)]*\)/, 'the CLI knows the feedback command');
like($script, qr/agent_team_feedback_add/, 'the CLI calls the feedback domain sub');
like($script, qr/--feedback-days/, 'the CLI prune accepts feedback-days');

my $mcp = slurp('scripts/agent_write_mcp.pl');
like($mcp, qr/'peasant','feedback'/, 'the jawnos_team schema offers the feedback action');
like($mcp, qr/kind => \{ type => 'string'/, 'the jawnos_team schema offers kind');
like($mcp, qr/limit => \{ type => 'integer'/, 'the jawnos_team schema offers limit');

my $part29 = slurp('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/team_cmds = qw\([^)]*\bfeedback\b[^)]*\)/, 'the Coding team verb offers feedback');
like($part29, qr/\$do eq 'feedback'/, 'the Coding team verb builds the feedback argv');

my $tools_gb = slurp('perl/gb/03_engines_and_tools.pl');
like($tools_gb, qr/feedback with op add/, 'the team tool description names feedback');
my $coding_src = slurp('perl/gb/coding_tools.jawncode');
like($coding_src, qr/feedback with op add/, 'the generated jawncode registry carries feedback');

my $intel = slurp('lib/JawnOS/Domain/Intelligence.pm');
like($intel, qr/\$_team_feedback_run/, 'the board has a team feedback reader');
like($intel, qr/\$raw->\{'team_feedback'\} = \$_team_feedback_run->\(\$dir\)/, 'the board loads team feedback');
like($intel, qr/'f\/' \. \$name/, 'the teams cache token includes feedback files');
like($intel, qr/team_feedback => \\\@team_feedback/, 'the shaped board carries team feedback');
like($intel, qr/team_feedback => scalar \@team_feedback/, 'the counts carry the feedback total');

my $board = slurp('templates/apps/intelligence/claim_board.html.ep');
like($board, qr/claim_team_feedback/, 'the Teams pill draws the team feedback list');
like($board, qr/&subs::ui\('Team feedback'\)/, 'the list heading is translatable');
like($board, qr/No team feedback yet\./, 'the empty feedback state says so');

my $ide = slurp('templates/ide.html.ep');
like($ide, qr/#ide_claims \.claim_team_feedback/, 'the Teams pill styles team feedback');

my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/'Team feedback', 'recommendations'/, 'the help controls list team feedback');
like($help, qr/Team feedback lists the recommendations agents leave about the team system/,
	'the help topic describes team feedback');

my $docs = slurp('docs/agent-teams.md');
like($docs, qr/agent_team_feedback_add/, 'docs/agent-teams.md records the feedback domain sub');
like($docs, qr/Team feedback/, 'docs/agent-teams.md names team feedback');
my $conc = slurp('docs/AGENTS-concurrency.md');
like($conc, qr/agent-claims\/team-feedback/, 'docs/AGENTS-concurrency.md records the feedback store');
my $mcpdoc = slurp('docs/agent-write-mcp.md');
like($mcpdoc, qr/feedback.*records a recommendation about the team system/s,
	'docs/agent-write-mcp.md describes the feedback action');

done_testing();
