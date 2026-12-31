#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Intelligence.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm lib/JawnOS/Routes.pm lib/JawnOS/Domain/Loader.pm templates/apps/intelligence.html.ep templates/apps/intelligence/overview.html.ep templates/apps/intelligence/agents.html.ep templates/apps/intelligence/evaluations.html.ep templates/apps/intelligence/providers.html.ep templates/apps/intelligence/cost.html.ep templates/apps/intelligence/cost_plot.html.ep templates/apps/intelligence/code_chart.html.ep templates/apps/intelligence/claim_board.html.ep templates/apps/intelligence/claim_job.html.ep templates/apps/intelligence/claim_job_node.html.ep templates/apps/intelligence/claim_job_proposal.html.ep templates/apps/intelligence/claim_job_ready.html.ep templates/apps/intelligence/rules.html.ep templates/apps/intelligence/history.html.ep public/js/manager/intelligence.js public/js/manager/websocket/01_message_handler.js public/js/manager/shell_workspaces.js lib/JawnOS/Controller/manager_misc13.pm public/js/manager/configure/03_platform_misc.js perl/gb/01_state_and_defaults.pl perl/utility_jobs.pl templates/start_menu/start_menu.html.ep public/js/manager/manager/05_start_menu.js lib/JawnOS/Manager/Core1_tables_hooks.pm perl/gb/02_labels_and_collectives.pl perl/help/topics_apps.pl public/icons/sets/build.js public/icons/intelligence.svg t/460-icon-sets-generation.t
# covers:    The Intelligence app (lazy pills): its seven domain panels, the role grouping,
#            empty-database tolerance, evaluation scope/cadence and history range
#            shaping, the editable cadence/days controls, the route and
#            controller wiring, the pill markup, the moved Cost pill, and the
#            generated icon.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(encode_json);
use Mojo::Collection;
use Mojo::Template;
use Time::Piece;
use JawnOSTest;
use RepoSource;

# The domain layer is lazy: load the real definitions before the local *subs::
# stubs below, or a later module load would replace a stub mid-test.
subs::preload($_) for qw(
	intelligence_summary intelligence_agents intelligence_claim_board intelligence_claim_board_targets
	intelligence_claim_board_accept intelligence_claim_watch_tick intelligence_evaluations intelligence_spread
	intelligence_providers intelligence_history intelligence_recent
);

# The domain readers only ever ask db_query for ->hashes.
{
	package FakeRows;
	sub new    { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} }) }
}

{
	package FakeMinion;
	sub new { my ($class, $sched) = @_; return bless { schedules => $sched || [] }, $class }
	sub list_schedules { return { schedules => $_[0]->{'schedules'} } }
}

# The balance-source action only reads one param and renders one JSON answer.
{
	package FakeSourceController;
	sub new    { my ($class, $params) = @_; return bless { params => $params || {}, json => undef, renders => 0, html => undef }, $class }
	sub param  { my ($self, $name) = @_; return $self->{'params'}->{$name} }
	sub render { my ($self, %args) = @_; $self->{'json'} = $args{'json'}; return 1 }
	sub render_to_string { my ($self, %args) = @_; $self->{'renders'}++; return '<div id="fake_claim_board">' . $self->{'renders'} . '</div>'; }
}
{
	package FakeHashRow;
	sub new  { my ($class, $row) = @_; return bless { row => $row || {} }, $class }
	sub hash { return $_[0]->{'row'} }
}

# -------------------------------------------------------------- the claim board
# The board is the script's own JSON, shaped for the chart: ages and bars are
# recomputed against the clock, stale claims split out, and the signature is
# stable until something really changed.
{
	my $now = 1800000000;
	my $wt = "$FindBin::Bin/..";
	my $raw = {
		ttl => 12 * 3600,
		claims => [
			{ id => '00000002', agent => 'other', task => 'docs', goal => 'write docs', paths => [ 'a.js', 'b.md' ], worktree => $wt, branch => 'agent/docs', updated => $now - 7200, started => $now - 9000 },
			{ id => '00000001', agent => 'zed', name => 'Ada Test', task => 'live', goal => 'build chart', paths => [ 'a.js' ], worktree => $wt, branch => 'agent/live', updated => $now - 600, started => $now - 1200 },
		],
		stale => [
			{ id => '00000003', agent => 'old', task => 'gone', goal => 'old work', worktree => $wt, updated => $now - 13 * 3600, stale_reason => 'age 13h over ttl 12h' },
		],
		worktrees => [
			{ path => $wt, branch => 'working', primary => 1, claim => '00000001', agent => 'zed', name => 'Ada Test', task => 'live' },
			{ path => '/tmp/other-wt', branch => 'agent/spare', claim => undef },
		],
		overlaps => [
			{ kind => 'hard', a => '00000001', b => '00000002', paths => [ 'a.js' ], tasks => [] },
		],
		jobs => [
			{ id => '00000007', title => 'fix caveat', status => 'open', labels => [ 'bug', 'caveat' ], parent_id => '00000001', claim_id => undef, claimed_by => undef, vote => 'up', body => 'preview stays open on timeout', paths => [ 'public/js/camera.js' ],
				acceptance => 'done when the timeout closes the preview', verify => [ 'cargo test -p jawn-web', 'perl scripts/tests_for.pl --staged --run' ],
				source_ref => 'docs/roadmap-slices.md#phase-1', order => 2, depends_on => [ '00000002' ],
				generated_by => 'doc-import', source_hash => 'abc123', prompt => 'close the preview on timeout',
				thread => 'slice-00000007', host => 'local' },
		],
	};
	my $board = &subs::intelligence_claim_board(raw => $raw, now => $now, ttl => 12 * 3600);
	is(ref $board->{'active'}, 'ARRAY', 'the claim board returns active rows');
	is(scalar @{ $board->{'active'} }, 2, 'two live claims stay active');
	is($board->{'active'}->[0]->{'id'}, '00000001', 'active claims sort newest refresh first');
	is($board->{'active'}->[0]->{'age'}, 600, 'the age is recomputed from the clock');
	is($board->{'active'}->[0]->{'percent'}, '1.4', 'the bar is a percentage of the TTL');
	is($board->{'active'}->[0]->{'task'}, 'live', 'the task and goal are carried');
	is($board->{'active'}->[0]->{'paths'}->[0], 'a.js', 'the paths are carried');
	is(scalar @{ $board->{'stale'} }, 1, 'an overdue claim is listed stale');
	is($board->{'stale'}->[0]->{'stale_kind'}, 'ttl', 'a claim past the TTL is named overdue');
	is(scalar @{ $board->{'overlaps'} }, 1, 'the overlap is carried');
	is($board->{'overlaps'}->[0]->{'kind'}, 'hard', 'a hard overlap keeps its kind');
	is(scalar @{ $board->{'jobs'} }, 1, 'persistent jobs are carried');
	is($board->{'jobs'}->[0]{'id'}, '00000007', 'job id is carried');
	is($board->{'jobs'}->[0]{'title'}, 'fix caveat', 'job title is carried');
	is($board->{'jobs'}->[0]{'status'}, 'open', 'job status is carried');
	is_deeply($board->{'jobs'}->[0]{'labels'}, [ 'bug', 'caveat' ], 'job labels are carried');
	is($board->{'jobs'}->[0]{'parent_id'}, '00000001', 'job parent link is carried');
	is($board->{'jobs'}->[0]{'vote'}, 'up', 'job vote is carried');
	like($board->{'jobs'}->[0]{'body'}, qr/preview stays open/, 'job body is carried for the audit');
	is_deeply($board->{'jobs'}->[0]{'paths'}, [ 'public/js/camera.js' ], 'job paths are carried for the audit');
	is($board->{'jobs'}->[0]{'acceptance'}, 'done when the timeout closes the preview', 'job acceptance is carried');
	is_deeply($board->{'jobs'}->[0]{'verify'}, [ 'cargo test -p jawn-web', 'perl scripts/tests_for.pl --staged --run' ], 'job verify commands are carried');
	is($board->{'jobs'}->[0]{'source_ref'}, 'docs/roadmap-slices.md#phase-1', 'job source ref is carried');
	is($board->{'jobs'}->[0]{'order'}, 2, 'job order is carried');
	is_deeply($board->{'jobs'}->[0]{'depends_on'}, [ '00000002' ], 'job dependencies are carried');
	is($board->{'jobs'}->[0]{'generated_by'}, 'doc-import', 'job generator is carried');
	is($board->{'jobs'}->[0]{'source_hash'}, 'abc123', 'job source hash is carried');
	is($board->{'jobs'}->[0]{'thread'}, 'slice-00000007', 'job thread is carried');
	is($board->{'jobs'}->[0]{'host'}, 'local', 'job host is carried');
	is($board->{'jobs'}->[0]{'has_prompt'}, 1, 'the board names a stored prompt without carrying its text');
ok(exists $board->{'jobs'}->[0]{'created_at'}, 'the board job carries created_at for date sorting');
like($board->{'jobs'}->[0]{'created_at'}, qr/^\d+$/, 'created_at is an epoch number, defaulting to 0 when the fixture omits it');
	ok(!exists $board->{'jobs'}->[0]{'prompt'}, 'the board does not carry the full prompt text');
	is($board->{'overlaps'}->[0]->{'a_agent'}, 'zed', 'the overlap labels its first claim');
	is($board->{'active'}->[0]->{'name'}, 'Ada Test', 'the active claim carries its agent human-readable name');
	is($board->{'active'}->[0]->{'agent'}, 'zed', 'and still carries the bare agent id');
	is($board->{'active'}->[1]->{'name'}, '', 'an unnamed agent claim carries no name');
	is($board->{'overlaps'}->[0]->{'a_agent_name'}, 'Ada Test', 'the overlap labels its first claim by name');
	is($board->{'worktrees'}->[0]->{'name'}, 'Ada Test', 'the worktree row carries the agent name');
	is($board->{'counts'}->{'active'}, 2, 'the active count is carried');
	is($board->{'counts'}->{'unclaimed'}, 1, 'a worktree with no claim is counted');
	ok(length($board->{'signature'}) >= 16, 'the board carries a change signature');

	my $later = &subs::intelligence_claim_board(raw => $raw, now => $now + 30, ttl => 12 * 3600);
	is($later->{'signature'}, $board->{'signature'}, 'time passing alone does not change the signature');
	my $raw2 = { %$raw, claims => [ map { { %$_ } } @{ $raw->{'claims'} } ] };
	$raw2->{'claims'}->[1]->{'updated'} = $now - 100;
	my $moved = &subs::intelligence_claim_board(raw => $raw2, now => $now, ttl => 12 * 3600);
	isnt($moved->{'signature'}, $board->{'signature'}, 'a claim refresh changes the signature');

	my $gone = &subs::intelligence_claim_board(raw => { ttl => 100, claims => [ { id => '00000009', agent => 'x', task => 't', worktree => '/definitely/not/a/worktree', updated => $now - 1 } ] }, now => $now, ttl => 100);
	is(scalar @{ $gone->{'active'} }, 0, 'a claim whose worktree is gone is not active');
	is($gone->{'stale'}->[0]->{'stale_kind'}, 'worktree_gone', 'and it says the worktree is gone');

	my $empty = &subs::intelligence_claim_board(raw => { ttl => 100 }, now => $now, ttl => 100);
	is(scalar @{ $empty->{'active'} }, 0, 'an empty board has no active claims');
	is(scalar @{ $empty->{'jobs'} }, 0, 'an empty board has no jobs');
	is($empty->{'counts'}->{'active'}, 0, 'and its count is zero');

	# Per-file claim areas ride the row, and an area overlap keeps its kind
	# instead of collapsing to a hot share; an unknown kind still reads hot.
	my $area_raw = {
		ttl => 12 * 3600,
		claims => [
			{ id => '00000001', agent => 'zed', task => 'live', goal => 'alpha area', paths => [ 'lib/BigFile.pm' ], areas => [ 'lib/BigFile.pm#alphaSym' ], worktree => $wt, updated => $now - 600, started => $now - 1200 },
			{ id => '00000002', agent => 'other', task => 'docs', goal => 'beta area', paths => [ 'lib/BigFile.pm' ], areas => [ 'lib/BigFile.pm#betaSym' ], worktree => $wt, updated => $now - 700, started => $now - 1300 },
		],
		overlaps => [
			{ kind => 'area', a => '00000001', b => '00000002', paths => [ 'lib/BigFile.pm areas alphaSym vs betaSym (disjoint)' ], tasks => [] },
			{ kind => 'mystery', a => '00000001', b => '00000002', paths => [ 'lib/BigFile.pm' ], tasks => [] },
		],
	};
	my $area_board = &subs::intelligence_claim_board(raw => $area_raw, now => $now, ttl => 12 * 3600);
	is(scalar @{ $area_board->{'active'} }, 2, 'both area claims stay active');
	is_deeply($area_board->{'active'}->[0]->{'areas'}, [ 'lib/BigFile.pm#alphaSym' ], 'the declared areas are carried on the row');
	is($area_board->{'overlaps'}->[0]->{'kind'}, 'area', 'a disjoint-area overlap keeps its kind');
	is($area_board->{'overlaps'}->[1]->{'kind'}, 'hot', 'an unknown overlap kind still reads as hot');
	my $noarea_raw = { %$area_raw, claims => [ map { my %c = %$_; delete $c{'areas'}; \%c } @{ $area_raw->{'claims'} } ] };
	my $noarea_board = &subs::intelligence_claim_board(raw => $noarea_raw, now => $now, ttl => 12 * 3600);
	is_deeply($noarea_board->{'active'}->[0]->{'areas'}, [], 'a claim without areas carries an empty list');
	isnt($noarea_board->{'signature'}, $area_board->{'signature'}, 'declaring areas changes the board signature');

	# --- agent teams on the board ---
	{
		my $teams_raw = {
			ttl => 100,
			teams => [
				{
					id => 'web1', leader => 'lead-1', root_job => '00000035', task => 'agent-teams',
					updated_at => $now - 30,
					members => {
						'lead-1' => { agent => 'lead-1', role => 'leader', status => 'joined', last_seen => $now - 20 },
						'worker-1' => { agent => 'worker-1', name => 'Bramble', role => 'worker', status => 'busy', last_seen => $now - 10, thread => 'slice-00000035', host => 'local' },
					},
					assignments => {
						'c-1' => { state => 'acked', worker => 'worker-1', attempts => 1, lease_until => $now + 120 },
					},
					messages => [
						{ id => '00000005', from => 'lead-1', to => 'leader', to_agents => [ 'lead-1' ], type => 'join', priority => 'high', text => 'worker-1 joined', time => $now - 15 },
					],
				},
			],
		};
		my $teams_board = &subs::intelligence_claim_board(raw => $teams_raw, now => $now, ttl => 100);
		is(ref $teams_board->{'teams'}, 'ARRAY', 'the board carries the agent teams');
		is(scalar @{ $teams_board->{'teams'} }, 1, 'one team is shaped');
		my $team = $teams_board->{'teams'}->[0];
		is($team->{'id'}, 'web1', 'a named team id is shaped like a numeric one');
		is($team->{'leader'}, 'lead-1', 'the team leader is carried');
		is(scalar @{ $team->{'members'} }, 2, 'the roster members are carried');
		my ($worker) = grep { $_->{'agent'} eq 'worker-1' } @{ $team->{'members'} };
		ok($worker && $worker->{'status'} eq 'busy', 'a member status is carried');
		is($worker->{'name'}, 'Bramble', 'the member human name is carried');
		is($team->{'assignments'}->[0]->{'corr'}, 'c-1', 'in-flight assignment correlation is carried');
		is($team->{'assignments'}->[0]->{'state'}, 'acked', 'assignment ack state is carried');
		ok($team->{'assignments'}->[0]->{'lease_until'} > $now, 'assignment lease is carried');
		is(scalar @{ $team->{'mailbox'} }, 1, 'the team mailbox messages are carried');
		is($team->{'mailbox'}->[0]->{'type'}, 'join', 'mailbox message type is carried');
		is($team->{'mailbox'}->[0]->{'created_at'}, $now - 15, 'mailbox message time (seconds) becomes the carried created_at');
		is($teams_board->{'counts'}->{'teams'}, 1, 'the team count is carried');
		my $teams_moved = { %$teams_raw, teams => [ { %{ $teams_raw->{'teams'}->[0] }, leader => 'lead-2' } ] };
		isnt(&subs::intelligence_claim_board(raw => $teams_moved, now => $now, ttl => 100)->{'signature'}, $teams_board->{'signature'}, 'a team change changes the signature');
	}

	# --- team-system feedback on the Teams board ---
	{
		my $fb_raw = {
			ttl => 100,
			team_feedback => [
				{ id => '00000002', team => 'web1', from => 'worker-1', role => 'worker', kind => 'bug', root_job => '00000035', text => 'lease too short', created_at => $now - 5 },
				{ id => '00000001', team => '', from => 'lead-1', kind => 'suggestion', text => 'add a roster search', created_at => $now - 50 },
				{ id => '00000003', team => 'web1', from => 'lead-1', kind => 'workflow', status => 'addressed', job => '00000040', status_at => $now - 10, status_by => 'owner', text => 'already promoted', created_at => $now - 1 },
			],
		};
		my $fb_board = &subs::intelligence_claim_board(raw => $fb_raw, now => $now, ttl => 100);
		is(ref $fb_board->{'team_feedback'}, 'ARRAY', 'the board carries the team feedback');
		is(scalar @{ $fb_board->{'team_feedback'} }, 3, 'three feedback records are shaped');
		is($fb_board->{'team_feedback'}->[0]->{'id'}, '00000002', 'open feedback comes before addressed and newest first');
		is($fb_board->{'team_feedback'}->[0]->{'kind'}, 'bug', 'the feedback kind is carried');
		is($fb_board->{'team_feedback'}->[0]->{'status'}, 'open', 'a record without status defaults to open');
		is($fb_board->{'team_feedback'}->[0]->{'role'}, 'worker', 'the feedback author role is carried');
		is($fb_board->{'team_feedback'}->[0]->{'root_job'}, '00000035', 'the feedback root job is carried');
		is($fb_board->{'team_feedback'}->[0]->{'created_at'}, $now - 5, 'the feedback time is carried');
		is($fb_board->{'team_feedback'}->[2]->{'id'}, '00000003', 'addressed feedback sorts after open feedback');
		is($fb_board->{'team_feedback'}->[2]->{'status'}, 'addressed', 'the feedback status is carried');
		is($fb_board->{'team_feedback'}->[2]->{'job'}, '00000040', 'the linked feedback job is carried');
		is($fb_board->{'team_feedback'}->[2]->{'status_at'}, $now - 10, 'the feedback status time is carried');
		is($fb_board->{'team_feedback'}->[2]->{'status_by'}, 'owner', 'the feedback status author is carried');
		is($fb_board->{'counts'}->{'team_feedback'}, 3, 'the feedback count is carried');
		my $fb_moved = { %$fb_raw, team_feedback => [ { %{ $fb_raw->{'team_feedback'}->[0] }, text => 'changed' }, $fb_raw->{'team_feedback'}->[1] ] };
		isnt(&subs::intelligence_claim_board(raw => $fb_moved, now => $now, ttl => 100)->{'signature'}, $fb_board->{'signature'}, 'a feedback change changes the signature');
	}

	# --- peasantry pool on the merged Teams board ---
	{
		my $praw = {
			ttl => 100,
			peasants => [
				{
					agent => 'peasant-1', name => 'Dovetail', thread => 'th-1', host => 'box', character => 'squirrelly',
					model => '@box/qwen', model_reason => 'preferred', status => 'idle',
					parked_at => $now - 10, lease_ttl => 1800, lease_until => $now + 1790,
					last_seen => $now - 5, note => 'waiting for a team', caps => [ 'perl', 'js' ],
				},
			],
		};
		my $pboard = &subs::intelligence_claim_board(raw => $praw, now => $now, ttl => 100);
		is(ref $pboard->{'peasants'}, 'ARRAY', 'the board carries the peasantry pool');
		is(scalar @{ $pboard->{'peasants'} }, 1, 'one peasant is shaped');
		my $p = $pboard->{'peasants'}->[0];
		is($p->{'agent'}, 'peasant-1', 'the peasant agent is carried');
		is($p->{'name'}, 'Dovetail', 'the peasant human name is carried');
		is($p->{'character'}, 'squirrelly', 'the peasant character is carried');
		is($p->{'model'}, '@box/qwen', 'the peasant model chip is carried');
		is($p->{'model_reason'}, 'preferred', 'the model fallback reason is carried');
		is($p->{'status'}, 'idle', 'the peasant status is carried');
		is($p->{'lease_until'}, $now + 1790, 'the lease is carried');
		is($p->{'note'}, 'waiting for a team', 'the note is carried');
		is_deeply($p->{'caps'}, [ 'perl', 'js' ], 'the capabilities are carried');
		is($pboard->{'counts'}->{'peasants'}, 1, 'the peasant count is carried');
		my $pmoved = { %$praw, peasants => [ { %{ $praw->{'peasants'}->[0] }, status => 'reserved' } ] };
		isnt(&subs::intelligence_claim_board(raw => $pmoved, now => $now, ttl => 100)->{'signature'}, $pboard->{'signature'}, 'a peasantry change changes the signature');
		my $pleaders = &subs::intelligence_claim_board(raw => {
			ttl => 100,
			teams => [ { id => 'leadteam', leader => 'lead-x', members => {
				'lead-x' => { agent => 'lead-x', role => 'leader' },
				'worker-x' => { agent => 'worker-x', role => 'worker' },
			} } ],
			peasants => [
				{ agent => 'lead-x', status => 'idle' },
				{ agent => 'worker-x', status => 'busy' },
				{ agent => 'peasant-1', status => 'idle' },
			],
		}, now => $now, ttl => 100);
		is(scalar @{ $pleaders->{'peasants'} }, 2, 'a team leader is not shown in the peasantry pool');
		is(scalar(grep { ($_->{'agent'} // '') eq 'lead-x' } @{ $pleaders->{'peasants'} }), 0, 'the leader token is absent from the commons');
		is($pleaders->{'counts'}->{'peasants'}, 2, 'the peasant count excludes team leaders');
	}

	my $phases = &subs::intelligence_claim_board(raw => { ttl => 100, jobs => [
		{ id => '00000010', title => 'planning one', status => 'planning', labels => [], parent_id => undef, claim_id => undef, claimed_by => 'a', completed_by => undef },
		{ id => '00000011', title => 'done one', status => 'done', labels => [], parent_id => undef, claim_id => undef, claimed_by => 'a', completed_by => 'a' },
	] }, now => $now, ttl => 100);
	is($phases->{'jobs'}->[0]->{'status'}, 'planning', 'an in-progress phase is carried');
	is($phases->{'jobs'}->[1]->{'status'}, 'done', 'a completed job is carried');
	is($phases->{'jobs'}->[1]->{'completed_by'}, 'a', 'completed_by is carried');

	# The done tail is trimmed for the live payload, but progress counts every slice.
	my @done_kids = map {
		{ id => sprintf('00000%03d', 100 + $_), title => "done kid $_", status => 'done', labels => [], parent_id => '00000090', claim_id => undef, claimed_by => 'a', completed_by => 'a' }
	} (1 .. 45);
	my $big = &subs::intelligence_claim_board(raw => { ttl => 100, jobs => [
		{ id => '00000090', title => 'project', status => 'open', labels => [ 'roadmap' ], parent_id => undef, claim_id => undef, claimed_by => undef, completed_by => undef },
		{ id => '00000091', title => 'open kid', status => 'open', labels => [], parent_id => '00000090', claim_id => undef, claimed_by => undef, completed_by => undef },
		@done_kids,
	] }, now => $now, ttl => 100);
	is(scalar @{ $big->{'jobs'} }, 42, 'the done tail is still trimmed on the board');
	is_deeply([ @{ $big->{'job_progress'} }{qw(done total)} ], [ 45, 47 ], 'the board total counts every done job, not only the kept tail');
	is($big->{'job_progress'}->{'pct'}, 96, 'the board percentage is the actual done share');
	my ($root) = grep { ($_->{'id'} // '') eq '00000090' } @{ $big->{'jobs'} };
	is_deeply([ @{ $root->{'progress'} }{qw(done total pct)} ], [ 45, 47, 96 ], 'a project progress rollup counts all its slices');
}

# ---------------------------------------------------------------- role groups
{
	local *subs::db_query = sub {
		my ($sql) = @_;
		if ($sql =~ /group by role, provider/) {
			return FakeRows->new([
				{ role => 'chatbot_model',    provider => 'deepseek',   ti => 100, t_o => 50,  calls => 2, active_minutes => 1, sessions => 1, last_used => '2026-01-01 10:00' },
				{ role => 'coding_assistant', provider => 'cloudflare', ti => 200, t_o => 100, calls => 3, active_minutes => 2, sessions => 2, last_used => '2026-01-02 11:00' },
				{ role => 'help_assistant',   provider => 'deepseek',   ti => 10,  t_o => 5,   calls => 1, active_minutes => 1, sessions => 1, last_used => '2026-01-01 09:00' },
				{ role => 'visual_assistant', provider => 'deepseek',   ti => 20,  t_o => 10,  calls => 1, active_minutes => 1, sessions => 1, last_used => '2026-01-01 09:30' },
				{ role => 'eval_assistant',   provider => 'opencode',   ti => 40,  t_o => 20,  calls => 1, active_minutes => 1, sessions => 1, last_used => '2026-01-01 08:00' },
				{ role => 'music_assistant',  provider => 'ollama',     ti => 5,   t_o => 5,   calls => 1, active_minutes => 1, sessions => 1, last_used => '2026-01-01 07:00' },
				{ role => 'some_new_role',    provider => 'ollama',     ti => 1,   t_o => 1,   calls => 1, active_minutes => 1, sessions => 1, last_used => '2026-01-01 06:00' },
			]);
		}
		return FakeRows->new([]);
	};
	# The card's session count is the ledger's own run-of-calls arithmetic, not
	# the SQL row's hour count; stub that helper with the same shape the real one
	# returns (provider -> roles -> role).
	local *subs::ai_spend_sessions = sub {
		return { providers => {
			deepseek   => { roles => { chatbot_model => { sessions => 1, active_ms => 60000 }, help_assistant => { sessions => 1, active_ms => 60000 }, visual_assistant => { sessions => 1, active_ms => 60000 } } },
			cloudflare => { roles => { coding_assistant => { sessions => 2, active_ms => 120000 } } },
			opencode   => { roles => { eval_assistant => { sessions => 1, active_ms => 60000 } } },
			ollama     => { roles => { music_assistant => { sessions => 1, active_ms => 60000 }, some_new_role => { sessions => 1, active_ms => 60000 } } },
		} };
	};

	my $groups = &subs::intelligence_agents();
	is(ref $groups, 'ARRAY', 'intelligence_agents returns a list');
	my %by = map { $_->{'name'} => $_ } @{$groups};

	is($by{'Pen'}->{'tokens'}, 150, 'chatbot_model is Pen and its tokens add up');
	is($by{'Coding agent'}->{'tokens'}, 300, 'coding_assistant is the Coding agent');
	is($by{'Guide & associates'}->{'tokens'}, 45, 'help and visual assistants are Guide & associates');
	is($by{'Evaluations'}->{'tokens'}, 60, 'eval_assistant is Evaluations');
	is($by{'Other'}->{'tokens'}, 12, 'music and an unknown role fall into Other');
	is($by{'Pen'}->{'providers'}->{'deepseek'}, 150, 'the group keeps its provider mix');
	is($by{'Coding agent'}->{'sessions'}, 2, 'sessions are summed for the group');
	is($by{'Coding agent'}->{'last_used'}, '2026-01-02 11:00', 'the newest use is the group last used');
	is(scalar(keys %{$by{'Guide & associates'}->{'providers'}}), 1, 'providers are merged across the roles');
}

# ------------------------------------------------------- empty database is safe
{
	local *subs::db_query = sub { return FakeRows->new([]) };
	local *subs::ai_spend_sessions = sub { return { providers => {} } };
	local *subs::setting_grabber = sub { return undef };
	local *subs::evaluation_cadence = sub { return 'off' };
	local *subs::nightly_evaluation_days = sub { return [] };
	local *subs::minion_grabber = sub { return FakeMinion->new };
	local *subs::ai_house_budget_spent = sub { return 0 };
	local *subs::ai_balance_report = sub { return { rows => [] } };
	local *subs::ai_balance_chart = sub { return { series => [] } };

	my $summary = eval { &subs::intelligence_summary() };
	is($@, '', 'intelligence_summary survives an empty database');
	is($summary->{'today'}->{'tokens'}, 0, 'today reads zero');
	is($summary->{'week'}->{'tokens'}, 0, 'the week reads zero');
	is($summary->{'month'}->{'tokens'}, 0, 'the month reads zero');
	is($summary->{'budget'}->{'spent'}, 0, 'the purse reads zero');

	my $agents = eval { &subs::intelligence_agents() };
	is($@, '', 'intelligence_agents survives an empty database');
	ok(scalar(@{$agents}) >= 5, 'the five agent groups are still named');

	my $evaluations = eval { &subs::intelligence_evaluations() };
	is($@, '', 'intelligence_evaluations survives an empty database');
	my ($house) = grep { $_->{'scope'} eq '__president' } @{$evaluations};
	ok($house, 'the whole house is always a scope');
	is($house->{'tokens_7d'}, 0, 'an unasked scope reads zero tokens');

	my $providers = eval { &subs::intelligence_providers() };
	is($@, '', 'intelligence_providers survives an empty database');
	ok(ref $providers->{'rows'} eq 'ARRAY' && @{ $providers->{'rows'} } >= 6,
		'the known providers and the total are still rows');

	my $history = eval { &subs::intelligence_history('7d') };
	is($@, '', 'intelligence_history survives an empty database');
	is(scalar @{ $history->{'days'} }, 7, '7d still answers seven day rows');
	is($history->{'totals'}->{'tokens'}, 0, 'an empty range totals zero');

	my $recent = eval { &subs::intelligence_recent(5) };
	is($@, '', 'intelligence_recent survives an empty database');
	is_deeply($recent, [], 'no calls read as no rows');
}

# ---------------------------------------------- evaluation scopes and cadence
{
	my $now = &subs::rightNow();
	my $runs = encode_json([
		{ timestamp => $now - 3600 * 1000, machine => 'here', model => 'test-model', outcome => 'ran', tokens => 123 },
	]);
	local *subs::db_query = sub {
		my ($sql) = @_;
		if ($sql =~ /select distinct app from settings/) {
			return FakeRows->new([ { app => 'mail' }, { app => 'notes' } ]);
		}
		if ($sql =~ /from ai_spend where role = \? and app/) {
			return FakeRows->new([ { app => 'mail', t7 => 700, t30 => 3000 } ]);
		}
		return FakeRows->new([]);
	};
	local *subs::setting_grabber = sub {
		my ($args) = @_;
		return $runs if ($args->{'setting'} // '') eq 'evaluation_runs' && ($args->{'app'} // '') eq 'mail';
		return undef;
	};
	local *subs::evaluation_cadence = sub {
		my ($app) = @_;
		return 'daily' if $app eq 'mail';
		return 'each_run' if $app eq '__president';
		return 'off';
	};
	local *subs::nightly_evaluation_days = sub {
		my ($app) = @_;
		return [ 1, 3 ] if $app eq 'mail';
		return [];
	};
	local *subs::minion_grabber = sub {
		return FakeMinion->new([ { name => 'nightly_evaluation_mail', next_run => 1700000000 } ]);
	};

	my $rows = &subs::intelligence_evaluations();
	my %by = map { $_->{'scope'} => $_ } @{$rows};
	ok($by{'__president'} && $by{'__clothesline'} && $by{'mail'} && $by{'notes'}, 'every settings scope, the house and the rail are enumerated');
	is($rows->[0]->{'scope'}, '__president', 'the whole house is the first row');
	my @app_scopes = map { $_->{'scope'} } grep { $_->{'scope'} ne '__president' } @{$rows};
	is_deeply(\@app_scopes, [ '__clothesline', 'mail', 'notes' ], 'the rail then the app scopes alphabetically');
	is($by{'mail'}->{'cadence'}, 'daily', 'the cadence is read per scope');
	is_deeply($by{'mail'}->{'days'}, [ 1, 3 ], 'the daily weekdays are carried');
	is($by{'mail'}->{'tokens_30d'}, 3000, 'the scope token split comes from the eval ledger');
	is($by{'mail'}->{'runs_30d'}, 1, 'a thirty-day run is counted');
	is($by{'mail'}->{'avg_per_run'}, 3000, 'the average divides tokens by runs');
	is($by{'mail'}->{'last_run'}->{'outcome'}, 'ran', 'the last run outcome is read');
	is($by{'mail'}->{'last_run'}->{'tokens'}, 123, 'the last run token count is read');
	is($by{'mail'}->{'next_run'}, 1700000000, 'the queued next run comes from the one schedule read');
	is($by{'mail'}->{'state'}, 'active', 'a recent daily run is Active');
	is($by{'__president'}->{'state'}, 'on_demand', 'each_run is On demand');
	is($by{'notes'}->{'state'}, 'idle', 'an off scope with no run is Idle');
	is($by{'__clothesline'}->{'label'}, 'The clothesline', 'the rail is named for a person');
	is($by{'__clothesline'}->{'state'}, 'idle', 'an off rail review is Idle');
}
# ------------------------------------------------------- spreading the schedules
{
	local *subs::evaluation_cadence = sub {
		my ($app) = @_;
		my %c = (
			a_weekly => 'weekly', b_weekly => 'weekly', a_monthly => 'monthly',
			a_daily => 'daily', b_daily => 'daily', a_hourly => 'hourly', a_off => 'off',
		);
		return $c{$app} || 'off';
	};
	local *subs::db_query = sub {
		my ($sql) = @_;
		if ($sql =~ /select distinct app from settings where setting in/) {
			return FakeRows->new([ map { { app => $_ } } qw(a_weekly b_weekly a_monthly a_daily b_daily a_hourly a_off) ]);
		}
		if ($sql =~ /from settings where setting = 'evaluation_runs'/) {
			return FakeRows->new([ { app => 'a_daily', value => encode_json([ { tokens => 5000 } ]) } ]);
		}
		if ($sql =~ /from ai_spend/) {
			return FakeRows->new([
				{ app => 'a_weekly',  tokens => 900 },
				{ app => 'b_weekly',  tokens => 100 },
				{ app => 'a_monthly', tokens => 50 },
				{ app => 'b_daily',   tokens => 10 },
			]);
		}
		return FakeRows->new([]);
	};
	my (%set, @arranged);
	local *subs::setting_setter = sub {
		my ($args) = @_;
		$set{ $args->{'app'} }->{ $args->{'setting'} } = $args->{'value'};
		return 1;
	};
	local *subs::evaluation_schedule_arrange = sub { push @arranged, $_[0]; return 1 };

	my $result = &subs::intelligence_spread(1700000000000);
	is($result->{'spread'}, 6, 'off scopes are left out of the spread');
	is($set{'a_weekly'}->{'nightly_evaluation_days'}, 0, 'the heaviest weekly gets the first weekday');
	is($set{'b_weekly'}->{'nightly_evaluation_days'}, 1, 'the next weekly gets a different weekday');
	is($set{'a_monthly'}->{'evaluation_month_day'}, 1, 'a monthly gets a day of the month');
	isnt($set{'a_weekly'}->{'evaluation_run_minute'}, $set{'b_weekly'}->{'evaluation_run_minute'},
		'two scopes get different minutes');
	ok(!exists $set{'a_off'}, 'an off scope is not written');
	is(scalar @arranged, 6, 'every spread scope has its schedule rebuilt');
	ok(exists $set{'a_hourly'}->{'evaluation_run_minute'}, 'hourly scopes get their own minute');
	ok(exists $set{'a_daily'}->{'evaluation_run_hour'}, 'daily scopes get an hour');
	is($set{'a_daily'}->{'evaluation_run_minute'}, 0, 'a run-log weight orders the daily scope first');
	is($set{'b_daily'}->{'evaluation_run_minute'}, 13, 'and the next daily follows it');
}


# ------------------------------------------------------------ history and fallback
{
	my $today = localtime()->strftime('%Y-%m-%d');
	my $older = localtime(time - 3 * 86400)->strftime('%Y-%m-%d');
	local *subs::db_query = sub {
		my ($sql, $since) = @_;
		$since = '' unless defined $since;
		if ($sql =~ /from ai_spend_daily/) {
			return FakeRows->new([ { day => $today, app => 'notes', provider => 'deepseek', tokens => 1000, calls => 5 } ])
				if $today ge $since;
		}
		if ($sql =~ /from ai_budget/) {
			return FakeRows->new([ { day => $older, tokens => 500 } ])
				if $older ge $since;
		}
		return FakeRows->new([]);
	};

	my $week = &subs::intelligence_history('7d');
	is(scalar @{ $week->{'days'} }, 7, '7d has seven days');
	my ($today_row) = grep { $_->{'day'} eq $today } @{ $week->{'days'} };
	is($today_row->{'tokens'}, 1000, 'the daily rollup is read');
	is($today_row->{'calls'}, 5, 'the daily rollup carries calls');
	is($today_row->{'top_agent'}, 'notes', 'the top agent is the day\'s app');
	is($today_row->{'top_provider'}, 'deepseek', 'the top provider is the day\'s provider');
	is($today_row->{'source'}, 'daily', 'a rollup day is marked daily');
	my ($older_row) = grep { $_->{'day'} eq $older } @{ $week->{'days'} };
	is($older_row->{'tokens'}, 500, 'a day the rollup omits falls back to ai_budget');
	is($older_row->{'source'}, 'budget', 'the fallback day is marked budget');
	is($week->{'totals'}->{'tokens'}, 1500, 'the range total adds both sources');
	is($week->{'range'}, '7d', 'the range is echoed');

	my $month = &subs::intelligence_history('30d');
	is(scalar @{ $month->{'days'} }, 30, '30d has thirty days');
	my $short = &subs::intelligence_history('24h');
	is(scalar @{ $short->{'days'} }, 2, '24h spans today and yesterday at daily granularity');
	my $unknown = &subs::intelligence_history('bogus');
	is($unknown->{'range'}, '7d', 'an unknown range falls back to 7d');
}

# --------------------------------------------------------------- web wiring
{
	my $routes = read_file("$FindBin::Bin/../lib/JawnOS/Routes/manager_intelligence.pm");
	like($routes, qr/\[\s*92001\s*,\s*'get'\s*,\s*'\/manager\/intelligence'\s*,\s*'action_92001'\s*\]/,
		'the intelligence route is 92001 GET /manager/intelligence');
	like($routes, qr/\[\s*92002\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/cadence'\s*,\s*'action_92002'\s*\]/,
		'the cadence change is 92002 POST /manager/intelligence/cadence');
	my $controller = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_intelligence.pm");
	like($controller, qr/sub\s+action_92001\b/, 'the controller defines action_92001');
	like($controller, qr/sub\s+action_92002\b/, 'the controller defines the cadence action');
	like($routes, qr/\[\s*92003\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/spread'\s*,\s*'action_92003'\s*\]/,
		'the spread is 92003 POST /manager/intelligence/spread');
	like($controller, qr/sub\s+action_92003\b/, 'the controller defines the spread action');
	like($routes, qr/\[\s*92005\s*,\s*'get'\s*,\s*'\/manager\/intelligence\/cost_period'\s*,\s*'action_92005'\s*\]/,
		'the Cost chart period is 92005 GET /manager/intelligence/cost_period');
	like($controller, qr/sub\s+action_92005\b/, 'the controller defines the Cost period action');
	like($routes, qr/\[\s*92006\s*,\s*'get'\s*,\s*'\/manager\/intelligence\/section'\s*,\s*'action_92006'\s*\]/,
		'one pill is fetched by 92006 GET /manager/intelligence/section');
	like($controller, qr/sub\s+action_92006\b/, 'the controller defines the section action');
	like($routes, qr/\[\s*92007\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/balance_source'\s*,\s*'action_92007'\s*\]/,
		'Ollama\'s balance source is 92007 POST /manager/intelligence/balance_source');
	like($controller, qr/sub\s+action_92007\b/, 'the controller defines the balance source action');
	like($controller, qr/ai_ollama_source/, 'the balance source is the shared house setting');
	like($controller, qr/ai_balance_capture/, 'choosing the source captures the house balance');
	unlike($controller, qr/ai_balance_refresh/, 'the source change no longer runs the old per-caller refresh');
	like($controller, qr/ai_balance\s*=>\s*eval \{ &subs::ai_balance_report\(\) \}/,
		'the window is given the cached provider balances');
	like($routes, qr/\[\s*92010\s*,\s*'get'\s*,\s*'\/manager\/intelligence\/claims'\s*,\s*'action_92010'\s*\]/,
		'the claim board live refresh is 92010 GET /manager/intelligence/claims');
	like($controller, qr/sub\s+action_92010\b/, 'the controller defines the claim board refresh action');
	like($controller, qr/intelligence_claim_board\(live => 1, prefer_cache => 1\)/,
		'the Agents pill prefers the relayed board and only falls back to the coding host');
	like($controller, qr/\$c->param\('sig'\)/, 'the refresh action reads the signature the pane already holds');
	like($controller, qr/changed => 0/, 'a matching signature answers unchanged without rendering');
	like($controller, qr/_claim_board_html/, 'a rendered board is cached by its signature');
	like($routes, qr/\[\s*92013\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims_peer'\s*,\s*'action_92013'\s*\]/,
		'the remote claim board push is 92013 POST /manager/intelligence/claims_peer');
	like($controller, qr/sub\s+action_92013\b/, 'the controller defines the claim board peer push action');
	like($routes, qr/\[\s*92014\s*,\s*'get'\s*,\s*'\/manager\/intelligence\/claims_source'\s*,\s*'action_92014'\s*\]/,
		'the claim board source read is 92014 GET /manager/intelligence/claims_source');
	like($controller, qr/sub\s+action_92014\b/, 'the controller defines the claim board source action');
	like($controller, qr/apps\/intelligence\/claim_board/, 'the refresh action renders the claim board partial');
	like($routes, qr/\[\s*92015\s*,\s*'get'\s*,\s*'\/manager\/intelligence\/claims\/job'\s*,\s*'action_92015'\s*\]/,
		'one roadmap job detail is 92015 GET /manager/intelligence/claims/job');
	like($controller, qr/sub\s+action_92015\b/, 'the controller defines the job detail action');
	like($controller, qr/intelligence_claim_job\(\$id\)/, 'the job detail action reads one job');
	like($controller, qr/apps\/intelligence\/claim_job/, 'the job detail action renders its partial');
	like($routes, qr/\[\s*92016\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/decompose'\s*,\s*'action_92016'\s*\]/,
		'model decomposition is 92016 POST /manager/intelligence/claims/decompose');
	like($controller, qr/sub\s+action_92016\b/, 'the controller defines the decomposition preview action');
	like($controller, qr/intelligence_claim_job_decompose\(\$id/, 'the preview action calls the decomposition domain');
	like($routes, qr/\[\s*92017\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/decompose\/accept'\s*,\s*'action_92017'\s*\]/,
		'accepting a preview is 92017 POST /manager/intelligence/claims/decompose/accept');
	like($controller, qr/sub\s+action_92017\b/, 'the controller defines the decomposition accept action');
	like($controller, qr/intelligence_claim_slices_post\(\$id, \$slices/, 'the accept action posts through the domain');
	like($routes, qr/\[\s*92018\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/prompt'\s*,\s*'action_92018'\s*\]/,
		'building a prompt is 92018 POST /manager/intelligence/claims/prompt');
	like($controller, qr/sub\s+action_92018\b/, 'the controller defines the prompt builder action');
	like($controller, qr/intelligence_claim_prompt\(\$id\)/, 'the prompt action calls the prompt domain');
	like($routes, qr/\[\s*92019\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/thread'\s*,\s*'action_92019'\s*\]/,
		'starting a thread is 92019 POST /manager/intelligence/claims/thread');
	like($controller, qr/sub\s+action_92019\b/, 'the controller defines the thread start action');
	like($controller, qr/intelligence_claim_thread_start\(\$id, %opts\)/, 'the thread action calls the thread domain');
	like($routes, qr/\[\s*92020\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/ready'\s*,\s*'action_92020'\s*\]/,
		'listing ready slices is 92020 POST /manager/intelligence/claims/ready');
	like($controller, qr/sub\s+action_92020\b/, 'the controller defines the ready slices action');
	like($controller, qr/intelligence_claim_ready_slices\(\$id\)/, 'the ready action calls the ready domain');
	like($routes, qr/\[\s*92021\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/ready\/start'\s*,\s*'action_92021'\s*\]/,
		'starting ready slices is 92021 POST /manager/intelligence/claims/ready/start');
	like($controller, qr/sub\s+action_92021\b/, 'the controller defines the ready start action');
	like($controller, qr/intelligence_claim_ready_start\(\$id, \$slices/, 'the ready start action calls the ready start domain');
	like($controller, qr/intelligence_spread\(\)/, 'the spread action calls the domain spread');
	like($controller, qr/evaluation_cadence_apply\(\$app, \$cadence\)/, 'the cadence action uses the schedule arranger');
	like($controller, qr/nightly_evaluation_days/, 'the cadence action saves the weekdays');
	like($controller, qr/intel\s*=>\s*\$data/, 'the panels use a non-reserved stash name');
	unlike($controller, qr/render_to_string\([^;]*data\s*=>\s*\$data/s,
		'the panels are not passed as Mojo response data');
	like($controller, qr/app\s*=>\s*'intelligence'/, 'the controller opens the intelligence window');
	my $names = read_file("$FindBin::Bin/../lib/JawnOS/Routes.pm");
	like($names, qr/\bmanager_intelligence\b/, 'the route module is registered in @NAMES');

	my $domain = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Intelligence.pm");
	like($domain, qr/setting like 'evaluation%'/, 'the scope list includes every app with an evaluation setting');

	my $tpl = read_file("$FindBin::Bin/../templates/apps/intelligence.html.ep");
	my $shell = $tpl;
	$tpl .= read_file("$FindBin::Bin/../templates/apps/intelligence/$_.html.ep")
		for qw(overview agents evaluations providers rules history);
	like($shell, qr/\$only_section/, 'the window can draw one pill alone for the section route');
	like($shell, qr/foreach my \$s \(\@sections\)/, 'the window draws a shell for every pill and fills only the open one');
	like($tpl, qr/ref \$intel eq 'HASH'/, 'the template reads the intel stash');
	like($tpl, qr/display:flex; flex-wrap:nowrap; overflow-x:auto; overflow-y:hidden; white-space:nowrap/,
		'the pill row scrolls sideways and never wraps');
	like($tpl, qr/border-radius:999px/, 'the pills are rounded');
	like($tpl, qr/flex:1 1 auto; min-height:0; overflow-y:auto/, 'a panel fills the window and scrolls');
	for my $section (qw(overview agents evaluations providers cost rules history)) {
		like($tpl, qr/data-section="$section"/, "the $section panel is present");
	}
	like($tpl, qr/include\('apps\/intelligence\/cost'/, 'the Cost pill renders the moved balances');
	like($tpl, qr/data-eval-filter="active"/, 'the evaluation filter pills are present');
	like($tpl, qr/data-history-range="7d"/, 'the history range pills are present');
	like($tpl, qr/class="intelligence_cadence" data-scope=/, 'each evaluation row carries an editable cadence picker');
	like($tpl, qr/class="intelligence_days_button"/, 'each evaluation row carries an editable weekday dropdown');
	like($tpl, qr/data-day-labels=/, 'the weekday dropdown carries the translated day names');
	like($tpl, qr/class="intelligence_sort"[^>]*data-sort-type="num"/, 'the evaluation columns are sortable');
	like($tpl, qr/data-sort-key="next"/, 'the sortable headers have stable keys');
	like($tpl, qr/data-every-day=/, 'the weekday dropdown has an Every day label');
	like($tpl, qr/class="intelligence_spread_button"/, 'the evaluations carry the Spread button');
	like($tpl, qr/class="intelligence_days_cell"/, 'the weekday cell stays in the table so columns line up');
	like($tpl, qr/class="intelligence_days_none"/, 'a scope without weekdays shows a dash');
	like($tpl, qr/include 'configure\/currency_amount'/, 'the provider balance reuses the currency picker');
	like($tpl, qr/balance_last_known/, 'a provider balance that could not be read is marked last known');
	like($domain, qr/stale\s*=>\s*\$b->\{'stale'\}/, 'the Providers pill carries the stale flag the capture leaves');
	like($tpl, qr/intelligence_history_ranges \{[^}]*overflow-x: auto/, 'the filter and history pill rows scroll sideways');
	like($tpl, qr/class="intelligence_next_run" data-scope=/, 'the row names the next-run span the picker updates');

	my $js = read_file("$FindBin::Bin/../public/js/manager/intelligence.js");
	like($js, qr/function\s+intelligenceOpener\b/, 'the lazy entry function exists');
	like($js, qr/localStorage\.setItem\(intelligenceSectionKey/, 'the section pill is remembered');
	like($js, qr/localStorage\.setItem\(intelligenceHistoryKey/, 'the history range is remembered');
	like($js, qr/url:\s*'\/manager\/intelligence\/cadence'/, 'the cadence picker posts to the app route');
	like($js, qr/payload\.days/, 'the weekday picker sends days in the cadence request');
	like($js, qr/function intelligenceDaysOpen/, 'the weekday picker opens a multiselect menu');
	like($js, qr/function intelligenceSort/, 'a clicked evaluation column sorts the table');
	like($js, qr/intelligenceSortKey/, 'the evaluation sort is remembered');
	like($js, qr/function intelligenceSpreadNoteShow/, 'the spread answer is shown after the refresh');
	like($js, qr/intelligenceEveryDayLabel/, 'the weekday trigger says Every day');
	like($js, qr/currency_picker/, 'the Intelligence window converts a picked currency');
	like($js, qr/jawnosBalanceWindowRestore/, 'the Cost pill restores the chart window it was left on');
	like($js, qr/settingSetter\(\{ app: '__president', setting: 'guide_rules'/, 'the Rules lists save through the shared setting writer');
	like($js, qr/url:\s*'\/manager\/intelligence\/section'/, 'a pressed pill fetches only its own section');
	like($js, qr/function intelligenceSectionLoad/, 'a pill is loaded from the section route');
	like($js, qr/cache:\s*false/, 'a reload is not answered from the browser cache');
	like($js, qr/section: section/, 'the opener names the pill a person left open');
	like($js, qr/intelligenceSectionLoad\(name\)/, 'pressing the pill already open reloads it');
	unlike($js, qr{/manager/intelligence/claims}, 'the Intelligence app no longer polls the claim board route');
	unlike($js, qr/function intelligenceClaimBoardWatch/, 'the claim board poll is removed from Intelligence');
	unlike($js, qr/function intelligenceClaimBoardRefresh/, 'the board refresh is removed from Intelligence');
	unlike($js, qr/data-signature/, 'the signature swap is removed from Intelligence');
	unlike($js, qr/box\.html\(response\.html\)/, 'the in-place chart swap is removed from Intelligence');
	unlike($js, qr/intelligenceClaimBoardWatch\(name\)/, 'switching pills no longer controls a claim board poll');
	like($js, qr/function intelligenceBalancePushed/, 'a fresh balance push redraws an open Cost pill');
	like($js, qr/intelligenceSectionActive\(\) !== 'cost'/, 'but only when Cost is the section on screen');
	like($js, qr/function intelligenceBalanceView/, 'and remembers the currency and period it replaced');
	like($js, qr/function intelligenceBalanceViewRestore/, 'putting them back after the redraw');
	like($js, qr/jawnosBalancePeriodLoad\(this, period.window, period.offset\)/, 'replaying a stepped-back period');
	my $wsjs = read_file("$FindBin::Bin/../public/js/manager/websocket/01_message_handler.js");
	like($wsjs, qr/data\['ai_balance_at'\]/, 'the socket dispatcher recognises a balance push');
	like($wsjs, qr/intelligenceBalancePushed\(/, 'and hands it to the Intelligence app');

	my $cost = read_file("$FindBin::Bin/../templates/apps/intelligence/cost.html.ep");
	like($cost, qr/intelligence_scroll/, 'the balances table scrolls on a narrow window');
	like($cost, qr/balance_chart/, 'the chart moved with the table');
	like($cost, qr/include 'apps\/intelligence\/cost_plot'/, 'each window is drawn from the moved plot partial');
	like($cost, qr/setting="ai_alert_hour"/, 'the balance alerts moved too');
	like($cost, qr/setting_grabber\(\{ app => '__president', setting => 'ai_balance_provider', device => 'all' \}\)/, 'the chart reads the account it was left on');
	like($cost, qr/\@provider_order/, 'the provider options are ordered');
	like($cost, qr/selected/, 'and the remembered account is selected');
	like($cost, qr/intelligence_ollama_source/, 'the Ollama row carries the local or cloud source picker');
	like($cost, qr/ai_ollama_balance_source\(\$balance_report\)/, 'the source picker follows the choice carried on the reading');
	like($cost, qr/option value="cloud"/, 'the picker offers the ollama.com balance');
	like($cost, qr/balance_last_known/, 'a balance that could not be read is marked as the last known one');
	like($cost, qr/\$b->\{'stale'\}/, 'the table reads the stale flag the capture leaves');
	like($cost, qr/\$b->\{'known_at'\}/, 'and reads when that last balance was taken');
	like($js, qr{url: '/manager/intelligence/balance_source'}, 'the source picker posts to the balance source route');
	my $costplot = read_file("$FindBin::Bin/../templates/apps/intelligence/cost_plot.html.ep");
	like($costplot, qr/class="balance_plot" window=/, 'the plot names its window');
	like($costplot, qr/ai_balance_runway_words/, 'the runway reads in words');
	like($costplot, qr/ai_balance_runway_at_label/, 'and names when it would run out');
	my $curjs = read_file("$FindBin::Bin/../public/js/manager/configure/04_currency_backup.js");
	like($curjs, qr/setting: 'ai_balance_provider'/, 'the provider pick saves the chosen account');
	like($curjs, qr/device: 'all'/, 'as a house setting for every device');
	my $cfgjs = read_file("$FindBin::Bin/../public/js/manager/configure/03_platform_misc.js");
	like($cfgjs, qr{url: '/manager/intelligence/cost_period'}, 'the period arrows ask the Intelligence route');
	like($cfgjs, qr/function jawnosBalancePeriodLoad/, 'the period loader is shared by the arrows and the live redraw');
	like($cfgjs, qr/jawnosBalancePeriodLoad\(series, win, offset\)/, 'the arrows step through it');
	unlike($cfgjs, qr/jawnosBalanceWindowRestore\(c\[0\]\)/, 'the Sys panel no longer restores a chart it does not draw');

	my $menu = read_file("$FindBin::Bin/../templates/start_menu/start_menu.html.ep");
	like($menu, qr/id="intelligence_toggle"/, 'the start menu carries the intelligence icon');
	my $maps = read_file("$FindBin::Bin/../lib/JawnOS/Manager/Core1_tables_hooks.pm");
	like($maps, qr/intelligence\s*=>\s*\[qw\([^)]*\/js\/manager\/intelligence\.js/, 'the app script is lazy');
	like($maps, qr/intelligence\s*=>\s*\[qw\(intelligenceOpener\)\]/, 'the entry stub is declared');
	like($maps, qr/intelligence_toggle\s*=>\s*'intelligence'/, 'the first click is routed to the app');
}

# A person's manual change of the Ollama source is itself a real reading: the
# action captures it as the house reading (written to the shared, synced row),
# never the old per-caller refresh. Stub the house setting, the capture and the
# report so this holds without a database or a provider.
{
	require "$FindBin::Bin/../lib/JawnOS/Controller/manager_intelligence.pm";
	my ($captured, $refreshed) = (0, 0);
	no warnings 'redefine';
	local *subs::setting_setter    = sub { return 1 };
	local *subs::setting_grabber   = sub { return 'cloud' };
	local *subs::ai_balance_capture = sub { $captured++; return 1 };
	local *subs::ai_balance_refresh = sub { $refreshed++; return 1 };
	local *subs::ai_balance_report  = sub { return { at => '2026-01-01T00:00:00Z' } };
	local *subs::ui = sub { my ($t) = @_; return defined $t ? $t : '' };

	my $c = FakeSourceController->new({ source => 'cloud' });
	Manager::action_92007($c);
	ok($captured, 'choosing the source captures the balance as the house reading');
	is($refreshed, 0, 'and never runs the old per-caller refresh');
	is($c->{'json'}{'ok'}, 1, 'the source change answers ok');
	is($c->{'json'}{'source'}, 'cloud', 'and echoes the chosen source');
	is($c->{'json'}{'at'}, '2026-01-01T00:00:00Z', 'with the report timestamp');
}

# ------------------------------------------------------------------ the icon
{
	my $fallback = "$FindBin::Bin/../public/icons/intelligence.svg";
	ok(-s $fallback, 'the stable fallback icon exists');
	opendir(my $dh, "$FindBin::Bin/../public/icons/sets") or die $!;
	my @sets = sort grep { /^(?!\.\.?$)/ && -d "$FindBin::Bin/../public/icons/sets/$_" } readdir($dh);
	closedir $dh;
	is(scalar(@sets), 32, 'sixteen styles in a light and a dark cut');
	my @missing = grep { !-s "$FindBin::Bin/../public/icons/sets/$_/intelligence.svg" } @sets;
	is_deeply(\@missing, [], 'every icon set draws intelligence');
}

# ------------------------------------------------------- the pills are lazy
# Opening the window draws only the pill a person left open, and pressing a pill
# asks the server for that pill alone. A stub include records what the template
# would have rendered, so this holds without a live controller.
{
	my $mt = Mojo::Template->new(vars => 1, auto_escape => 1);
	my $ns = $mt->namespace;
	my @included;
	no warnings 'redefine';
	no strict 'refs';
	local *subs::ui = sub { my ($t) = @_; return defined $t ? $t : ''; };
	local *subs::format_name = sub { my ($n) = @_; return defined $n ? $n : ''; };
	local *subs::lang = sub { my ($k) = @_; return defined $k ? $k : ''; };
	local *{"${ns}::include"} = sub { my ($name) = @_; push @included, $name; return "[$name]"; };
	my $src = read_file("$FindBin::Bin/../templates/apps/intelligence.html.ep");

	my $only = eval { $mt->render($src, { intel => {}, only_section => 'agents', active_section => '' }) };
	is($@, '', 'the section route renders one pill');
	like($only, qr/\[apps\/intelligence\/agents\]/, 'and draws the pill that was asked for');
	unlike($only, qr/\[apps\/intelligence\/overview\]/, 'without drawing another pill');
	unlike($only, qr/<div id="intelligence"/, 'and without the window chrome');
	is(scalar @included, 1, 'one partial is asked for');
	@included = ();

	my $full = eval { $mt->render($src, { intel => {}, active_section => 'rules', only_section => '' }) };
	is($@, '', 'the full window renders');
	like($full, qr/<div id="intelligence"/, 'the full window carries its chrome');
	like($full, qr/\[apps\/intelligence\/rules\]/, 'the open pill is drawn');
	unlike($full, qr/\[apps\/intelligence\/overview\]/, 'a closed pill is not drawn');
	is(scalar @included, 1, 'opening the window asks for one partial only');
}

# ---- codebase growth --------------------------------------------------------
# The Cost pill carries the authored line count as a metric: a synced history
# the balance reader samples, a line, and a bar per clock unit for the net
# change. The chart is its own partial so the pill stays readable.
{
	my $cost = read_file("$FindBin::Bin/../templates/apps/intelligence/cost.html.ep");
	like $cost, qr/include 'apps\/intelligence\/code_chart'/, 'Cost includes the growth chart';
	like $cost, qr/ai_code_chart\(\$balance_report\)/, 'with the count history it already holds';
	my $partial = read_file("$FindBin::Bin/../templates/apps/intelligence/code_chart.html.ep");
	like $partial, qr/Codebase growth/, 'the card names the metric';
	like $partial, qr/balance_window/, 'and offers the balance chart\'s window buttons';
	like $partial, qr/ai_code_bars\(\$bars/, 'drawing a bar per bucket';
	like $partial, qr/ai_balance_sparkline/, 'under the count\'s line';
	like $partial, qr/lines per day/, 'and naming the pace';

	my $ai3 = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Ai3.pm");
	like $ai3, qr/sub ai_code_capture/, 'the domain counts the checkout';
	like $ai3, qr/sub ai_code_refresh/, 'on the elected balance reader';
	like $ai3, qr/sub ai_code_chart/, 'and shapes the chart';
	my $loader = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Loader.pm");
	like $loader, qr/\bai_code_refresh\b/, 'the loader maps the sampler';
	like $loader, qr/\bai_code_chart\b/, 'and the chart';
	my $help = read_file("$FindBin::Bin/../perl/help/topics_apps.pl");
	like $help, qr/Codebase growth/, 'the help topic names the metric';
	like $help, qr/templates\/apps\/intelligence\/code_chart\.html\.ep/, 'and claims its template';
}

# ---- the claim board in Agents ----------------------------------------------
# The Agents pill carries the shared claim board as a live chart. The script
# stays the owner of the board's rules; the domain shapes its JSON, the pill
# renders the bars (the board is now reused by the IDE's Claims mode).
{
	my $agents = read_file("$FindBin::Bin/../templates/apps/intelligence/agents.html.ep");
	unlike $agents, qr/claim_board/, 'Agents no longer includes the claim board partial';
	unlike $agents, qr/intelligence_claim_board/, 'the board container is gone from Agents';
	my $partial = read_file("$FindBin::Bin/../templates/apps/intelligence/claim_board.html.ep");
	like $partial, qr/Claim board/, 'the chart is named';
	like $partial, qr/claim_chart/, 'the chart body exists';
	like $partial, qr/claim_bar.*width:/, 'each claim draws its age bar';
	like $partial, qr/Overlap/, 'an overlapping claim is called out';
	like $partial, qr/Stale claims/, 'stale claims are listed apart';
	like $partial, qr/claim_progress_project/, 'jobs roll up into project progress cards';
	like $partial, qr/claim_progress_bar/, 'each project draws a progress bar';
	like $partial, qr/claim_progress_summary/, 'the report totals every job';
	like $partial, qr/claim_progress_node/, 'slices render as progress rows';
	like $partial, qr/claim_progress_menu_btn/, 'each project and slice has a menu button';
	like $partial, qr/claim_job_status/, 'job rows carry status classes';
	like $partial, qr/ide_claim_pill/, 'the claims pane has a pill row';
	like $partial, qr/data-claim-pill="progress"/, 'the Progress pill exists';
	like $partial, qr/data-claim-pill="claims"/, 'the Claims pill exists';
	like $partial, qr/data-claim-pill="claims".*?ide_claim_pill_count.*?\@\{\$active\}/, 'the Claims pill shows the number of active claims running now';
	like $partial, qr/data-claim-pill="teams"/, 'the Teams pill exists';
	like $partial, qr/data-claim-panel="progress"/, 'the Progress panel exists';
	like $partial, qr/data-claim-panel="claims"/, 'the Claims panel exists';
	unlike $partial, qr/data-claim-pill="roadmap"/, 'the old Roadmap pill is gone';
	unlike $partial, qr/data-claim-pill="graph"/, 'the old Graph pill is gone';
	unlike $partial, qr/data-claim-pill="audit"/, 'the old Audit pill is gone';
	like $partial, qr/ide_claim_vote/, 'each job has thumbs up/down controls';
	like $partial, qr/data-vote="up"/, 'the thumb-up control is named';
	like $partial, qr/data-vote="down"/, 'the thumb-down control is named';
	like $partial, qr/ide_claim_trash/, 'each job has a trash can control';
	like $partial, qr/Remove this job/, 'the trash can names its action';
	like $partial, qr/refreshed.*expires/s, 'the bars name their axis';
	my $domain = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Intelligence.pm");
	like $domain, qr/sub intelligence_claim_board/, 'the domain defines the claim board reader';
	like $domain, qr/agent_claim\.pl.*list.*--json/s, 'it reads the claim script\'s JSON answer';
	like $domain, qr/agent_jobs\.pl.*list.*--json/s, 'it reads the persistent job board JSON';
	like $domain, qr/\[A-Za-z0-9_\.-\]\+\[\.\]json/, 'the board reads named team rosters such as web';
	like $domain, qr/\$_claim_token/, 'and digests the claim files as a cheap change signal';
	my $loader = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Loader.pm");
	like $loader, qr/\bintelligence_claim_board\b/, 'the loader maps the claim board reader';
	like $domain, qr/sub intelligence_claim_job_vote/, 'the domain defines the job vote';
	like $domain, qr/sub intelligence_claim_job_delete/, 'the domain defines the job delete';
	like $domain, qr/\$_jobs_token/, 'the board cache also watches the job files';
	like $loader, qr/\bintelligence_claim_job_vote\b/, 'the loader maps the job vote';
	like $loader, qr/\bintelligence_claim_job_delete\b/, 'the loader maps the job delete';
	like($domain, qr/sub\s+intelligence_claim_job\b/, 'the domain defines the job detail reader');
	like($domain, qr/'tree'.*'--id'.*'--json'/s, 'the job detail reader asks the script for the bounded tree');
	like($loader, qr/\bintelligence_claim_job\b/, 'the loader maps the job detail reader');
	like($domain, qr/sub\s+intelligence_claim_job_decompose\b/, 'the domain defines the decomposition preview');
	like($domain, qr/sub\s+intelligence_claim_slices_parse\b/, 'the domain defines strict slice parsing');
	like($domain, qr/sub\s+intelligence_claim_slices_validate\b/, 'the domain validates proposed slices');
	like($domain, qr/sub\s+intelligence_claim_slices_post\b/, 'the domain posts approved slices');
	like($domain, qr/ai_chat_role\('coding_assistant'/, 'the decomposition calls the coding-assistant role');
	like($loader, qr/\bintelligence_claim_job_decompose\b/, 'the loader maps the decomposition preview');
	like($loader, qr/\bintelligence_claim_slices_post\b/, 'the loader maps the accept posting');
	like($domain, qr/sub\s+intelligence_claim_prompt\b/, 'the domain defines the prompt builder');
	like($domain, qr/sub\s+intelligence_claim_thread_start\b/, 'the domain defines the thread start');
	like($domain, qr/coding_run_enqueue/, 'the thread start uses the coding enqueue path');
	like($domain, qr/agent_host_forward/, 'the thread start forwards a peer host');
	like($loader, qr/\bintelligence_claim_prompt\b/, 'the loader maps the prompt builder');
	like($loader, qr/\bintelligence_claim_thread_start\b/, 'the loader maps the thread start');
	like($domain, qr/sub\s+intelligence_claim_slice_gate\b/, 'the domain defines the slice gate');
	like($domain, qr/sub\s+intelligence_claim_ready_slices\b/, 'the domain lists ready slices');
	like($domain, qr/sub\s+intelligence_claim_ready_start\b/, 'the domain starts selected ready slices');
	like($loader, qr/\bintelligence_claim_slice_gate\b/, 'the loader maps the slice gate');
	like($loader, qr/\bintelligence_claim_ready_slices\b/, 'the loader maps ready slices');
	like($loader, qr/\bintelligence_claim_ready_start\b/, 'the loader maps ready start');
	my $detail_tpl = read_file("$FindBin::Bin/../templates/apps/intelligence/claim_job.html.ep");
	like($detail_tpl, qr/claim_job_detail_inner/, 'the job detail partial renders its inner panel');
	like($detail_tpl, qr/Done when/, 'the detail partial names acceptance');
	like($detail_tpl, qr/Verify/, 'the detail partial lists verify commands');
	like($detail_tpl, qr/include 'apps\/intelligence\/claim_job_node'/, 'the detail partial walks the slice tree');
	like($detail_tpl, qr/claim_job_ancestor/, 'the detail partial offers ancestor navigation');
	like($detail_tpl, qr/claim_job_decompose/, 'the detail partial offers Break into slices');
	like($detail_tpl, qr/claim_job_proposal/, 'the detail partial carries the proposal container');
	like($detail_tpl, qr/claim_job_cols/, 'the detail partial splits the modal into Slices and Details columns');
	like($detail_tpl, qr/claim_job_phase_band/, 'the detail partial groups the slices by phase');
	like($detail_tpl, qr/claim_job_filter_chip/, 'the Slices column filters slices by status');
	like($detail_tpl, qr/data-slice-filter="active"/, 'the slice filter has an In progress chip');
	like($detail_tpl, qr/data-slice-filter="open"/, 'the slice filter has an Open chip');
	like($detail_tpl, qr/data-slice-filter="done"/, 'the slice filter has a Done chip');
	like($detail_tpl, qr/claim_job_facts/, 'the detail partial lists the facts in a Details column');
	like($detail_tpl, qr/claim_job_prompt_open/, 'the detail partial offers Make prompt');
	like($detail_tpl, qr/claim_job_thread_panel/, 'the detail partial carries the prompt panel');
	like($detail_tpl, qr/claim_job_thread_start/, 'the prompt panel offers Start thread');
	like($detail_tpl, qr/claim_job_thread_open/, 'the detail partial offers Open thread when a thread exists');
	like($detail_tpl, qr/claim_job_ready_open/, 'the detail partial offers Start ready slices');
	like($detail_tpl, qr/claim_job_ready/, 'the detail partial carries the ready container');
	my $node_tpl = read_file("$FindBin::Bin/../templates/apps/intelligence/claim_job_node.html.ep");
	like($node_tpl, qr/claim_slice_open/, 'a slice node opens its own detail');
	like($node_tpl, qr/claim_slice_order/, 'a slice node carries its slice order');
	like($node_tpl, qr/data-phase=/, 'a slice node carries its phase for the modal filter');
	like($node_tpl, qr/include 'apps\/intelligence\/claim_job_node'/, 'slice nodes recurse for children');
	my $proposal_tpl = read_file("$FindBin::Bin/../templates/apps/intelligence/claim_job_proposal.html.ep");
	like($proposal_tpl, qr/claim_proposal_check/, 'the proposal renders tick-boxes');
	like($proposal_tpl, qr/claim_proposal_accept/, 'the proposal has an accept button');
	like($proposal_tpl, qr/claim_proposal_cancel/, 'the proposal has a cancel button');
	my $ready_tpl = read_file("$FindBin::Bin/../templates/apps/intelligence/claim_job_ready.html.ep");
	like($ready_tpl, qr/claim_ready_check/, 'the ready template tick-boxes each slice');
	like($ready_tpl, qr/claim_ready_prompt/, 'the ready template shows an editable prompt per slice');
	like($ready_tpl, qr/claim_ready_start/, 'the ready template has a start button');
	like($ready_tpl, qr/Start selected threads/, 'the ready start button is named');
	like($ready_tpl, qr/claim_ready_blocked/, 'the ready template lists blocked slices');
	like($partial, qr/data-job-detail=/, 'a progress row asks for its detail');
	like($partial, qr/claim_graph_node.*role="button".*tabindex="0"/, 'a progress row is a keyboard button');
	like($partial, qr/prog_kids/, 'the report groups slices by parent_id');
	like($partial, qr/prog_rollup/, 'the report rolls done and open counts up the tree');
	my $ide_tpl = read_file("$FindBin::Bin/../templates/ide.html.ep");
	like($ide_tpl, qr/ide_claim_detail/, 'the IDE carries the stable detail drawer');
	like($ide_tpl, qr/id="ide_claim_detail"[^>]*hidden/, 'the drawer starts hidden');
	like($ide_tpl, qr/\.claim_proposal_item/, 'the IDE styles the proposed slices');
	like($ide_tpl, qr/\.claim_job_thread_text/, 'the IDE styles the prompt textarea');
	like($ide_tpl, qr/#ide_claim_detail \.claim_job_detail_inner \{[^}]*height:min\(/, 'the modal card is bounded to the viewport like the message modal');
	like($ide_tpl, qr/#ide_claim_detail \.claim_job_detail_inner > \.claim_job_body \{/, 'the modal body is the scrolling pane');
	like($ide_tpl, qr/#ide_claim_detail \.claim_job_cols \{[^}]*flex:0 0 auto;/, 'the modal columns keep their natural height inside the scrolling body');
	like($ide_tpl, qr/\.claim_job_filter_chip/, 'the modal slice filter chips are styled');
	like($ide_tpl, qr/#ide_claim_detail \.claim_job_actions \{ flex:0 0 auto;/, 'the modal action bar stays pinned to the bottom of the card');
	like($ide_tpl, qr/\.claim_ready_item/, 'the IDE styles the ready slices');
	my $tpl = read_file("$FindBin::Bin/../templates/apps/intelligence.html.ep");
	unlike $tpl, qr/\.claim_board_head/, 'the claim board styles are gone from Intelligence';
	unlike $tpl, qr/\.claim_bar > span/, 'the bar fill is gone from Intelligence (now the IDE)';
	like $tpl, qr/data-workspace-section=/, 'the window carries its current sub-screen for the workspace roster';
}

# ---- the claim board reaches remote machines with Agents open ----------------
# The board's machine finds screens from the workspace rosters, relays the
# shaped board to them, and the remote route stores it and nudges its pages.
{
	my $now_ms = 1800000000000;
	my $house = { workspaces => [
		{ id => 'desk-1', rosters => [
			{ signatorial => 'sig-server', name => 'server', updated => $now_ms - 1000, windows => [ { app => 'intelligence', section => 'agents' } ] },
			{ signatorial => 'sig-laptop', name => 'laptop', updated => $now_ms - 1000, windows => [ { app => 'intelligence', section => 'agents' } ] },
			{ signatorial => 'sig-phone',  name => 'phone',  updated => $now_ms - 1000, windows => [ { app => 'intelligence', section => 'cost' } ] },
			{ signatorial => 'sig-old',    name => 'old',    updated => $now_ms - 20 * 60 * 1000, windows => [ { app => 'intelligence', section => 'agents' } ] },
			{ signatorial => 'sig-self',   name => 'self',   updated => $now_ms - 1000, windows => [ { app => 'intelligence', section => 'agents' } ] },
			{ signatorial => 'sig-ide', name => 'ide-laptop', updated => $now_ms - 1000, windows => [ { app => 'ide', section => 'claims' } ] },
			{ signatorial => 'sig-ideland', name => 'ide-land', updated => $now_ms - 1000, windows => [ { app => 'ide', section => 'land' } ] },
			{ signatorial => 'sig-idefiles', name => 'ide-files', updated => $now_ms - 1000, windows => [ { app => 'ide', section => 'files' } ] },
			{ signatorial => 'sig-hidden', name => 'hidden', updated => $now_ms - 1000, windows => [ { app => 'ide', section => 'claims', visible => 'no' } ] },
			{ signatorial => 'sig-nosection', name => 'nosection', updated => $now_ms - 1000, windows => [ { app => 'ide', section => '' } ] },
		] },
	] };
	my $targets = &subs::intelligence_claim_board_targets(house => $house, self => 'sig-self', now => $now_ms);
	is_deeply($targets, [ 'sig-ide', 'sig-laptop', 'sig-server' ],
		'fresh remote rosters with Intelligence on Agents or the IDE Claims pill are relay targets');

	my $dir = tempdir(CLEANUP => 1);
	my $now = 1800000000;
	my $local = $dir;
	my $remote_board = &subs::intelligence_claim_board(
		raw => { ttl => 3600, claims => [ { id => '00000010', agent => 'zed', task => 'remote', goal => 'from server', worktree => $local, updated => $now - 60 } ] },
		now => $now, ttl => 3600);
	my $remote_path = "$dir/claim_board.json";
	my $acc = &subs::intelligence_claim_board_accept($remote_board, 'sig-server', $remote_path);
	is($acc->{'ok'}, 1, 'a relayed board is stored locally');
	is($acc->{'signature'}, $remote_board->{'signature'}, 'with its signature');
	my $bad = &subs::intelligence_claim_board_accept({ nope => 1 }, 'sig-server', $remote_path);
	is($bad->{'ok'}, 0, 'a payload that is not a board is refused');
	my $live = &subs::intelligence_claim_board(live => 1, host => '', remote_path => $remote_path, raw => { ttl => 3600 }, now => $now, ttl => 3600);
	is($live->{'active'}->[0]->{'id'}, '00000010', 'an empty checkout shows the relayed board');
	is($live->{'remote'}, 1, 'and marks it as remote');
	is($live->{'source'}, 'sig-server', 'with the source machine');
	my $local_board = &subs::intelligence_claim_board(
		live => 1, host => '', remote_path => $remote_path,
		raw => { ttl => 3600, claims => [ { id => '00000011', agent => 'local', task => 'mine', worktree => $local, updated => $now - 60 } ] },
		now => $now, ttl => 3600);
	is($local_board->{'active'}->[0]->{'id'}, '00000011', 'a checkout with its own claims keeps showing its own board');
	# A rewritten relayed board is seen at once: the decoded snapshot is memoed
	# by path and stat/inode, never pinned to the first read.
	my $rewrite_path = "$dir/rewrite_board.json";
	&subs::intelligence_claim_board_accept($remote_board, 'sig-server', $rewrite_path);
	my $first_read = &subs::intelligence_claim_board(live => 1, host => '', remote_path => $rewrite_path, raw => { ttl => 3600 }, now => $now, ttl => 3600);
	is($first_read->{'active'}->[0]->{'id'}, '00000010', 'the relayed board is read once');
	my $newer_board = &subs::intelligence_claim_board(
		raw => { ttl => 3600, claims => [ { id => '00000012', agent => 'zed', task => 'newer', worktree => $local, updated => $now - 30 } ] },
		now => $now, ttl => 3600);
	&subs::intelligence_claim_board_accept($newer_board, 'sig-server', $rewrite_path);
	my $reread = &subs::intelligence_claim_board(live => 1, host => '', remote_path => $rewrite_path, raw => { ttl => 3600 }, now => $now, ttl => 3600);
	is($reread->{'active'}->[0]->{'id'}, '00000012', 'a rewritten relayed board is read fresh, not from the decode memo');
	{
		# A relayed snapshot nobody has pushed for minutes is not preferred over
		# the coding host: a missed push cannot pin the page to an old board.
		my $stale_path = "$dir/stale_board.json";
		my $stale_board = &subs::intelligence_claim_board(
			raw => { ttl => 3600, claims => [ { id => '00000013', agent => 'zed', task => 'old', worktree => $local, updated => $now - 60 } ] },
			now => $now, ttl => 3600);
		open(my $sfh, '>:raw', $stale_path) or die "write $stale_path: $!";
		print $sfh encode_json({ board => $stale_board, source => 'sig-server', at => time - 300 });
		close $sfh;
		my @stale_asked;
		my $refreshed = &subs::intelligence_claim_board(
			live => 1, prefer_cache => 1, host => 'sig-devbox', remote_path => $stale_path,
			raw => { ttl => 3600 }, now => $now, ttl => 3600,
			fetch => sub { push @stale_asked, $_[0]; return { ok => 1, active => [ { id => '00000014' } ], stale => [] }; });
		is_deeply(\@stale_asked, ['sig-devbox'], 'a long-silent relayed board falls back to asking the host');
		is($refreshed->{'active'}->[0]->{'id'}, '00000014', 'and the fresh host board is shown');
	}

	# A first paint on a machine with no checkout can take the relayed board
	# without dialling the coding host; the pane's own poll still brings the
	# live board. Without prefer_cache the live host is still asked first.
	{
		my @prefer_asked;
		my $quick = &subs::intelligence_claim_board(
			live => 1, prefer_cache => 1, host => 'sig-devbox',
			remote_path => $remote_path, raw => { ttl => 3600 }, now => $now, ttl => 3600,
			fetch => sub { push @prefer_asked, $_[0]; return { ok => 1, active => [ { id => '00000030' } ], stale => [] }; });
		is(scalar @prefer_asked, 0, 'prefer_cache uses the relayed board without asking the coding host');
		is($quick->{'active'}->[0]->{'id'}, '00000010', 'and draws the cached board');
		is($quick->{'remote'}, 1, 'marked remote');
		is($quick->{'source'}, 'sig-server', 'with the relay source');
		my @live_asked;
		my $fresh = &subs::intelligence_claim_board(
			live => 1, host => 'sig-devbox', remote_path => $remote_path,
			raw => { ttl => 3600 }, now => $now, ttl => 3600,
			fetch => sub { push @live_asked, $_[0]; return { ok => 1, active => [ { id => '00000030' } ], stale => [] }; });
		is_deeply(\@live_asked, ['sig-devbox'], 'a normal live read still asks the coding host first');
		is($fresh->{'active'}->[0]->{'id'}, '00000030', 'and shows that host board');
	}

	# The coding agent is set to the dev box: an empty checkout automatically
	# asks that host for the board rather than waiting for a relay.
	my $fetched = { ok => 1, active => [ { id => '00000030' } ], stale => [], signature => 'sig-fetched' };
	my @asked;
	{
		local *subs::signatorial_designer = sub { 'sig-laptop' };
		local *subs::agent_host_default = sub { 'sig-devbox' };
		local *subs::agent_host_for = sub { 'local' };
		my $auto = &subs::intelligence_claim_board(
			live => 1, remote_path => "$dir/auto.json",
			raw => { ttl => 3600 }, now => $now, ttl => 3600,
			fetch => sub { push @asked, $_[0]; return $fetched });
		is_deeply(\@asked, ['sig-devbox'], 'an empty checkout asks the coding agent host for the board');
		is($auto->{'active'}->[0]->{'id'}, '00000030', 'and shows the board that host returned');
		is($auto->{'source'}, 'sig-devbox', 'naming the coding host');
		@asked = ();
		my $mine = &subs::intelligence_claim_board(
			live => 1, remote_path => "$dir/auto.json",
			raw => { ttl => 3600, claims => [ { id => '00000031', agent => 'local', task => 'here', worktree => $local, updated => $now - 60 } ] },
			now => $now, ttl => 3600,
			fetch => sub { push @asked, $_[0]; return $fetched });
		is_deeply(\@asked, ['sig-devbox'], 'a checkout with its own claims still asks the remote coding host (dev owns the board)');
		is($mine->{'active'}->[0]->{'id'}, '00000030', 'and shows the coding host board, not the stale local one');
		is($mine->{'source'}, 'sig-devbox', 'naming the coding host');
	}

	my $state_path = "$dir/watch.json";
	my (@sent, @notes);
	my $send = sub { my ($target, $params) = @_; push @sent, [ $target, $params ]; return 1; };
	my $notify = sub { push @notes, $_[0]; return 1; };
	my $board1 = { ok => 1, active => [ { id => '00000020' } ], stale => [], signature => 'sig-one' };
	my $closed = &subs::intelligence_claim_watch_tick(
		board => $board1, targets => [], local_view => 0, send => $send, notify => $notify,
		state_path => $state_path, self => 'sig-server');
	is($closed, 'claim board: not in view', 'no claim view open skips the board watcher');
	is(scalar @sent, 0, 'and sends no relay');
	is(scalar @notes, 0, 'and nudges no screens');
	{
		my $house_calls = 0;
		local *subs::workspace_house_read = sub { $house_calls++; return { workspaces => [] } };
		local *subs::device_setter = sub { 'mobile' };
		local *subs::qa_device_kind_eligible = sub { 0 };
		my $mobile = &subs::intelligence_claim_watch_tick(
			state_path => $state_path, self => 'sig-phone', send => $send, notify => $notify);
		is($mobile, 'claim board: not a computer or server', 'a phone skips the claim-board watcher');
		is($house_calls, 0, 'without reading the house roster or scanning settings');
		local *subs::qa_device_kind_eligible = sub { 1 };
		local *subs::land_queue_authority = sub { { ok => 1, local => 0, target => { signatorial => 'aaaaaaaaaaaaaaaa' } } };
		my $other = &subs::intelligence_claim_watch_tick(
			state_path => $state_path, self => 'sig-laptop', send => $send, notify => $notify);
		is($other, 'claim board: not the coding box', 'a non-coding-box computer skips the watcher');
		is($house_calls, 0, 'without a settings scan on the gate');
		local *subs::land_queue_authority = sub { { ok => 1, local => 1 } };
		my $box = &subs::intelligence_claim_watch_tick(
			state_path => $state_path, self => 'sig-server', send => $send, notify => $notify);
		is($box, 'claim board: not in view', 'the coding box still runs the view gate');
		is($house_calls, 1, 'and reads the house roster once there');
	}
	my $open_house = { workspaces => [ { id => 'desk-1', rosters => [
		{ signatorial => 'sig-server', updated => $now_ms - 1000, windows => [ { app => 'ide', section => 'claims' } ] },
	] } ] };
	my $local_line = &subs::intelligence_claim_watch_tick(
		board => $board1, house => $open_house, send => $send, notify => $notify,
		state_path => "$dir/watch-local.json", self => 'sig-server');
	like($local_line, qr/changed/, 'a local IDE Claims view runs the watcher without remote targets');
	is(scalar @notes, 1, 'and nudges this machine\'s screens');
	@sent = (); @notes = ();

	my $line = &subs::intelligence_claim_watch_tick(
		board => $board1, targets => [ 'sig-laptop' ], send => $send, notify => $notify,
		state_path => $state_path, self => 'sig-server');
	is(scalar @sent, 1, 'a board change is relayed to a machine with Agents open');
	is($sent[0]->[0], 'sig-laptop', 'to the machine whose roster shows Agents');
	like($sent[0]->[1]->{'board'}, qr/sig-one/, 'with the board JSON');
	is(scalar @notes, 1, 'and this machine nudges its own screens');
	like($line, qr/changed/, 'the tick reports the change');

	@sent = (); @notes = ();
	&subs::intelligence_claim_watch_tick(
		board => $board1, targets => [ 'sig-laptop' ], send => $send, notify => $notify,
		state_path => $state_path, self => 'sig-server');
	is(scalar @sent, 0, 'an unchanged board is not relayed again');

	&subs::intelligence_claim_watch_tick(
		board => $board1, targets => [ 'sig-laptop', 'sig-phone' ], send => $send, notify => $notify,
		state_path => $state_path, self => 'sig-server');
	is(scalar @sent, 1, 'a screen that opens Agents later receives the current board');
	is($sent[0]->[0], 'sig-phone', 'the new target is the one sent to');

	my $empty = { ok => 1, active => [], stale => [], signature => 'sig-empty' };
	@sent = ();
	&subs::intelligence_claim_watch_tick(
		board => $empty, targets => [ 'sig-laptop' ], send => $send, notify => $notify,
		state_path => $state_path, self => 'sig-server');
	is(scalar @sent, 1, 'releasing the last claim relays the empty board');

	@sent = ();
	&subs::intelligence_claim_watch_tick(
		board => $empty, targets => [ 'sig-fresh' ], send => $send, notify => $notify,
		state_path => "$dir/fresh.json", self => 'sig-server');
	is(scalar @sent, 0, 'a machine that never held claims never relays an empty board');
	is(&subs::intelligence_claim_board_targets(house => { workspaces => [] }, self => 'sig-self', now => $now_ms)->[0], undef,
		'an empty house has no relay targets');

	my (@accepted, @ws_pushed);
	local *Manager::app_peer_ok = sub { 1 };
	local *subs::intelligence_claim_board_accept = sub {
		my ($board, $source) = @_;
		push @accepted, [ $board, $source ];
		return { ok => 1, signature => ($board->{'signature'} // '') };
	};
	local *Websocket::send = sub { push @ws_pushed, $_[1]; return 1 };
	my $c_peer = FakeSourceController->new({
		board => encode_json({ signature => 'sig-peer', active => [], stale => [] }),
	});
	Manager::action_92013($c_peer);
	is($c_peer->{'json'}{'ok'}, 1, 'the peer push action accepts a relayed board');
	is($c_peer->{'json'}{'signature'}, 'sig-peer', 'and answers its signature');
	is($accepted[0]->[0]->{'signature'}, 'sig-peer', 'the relayed board is stored');
	ok((grep { ($_->{'agent_claims'} // '') eq 'changed' } @ws_pushed), 'and open pages are nudged to refresh');

	my $source_board = { ok => 1, active => [ { id => '00000040' } ], stale => [], signature => 'sig-source' };
	{
		local *subs::db_select = sub { FakeHashRow->new({ signatorial => 'sig-laptop', pubkey => 'pk' }) };
		local *subs::peer_verify = sub { 1 };
		local *subs::peer_allows = sub { 1 };
		local *subs::intelligence_claim_board = sub { $source_board };
		my $c_source = FakeSourceController->new({ signatorial => 'sig-laptop' });
		Manager::action_92014($c_source);
		is($c_source->{'json'}{'ok'}, 1, 'the source route answers a trusted peer with the board');
		is($c_source->{'json'}{'board'}{'signature'}, 'sig-source', 'with the current board');
	}
	{
		# The polling page sends the signature it already has: an unchanged board
		# answers without rendering, and a changed board is rendered once per
		# signature (a repeat asks for the old signature and hits the cache).
		my $poll_board = { ok => 1, active => [], stale => [], signature => 'sig-poll-1' };
		local *subs::intelligence_claim_board = sub { return $poll_board };
		local *subs::language = sub { 'en' };
		my $c_same = FakeSourceController->new({ sig => 'sig-poll-1' });
		Manager::action_92010($c_same);
		is($c_same->{'json'}{'changed'}, 0, 'a matching signature answers unchanged');
		is($c_same->{'json'}{'signature'}, 'sig-poll-1', 'with the signature the page already holds');
		ok(!exists $c_same->{'json'}{'html'}, 'and no HTML');
		is($c_same->{'renders'}, 0, 'so the template is not rendered');
		my $c_changed = FakeSourceController->new({ sig => 'sig-older' });
		Manager::action_92010($c_changed);
		is($c_changed->{'json'}{'changed'}, 1, 'a different signature asks for the board');
		is($c_changed->{'renders'}, 1, 'and renders it once');
		like($c_changed->{'json'}{'html'}, qr/fake_claim_board/, 'returning its HTML');
		my $c_cached = FakeSourceController->new({ sig => 'sig-older' });
		Manager::action_92010($c_cached);
		is($c_cached->{'renders'}, 0, 'the same signature renders no second time');
		is($c_cached->{'json'}{'html'}, $c_changed->{'json'}{'html'}, 'and the cached HTML is returned');
	}

	my $js = read_file("$FindBin::Bin/../public/js/manager/intelligence.js");
	like $js, qr/data-workspace-section/, 'the Intelligence window reports its sub-screen';
	like $js, qr/jawnosWorkspaceRosterSync\(/, 'switching pills refreshes the roster';
	unlike $js, qr/function intelligenceClaimBoardPushed/, 'the relay push no longer refreshes Intelligence';
	my $ws = read_file("$FindBin::Bin/../public/js/manager/websocket/01_message_handler.js");
	like $ws, qr/data\['agent_claims'\]/, 'the socket dispatcher recognises a claim board push';
	like $ws, qr/ideClaimsPushed\(/, 'and hands it to the IDE claims pane';
	my $space = read_file("$FindBin::Bin/../public/js/manager/shell_workspaces.js");
	like $space, qr/function jawnosWorkspaceWindowSection/, 'a window reports its current sub-screen';
	like $space, qr/section: jawnosWorkspaceWindowSection\(win, app\)/, 'and the roster carries it';
	my $ctrl13 = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_misc13.pm");
	like $ctrl13, qr/key terminal_id window_id title icon visible size section share share_url activity/, 'the roster route clips the section field';
	like $ctrl13, qr{url => '/manager/shell/workspace_roster'}, 'the roster is relayed to the other machines';
	my $domain = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Intelligence.pm");
	like $domain, qr/sub intelligence_claim_board_targets/, 'the domain finds the Agents screens from rosters';
	like $domain, qr/sub intelligence_claim_board_accept/, 'the domain stores a relayed board';
	like $domain, qr/sub intelligence_claim_watch_tick/, 'the domain watches and relays changes';
	like $domain, qr/peer_hop_call\(\$rm/, 'with a hop fallback when the peer has no direct route';
	like $domain, qr/sub _claim_coding_host|my \$_claim_coding_host = sub/, 'the live board resolves the coding agent host';
	my $gb = read_file("$FindBin::Bin/../perl/gb/01_state_and_defaults.pl");
	like $gb, qr/'intelligence_claim_watch' =>/, 'the claim board watcher is a utility job';
	my $util = read_file("$FindBin::Bin/../perl/utility_jobs.pl");
	like $util, qr/intelligence_claim_watch_tick/, 'and the utility runner attaches it';
	like $util, qr/return \$line if \$line eq 'claim board: not a computer or server'/, 'the slot returns the non-coding-box verdict before the agent-board sweeps';
	my $guard_at = index($util, q{return $line if $line eq 'claim board: not a computer or server'});
	my $wake_at = index($util, 'coding_team_wake_tick()');
	ok($guard_at >= 0 && $wake_at > $guard_at, 'so the wake, lifecycle, play and message sweeps skip the git scans on a phone');
}

done_testing();
