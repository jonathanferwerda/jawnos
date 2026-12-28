#!/usr/bin/perl
# suite: fresh-perl
# tests-for: lib/JawnOS/Domain/AgentTeamsFeedback.pm lib/JawnOS/Domain/AgentTeamsAssign.pm lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/AgentTeamsClose.pm lib/JawnOS/Domain/AgentTeamsPrune.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Intelligence.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm scripts/agent_teams.pl scripts/agent_jobs.pl scripts/agent_write_mcp.pl lib/JawnOS/Manager/Part29.pm public/js/manager/ide_agent.js perl/gb/03_engines_and_tools.pl templates/apps/intelligence/claim_board.html.ep templates/ide.html.ep perl/help/topics_apps.pl docs/agent-teams.md docs/AGENTS-concurrency.md docs/agent-write-mcp.md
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
require "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";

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
is($f1->{'status'}, 'open', 'new feedback starts open');
is_deeply([ subs::agent_team_feedback_statuses() ], [ 'addressed', 'dismissed', 'open' ], 'the statuses are open, addressed and dismissed');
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

# ---- triage status and promotion to a board job -----------------------------
my ($st, $sterr) = subs::agent_team_feedback_status($common, '1', status => 'addressed', from => 'lead-1', job => '42');
ok(ref $st eq 'HASH' && !$sterr, 'feedback status updated') or diag($sterr // '');
is($st->{'id'}, '00000001', 'status update accepts a short id and pads it');
is($st->{'status'}, 'addressed', 'status saved as addressed');
is($st->{'job'}, '00000042', 'linked job id is padded');
is($st->{'status_by'}, 'lead-1', 'status update records who set it');
ok($st->{'status_at'} > 0, 'status update records status_at');
($rows, $lerr) = subs::agent_team_feedback_list($common, status => 'addressed');
is(scalar @$rows, 1, 'list filters addressed');
is($rows->[0]{'id'}, '00000001', 'addressed filter returns the triaged record');
($rows, $lerr) = subs::agent_team_feedback_list($common, status => 'open');
is(scalar @$rows, 1, 'list filters open');
is($rows->[0]{'id'}, '00000002', 'open filter returns the open record');
($rows, $lerr) = subs::agent_team_feedback_list($common, status => 'nonsense');
ok($lerr =~ /unknown feedback status/, 'list refuses an unknown status');
($bad, $berr) = subs::agent_team_feedback_status($common, '00000001', status => 'nonsense');
ok(!$bad && $berr =~ /unknown feedback status/, 'status update refuses an unknown status');
($bad, $berr) = subs::agent_team_feedback_status($common, '00000098', status => 'open');
ok(!$bad && $berr =~ /no feedback 00000098/, 'status update refuses an unknown feedback id');

my ($p3, $p3e) = subs::agent_team_feedback_add($common, from => 'worker-2', team => 'web',
	text => 'Promote this one to the board job list.');
ok(ref $p3 eq 'HASH' && !$p3e, 'feedback for promotion added') or diag($p3e // '');
my @posted;
my ($pr, $perr) = subs::agent_team_feedback_promote($common, $p3->{'id'}, from => 'owner',
	job_post => sub {
		my ($rec) = @_;
		push @posted, $rec;
		return { ok => 1, id => '00000888', job => { id => '00000888' } };
	});
ok(ref $pr eq 'HASH' && !$perr && $pr->{'ok'}, 'promote ok with an injected job_post') or diag($perr // '');
is($pr->{'job'}, '00000888', 'promote returns the new job id');
is($pr->{'created'}, 1, 'promote reports created=1');
is($pr->{'feedback'}{'status'}, 'addressed', 'promote marks the feedback addressed');
is($pr->{'feedback'}{'job'}, '00000888', 'promote links the job id on the feedback');
is(scalar @posted, 1, 'job_post called once');
is($posted[0]{'id'}, $p3->{'id'}, 'job_post receives the feedback record');
my ($pr2, $perr2) = subs::agent_team_feedback_promote($common, $p3->{'id'},
	job_post => sub { push @posted, 'again'; return { ok => 1, id => '00000889' } });
ok(ref $pr2 eq 'HASH' && !$perr2 && $pr2->{'existing'}, 'second promote returns the existing link');
is($pr2->{'created'}, 0, 'second promote reports created=0');
is($pr2->{'job'}, '00000888', 'second promote keeps the same job');
is(scalar @posted, 1, 'second promote posts no new job');
my ($p4, $p4e) = subs::agent_team_feedback_add($common, from => 'worker-2', text => 'This promotion fails.');
my ($prf, $perrf) = subs::agent_team_feedback_promote($common, $p4->{'id'},
	job_post => sub { return { ok => 0, error => 'job board refused' } });
ok(!$prf && $perrf =~ /job board refused/, 'a refused job post reports the error');
($rows, $lerr) = subs::agent_team_feedback_list($common, from => 'worker-2', status => 'open');
ok((grep { $_->{'id'} eq $p4->{'id'} } @$rows), 'the failed promotion keeps its feedback open');

# ---- optional queue of the promoted job on the feedback's team ---------------
make_path("$common/agent-claims/jobs");
my ($p5, $p5e) = subs::agent_team_feedback_add($common, from => 'worker-1', team => 'web',
	text => 'Queue this promoted feedback job.');
ok(ref $p5 eq 'HASH' && !$p5e, 'feedback for queued promotion added') or diag($p5e // '');
my ($pq, $perrq) = subs::agent_team_feedback_promote($common, $p5->{'id'}, from => 'owner', queue => 1,
	job_post => sub {
		subs::agent_team_write_json_atomic("$common/agent-claims/jobs/00000890.json",
			{ id => '00000890', title => 'promoted', status => 'open' });
		return { ok => 1, id => '00000890', job => { id => '00000890' } };
	});
ok(ref $pq eq 'HASH' && !$perrq && $pq->{'ok'}, 'queued promote ok') or diag($perrq // '');
is($pq->{'queued'}, 1, 'promote reports queued=1');
is($pq->{'queue_team'}, 'web', 'promote names the queued team');
ok(!exists $pq->{'queue_error'}, 'queued promote has no queue_error');
my ($roster_after) = subs::agent_team_load($common, 'web');
my @q = grep { ($_->{'job'} // '') eq '00000890' } @{ $roster_after->{'queue'} || [] };
is(scalar @q, 1, 'the promoted job is queued on the feedback team');
my ($pq2, $perrq2) = subs::agent_team_feedback_promote($common, $p5->{'id'}, queue => 1);
ok(ref $pq2 eq 'HASH' && !$perrq2 && $pq2->{'existing'}, 'second queued promote returns existing');
is($pq2->{'queued'}, 1, 'second queued promote reports the job queued');
($roster_after) = subs::agent_team_load($common, 'web');
@q = grep { ($_->{'job'} // '') eq '00000890' } @{ $roster_after->{'queue'} || [] };
is(scalar @q, 1, 'queueing an already queued job does not duplicate it');
my ($p6, $p6e) = subs::agent_team_feedback_add($common, from => 'worker-2', text => 'Queue a teamless feedback job.');
my ($pq3, $perrq3) = subs::agent_team_feedback_promote($common, $p6->{'id'}, queue => 1,
	job_post => sub {
		subs::agent_team_write_json_atomic("$common/agent-claims/jobs/00000891.json",
			{ id => '00000891', title => 'promoted', status => 'open' });
		return { ok => 1, id => '00000891', job => { id => '00000891' } };
	});
ok(ref $pq3 eq 'HASH' && !$perrq3 && $pq3->{'created'}, 'teamless queued promote still posts the job');
ok(!$pq3->{'queued'}, 'teamless queued promote reports no queue');
like($pq3->{'queue_error'} // '', qr/no team to queue on/, 'teamless queued promote names the missing team');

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
my ($shut);
if (opendir(my $mdh, "$common/agent-claims/messages")) {
	my @mnames = sort grep { /^\d+[.]json$/ } readdir($mdh);
	closedir $mdh;
	for my $name (@mnames) {
		my $m = subs::agent_team_read_json("$common/agent-claims/messages/$name");
		next unless ref $m eq 'HASH' && ($m->{'team_id'} // '') eq 'closenudge';
		$shut = $m if ($m->{'type'} // '') eq 'shutdown';
	}
}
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

($rc, $d, $err) = run_cli('feedback', 'status', '--feedback', '00000001', '--status', 'addressed',
	'--from', 'lead-cli', '--job', '42', '--json');
is($rc, 0, 'cli feedback status rc=0') or diag($err // '');
is($d->{'feedback'}{'status'}, 'addressed', 'cli feedback status saves the status');
is($d->{'feedback'}{'job'}, '00000042', 'cli feedback status pads and links the job');
is($d->{'feedback'}{'status_by'}, 'lead-cli', 'cli feedback status records who set it');
($rc, $d, $err) = run_cli('feedback', 'list', '--id', 'web-cli', '--status', 'addressed', '--json');
is($rc, 0, 'cli addressed feedback list rc=0');
is($d->{'count'}, 1, 'cli feedback list filters addressed');
is($d->{'feedback'}[0]{'id'}, '00000001', 'cli addressed filter returns the triaged record');
($rc, $d, $err) = run_cli('feedback', 'list', '--id', 'web-cli', '--status', 'open', '--json');
is($rc, 0, 'cli open feedback list rc=0');
is($d->{'count'}, 1, 'cli feedback list filters open');
is($d->{'feedback'}[0]{'id'}, '00000002', 'cli open filter returns the open record');
($rc, $d, $err) = run_cli('feedback', 'status', '--feedback', '00000001', '--status', 'maybe', '--json');
cmp_ok($rc, '!=', 0, 'cli feedback status refuses an unknown status');

($rc, $d, $err) = run_cli('feedback', 'promote', '--feedback', '00000002', '--from', 'lead-cli', '--json');
is($rc, 0, 'cli feedback promote rc=0') or diag($err // '');
ok($d && $d->{'ok'}, 'cli feedback promote ok');
is($d->{'created'}, 1, 'cli feedback promote created a job');
ok(length($d->{'job'} // ''), 'cli feedback promote returns a job id');
is($d->{'feedback'}{'status'}, 'addressed', 'cli feedback promote marks the feedback addressed');
is($d->{'feedback'}{'job'}, $d->{'job'}, 'cli feedback promote links the job');
my $job_file = "$cli_common/agent-claims/jobs/" . ($d->{'job'} // '') . '.json';
ok(-f $job_file, 'cli feedback promote writes the board job file') or diag("missing $job_file");
my $job = eval { $JSON->decode(slurp_abs($job_file)) } || {};
like($job->{'title'} // '', qr/^Team feedback #00000002:/, 'the promoted job names the feedback id in its title');
my @jlabels = @{ $job->{'labels'} || [] };
ok((grep { $_ eq 'team-feedback' } @jlabels), 'the promoted job carries the team-feedback label');
ok((grep { $_ eq 'suggestion' } @jlabels), 'the promoted job carries the feedback kind label');
like($job->{'body'} // '', qr/A shorter join note would help\./, 'the promoted job body carries the recommendation text');
my ($pr_cli_rc, $d2, $pr_cli_err) = run_cli('feedback', 'promote', '--feedback', '00000002', '--json');
is($pr_cli_rc, 0, 'cli second feedback promote rc=0') or diag($pr_cli_err // '');
ok($d2->{'existing'}, 'cli second promote reports existing');
is($d2->{'job'}, $d->{'job'}, 'cli second promote keeps the same job');

($rc, $d, $err) = run_cli('feedback', 'add', '--id', 'web-cli', '--from', 'worker-cli',
	'--text', 'Queue the promoted job on this team.', '--json');
is($rc, 0, 'cli feedback for queued promote rc=0') or diag($err // '');
my $fb_qid = $d->{'feedback'}{'id'} // '';
ok(length $fb_qid, 'cli feedback for queued promote has an id');
($rc, $d, $err) = run_cli('feedback', 'promote', '--feedback', $fb_qid, '--from', 'lead-cli', '--queue', '--json');
is($rc, 0, 'cli queued feedback promote rc=0') or diag($err // '');
ok($d && $d->{'ok'}, 'cli queued feedback promote ok');
is($d->{'queued'}, 1, 'cli queued promote reports queued=1');
is($d->{'queue_team'}, 'web-cli', 'cli queued promote names the queue team');
ok(length($d->{'job'} // ''), 'cli queued promote returns the job id');
my $team_after = eval { $JSON->decode(slurp_abs("$cli_common/agent-claims/teams/web-cli.json")) } || {};
my @tq = grep { ($_->{'job'} // '') eq ($d->{'job'} // '') } @{ $team_after->{'queue'} || [] };
is(scalar @tq, 1, 'cli queued promote queues the job on the team roster');
($rc, $d, $err) = run_cli('feedback', 'add', '--from', 'lead-cli', '--text', 'A teamless one.', '--json');
my $fb_tl = $d->{'feedback'}{'id'} // '';
($rc, $d, $err) = run_cli('feedback', 'promote', '--feedback', $fb_tl, '--queue', '--json');
is($rc, 0, 'cli teamless queued promote rc=0') or diag($err // '');
ok($d && $d->{'ok'}, 'cli teamless queued promote still posts the job');
ok(!$d->{'queued'}, 'cli teamless queued promote reports no queue');
like($d->{'queue_error'} // '', qr/no team to queue on/, 'cli teamless queued promote names the missing team');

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
sub slurp_abs {
	my ($path) = @_;
	open(my $fh, '<', $path) or die "cannot read $path: $!";
	local $/;
	my $t = <$fh>;
	close $fh;
	return $t // '';
}

sub slurp {
	my ($path) = @_;
	return slurp_abs("$root/$path");
}

my $loader = slurp('lib/JawnOS/Domain/Loader.pm');
like($loader, qr/JawnOS::Domain::AgentTeamsFeedback.*agent_team_feedback_add/s,
	'Loader maps the feedback subs to AgentTeamsFeedback.pm');

my $script = slurp('scripts/agent_teams.pl');
like($script, qr/qw\([^)]*\bfeedback\b[^)]*\)/, 'the CLI knows the feedback command');
like($script, qr/agent_team_feedback_add/, 'the CLI calls the feedback domain sub');
like($script, qr/agent_team_feedback_status/, 'the CLI calls the feedback status domain sub');
like($script, qr/agent_team_feedback_promote/, 'the CLI calls the feedback promote domain sub');
like($script, qr/'queue!'/, 'the CLI defines the queue option');
like($script, qr/--queue/, 'the CLI usage names --queue');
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
like($tools_gb, qr/op promote posts an ordinary board job/, 'the team tool description names feedback promotion');
like($tools_gb, qr/with queue:true also queues the job on the feedback team/, 'the team tool description names the queue option');
my $coding_src = slurp('perl/gb/coding_tools.jawncode');
like($coding_src, qr/feedback with op add/, 'the generated jawncode registry carries feedback');
like($coding_src, qr/op promote posts an ordinary board job/, 'the generated jawncode registry carries feedback promotion');

my $intel = slurp('lib/JawnOS/Domain/Intelligence.pm');
like($intel, qr/\$_team_feedback_run/, 'the board has a team feedback reader');
like($intel, qr/\$raw->\{'team_feedback'\} = \$_team_feedback_run->\(\$dir\)/, 'the board loads team feedback');
like($intel, qr/'f\/' \. \$name/, 'the teams cache token includes feedback files');
like($intel, qr/team_feedback => \\\@team_feedback/, 'the shaped board carries team feedback');
like($intel, qr/team_feedback => scalar \@team_feedback/, 'the counts carry the feedback total');
like($intel, qr/status => \$_claim_text->\(\$f->\{'status'\} \/\/ 'open'\)/, 'the shaped feedback carries its status');
like($intel, qr/intelligence_claim_feedback_status/, 'the domain has the feedback status wrapper');
like($intel, qr/intelligence_claim_feedback_promote/, 'the domain has the feedback promote wrapper');
like($intel, qr/queue => \(\$p\{'queue'\}/, 'the promote wrapper forwards the queue option');
like($intel, qr/queue_team => \(\$res->\{'queue_team'\}/, 'the promote wrapper returns queue_team');
my $routes = slurp('lib/JawnOS/Routes/manager_intelligence.pm');
like($routes, qr{92042.*claims/feedback/job}, 'route 92042 posts a feedback job');
like($routes, qr{92043.*claims/feedback/status}, 'route 92043 sets feedback status');
my $controller = slurp('lib/JawnOS/Controller/manager_intelligence.pm');
like($controller, qr/sub\s+action_92042\b/, 'the controller defines the feedback job action');
like($controller, qr/intelligence_claim_feedback_promote/, 'action 92042 calls the promote wrapper');
like($controller, qr/\$c->param\('queue'\)/, 'action 92042 reads the queue field');
like($controller, qr/queue => \$queue/, 'action 92042 forwards the queue option');
like($controller, qr/sub\s+action_92043\b/, 'the controller defines the feedback status action');
like($controller, qr/intelligence_claim_feedback_status/, 'action 92043 calls the status wrapper');

my $board = slurp('templates/apps/intelligence/claim_board.html.ep');
like($board, qr/claim_team_feedback/, 'the Teams pill draws the team feedback list');
like($board, qr/&subs::ui\('Team feedback'\)/, 'the list heading is translatable');
like($board, qr/No team feedback yet\./, 'the empty feedback state says so');
like($board, qr/claim_team_feedback_job/, 'a feedback row has a Make job button');
like($board, qr/claim_team_feedback_status/, 'a feedback row has status buttons');
like($board, qr/&subs::ui\('Make job'\)/, 'the Make job label is translatable');
like($board, qr/&subs::ui\('Mark addressed'\)/, 'the Mark addressed label is translatable');
like($board, qr/claim_team_feedback_queue_box/, 'a feedback row has a Queue on team checkbox');
like($board, qr/&subs::ui\('Queue on team'\)/, 'the Queue on team label is translatable');

my $ide = slurp('templates/ide.html.ep');
like($ide, qr/#ide_claims \.claim_team_feedback/, 'the Teams pill styles team feedback');
like($ide, qr/#ide_claims \.claim_team_feedback_job, #ide_claims \.claim_team_feedback_status/, 'the feedback buttons are styled');

my $js = slurp('public/js/manager/ide_agent.js');
like($js, qr/claim_team_feedback_job/, 'the JS binds the feedback Make job button');
like($js, qr{/manager/intelligence/claims/feedback/job}, 'the JS posts to the feedback job route');
like($js, qr/claim_team_feedback_status/, 'the JS binds the feedback status buttons');
like($js, qr{/manager/intelligence/claims/feedback/status}, 'the JS posts to the feedback status route');
like($js, qr/claim_team_feedback_queue_box/, 'the JS reads the Queue on team checkbox');
like($js, qr/data\.queue = 1/, 'the JS sends queue=1 when ticked');

my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/'Team feedback', 'recommendations'/, 'the help controls list team feedback');
like($help, qr/'Make job', 'Mark addressed', 'Dismiss', 'Reopen'/, 'the help controls list the feedback actions');
like($help, qr/Team feedback lists the recommendations agents leave about the team system/,
	'the help topic describes team feedback');
like($help, qr/Make job posts the recommendation as an ordinary board job/, 'the help topic describes promoting feedback to a job');
like($help, qr/'Queue on team'/, 'the help controls list Queue on team');
like($help, qr/tick Queue on team before Make job to also queue the new job on the feedback team/, 'the help topic describes the queue option');

my $docs = slurp('docs/agent-teams.md');
like($docs, qr/agent_team_feedback_add/, 'docs/agent-teams.md records the feedback domain sub');
like($docs, qr/Team feedback/, 'docs/agent-teams.md names team feedback');
my $conc = slurp('docs/AGENTS-concurrency.md');
like($conc, qr/agent-claims\/team-feedback/, 'docs/AGENTS-concurrency.md records the feedback store');
my $mcpdoc = slurp('docs/agent-write-mcp.md');
like($mcpdoc, qr/feedback.*records a recommendation about the team system/s,
	'docs/agent-write-mcp.md describes the feedback action');
like($mcpdoc, qr/`op` `promote` posts an ordinary board job/, 'docs/agent-write-mcp.md describes feedback promotion');
like($mcpdoc, qr/with `queue` true also queueing the job on the feedback team/, 'docs/agent-write-mcp.md describes the queue option');

done_testing();
