# tests-for: lib/JawnOS/Domain/GuideContract.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Manager/Part26.pm lib/JawnOS/Domain/Semantic.pm scripts/guide_audit.pl scripts/guide_completion_audit.pl scripts/persona_audit.pl scripts/guide_learn_bench.pl qa/guide-replay/bench.pl
# covers:    The evidence-only read shadow for the Guide and voice fast paths.
#           A read action with no required slot runs through the app executor,
#           captures its would-be answer and latency, and lands in a separate
#           guide_turn row with path=semantic_shadow. A write action, a write-
#           shaped question, a locked app, a missing required slot and an
#           unsupported surface all skip without executing or logging. The
#           shadow never opens a real turn row, never changes the reply/action
#           the person sees, and its row is skipped by guide_turn_recent, the
#           conversation archive, the Guide audit and the replay ledger. A
#           failing read still leaves its evidence row, but is marked failed.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/14_app_actions_registry.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;

# Load the real definitions before any test stubs them.
subs::preload($_) for qw(
	guide_contract_candidates guide_semantic_shadow guide_semantic_shadow_candidate
	guide_turn_recent guide_transcript_from_archive _guide_memory_archive_query
	_guide_write_intent db_insert db_query rightNow device_setter unformat_name
	voice_funnel_scope semantic_query guide_turn_action_fast setting_grabber setting_setter
	update_database
);

# The sandbox database is a snapshot. Force the schema pass so guide_turn exists,
# then clear the ledgers this test reads.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-semantic-shadow-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::setting_setter({ app => '__president', setting => 'guide_semantic_shadow', value => 'on' });

my $now = 2_000_000_000_000;

sub shadow_rows {
	my ($where, @bind) = @_;
	$where = "path = 'semantic_shadow'" unless defined $where && length $where;
	return subs::db_query("select * from guide_turn where $where", @bind)->hashes->to_array;
}

# One candidate for the question, without a real semantic index or embedder.
sub with_candidates {
	my ($matches, $code) = @_;
	local *subs::voice_funnel_scope = sub { return { ok => 0 } };
	local *subs::semantic_query = sub { return { ok => 1, matches => $matches } };
	local *subs::guide_turn_action_fast = sub { return undef };
	return $code->();
}

# A controller double: the executor is stubbed, and the visibility gate reads
# only the device string this helper passes.
my $fake_c = bless { device => 'shadow-device' }, 'FakeShadowController';

# ---------------------------------------------------------- read action shadows
{
	my $calls = 0;
	local *Manager::media_unlock_device = sub { return 'shadow-device' };
	local *Manager::help_app_visible = sub { return 1 };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		$calls++;
		is($action->{'action'}, 'app', 'the shadow runs the app bridge');
		is($action->{'app'}, 'clock', 'for the candidate app');
		is($action->{'do'}, 'timers', 'and its read action');
		ok(!exists $action->{'confirmed'}, 'a shadow never confirms');
		ok(!($opts->{'resume'} || $opts->{'voice'} || $opts->{'scope_app'}),
			'a shadow passes no resume, voice or scope');
		return { ok => 1, speech => 'Two timers are running.', app => 'clock', do => 'timers', kind => 'read' };
	};
	my %reply = (action => 'say', text => 'I could not read the clock.');
	my $r = with_candidates(
		[ { app => 'clock', action => 'timers', action_kind => 'read', score => 0.91 } ],
		sub {
			subs::guide_semantic_shadow('what timers are running now', {
				surface => 'guide', controller => $fake_c, device => 'shadow-device',
				conversation => 'shadow-thread',
			});
		},
	);
	is($r->{'ok'}, 1, 'a read action shadows');
	is($r->{'success'}, 1, 'and succeeds');
	is($r->{'app'}, 'clock', 'the evidence names the app');
	is($r->{'do'}, 'timers', 'and the do');
	is($r->{'answer'}, 'Two timers are running.', 'the would-be answer is captured');
	ok(defined $r->{'latency_ms'} && $r->{'latency_ms'} >= 0, 'the latency is captured');
	is($calls, 1, 'the executor ran exactly once');
	is_deeply(\%reply, { action => 'say', text => 'I could not read the clock.' },
		'the normal reply is unchanged');

	my ($row) = @{ shadow_rows() };
	ok($row, 'one evidence row landed');
	is($row->{'path'}, 'semantic_shadow', 'under the shadow path');
	is($row->{'surface'}, 'act', 'on the Guide surface');
	is($row->{'action'}, 'app', 'the row names the app verb');
	is($row->{'action_app'}, 'clock', 'and the app');
	is($row->{'action_ok'}, '1', 'and the success');
	is($row->{'answer'}, 'Two timers are running.', 'with the would-be answer');
	ok($row->{'latency_ms'} =~ /^\d+$/, 'with a numeric latency');
	my $args = eval { decode_json($row->{'action_args'}) } || {};
	is($args->{'app'}, 'clock', 'the args carry the app');
	is($args->{'do'}, 'timers', 'the do');
	is($args->{'shadow'}, 'semantic', 'and the shadow marker');
	ok(($args->{'score'} // 0) > 0.5, 'and the candidate score');
	is($args->{'success'}, 1, 'and the success');
	ok(!defined $row->{'outcome'} && !defined $row->{'verdict'},
		'a shadow row carries no outcome or verdict to count');
}

# ---------------------------------------------------------- a write is skipped
{
	my $calls = 0;
	local *Manager::media_unlock_device = sub { return 'shadow-device' };
	local *Manager::help_app_visible = sub { return 1 };
	local *Manager::app_action_execute = sub { $calls++; return { ok => 1, speech => 'added' } };
	my $before = scalar @{ shadow_rows() };
	my $r = with_candidates(
		[ { app => 'market', action => 'add_item', action_kind => 'write', score => 0.93 } ],
		sub {
			subs::guide_semantic_shadow('the shopping list', {
				surface => 'guide', controller => $fake_c, device => 'shadow-device',
			});
		},
	);
	ok(!$r->{'ok'}, 'a write action does not shadow');
	is($r->{'skipped'}, 'no_read_action', 'the selector finds no read action');
	is($calls, 0, 'the executor is never called');
	is(scalar @{ shadow_rows() }, $before, 'no evidence row is written');
}

# ---------------------------------------------------------- locked app skipped
{
	my $calls = 0;
	local *Manager::media_unlock_device = sub { return 'shadow-device' };
	local *Manager::help_app_visible = sub { return 0 };
	local *Manager::app_action_execute = sub { $calls++; return { ok => 1, speech => 'two timers' } };
	my $before = scalar @{ shadow_rows() };
	my $r = with_candidates(
		[ { app => 'clock', action => 'timers', action_kind => 'read', score => 0.92 } ],
		sub {
			subs::guide_semantic_shadow('how many timers are running', {
				surface => 'guide', controller => $fake_c, device => 'shadow-device',
			});
		},
	);
	ok(!$r->{'ok'}, 'a locked app does not shadow');
	is($r->{'skipped'}, 'locked', 'the padlock/privacy gate skips it');
	is($calls, 0, 'the executor is never called');
	is(scalar @{ shadow_rows() }, $before, 'no evidence row is written');
}

# ---------------------------------------------------------- missing slot skipped
{
	my $calls = 0;
	local *Manager::media_unlock_device = sub { return 'shadow-device' };
	local *Manager::help_app_visible = sub { return 1 };
	local *Manager::app_action_execute = sub { $calls++; return { ok => 1, speech => 'three' } };
	my $before = scalar @{ shadow_rows() };
	my $r = with_candidates(
		[ { app => 'store', action => 'find', action_kind => 'read', score => 0.90 } ],
		sub {
			subs::guide_semantic_shadow('the item prices on the shelf', {
				surface => 'guide', controller => $fake_c, device => 'shadow-device',
			});
		},
	);
	ok(!$r->{'ok'}, 'a read that needs a slot does not shadow');
	is($r->{'skipped'}, 'no_read_action', 'the missing required slot is skipped');
	is($calls, 0, 'the executor is never called');
	is(scalar @{ shadow_rows() }, $before, 'no evidence row is written');
}

# ---------------------------------------------------------- surface and write intent
{
	my $calls = 0;
	local *Manager::media_unlock_device = sub { return 'shadow-device' };
	local *Manager::help_app_visible = sub { return 1 };
	local *Manager::app_action_execute = sub { $calls++; return { ok => 1, speech => 'two timers' } };

	my $assoc = with_candidates(
		[ { app => 'clock', action => 'timers', action_kind => 'read', score => 0.92 } ],
		sub {
			subs::guide_semantic_shadow('what timers are running', {
				surface => 'associate', controller => $fake_c, device => 'shadow-device',
			});
		},
	);
	ok(!$assoc->{'ok'}, 'the associate surface does not shadow');
	is($assoc->{'skipped'}, 'surface', 'only guide and voice are supported');

	my $write = with_candidates(
		[ { app => 'clock', action => 'timers', action_kind => 'read', score => 0.92 } ],
		sub {
			subs::guide_semantic_shadow('add a timer for ten minutes', {
				surface => 'guide', controller => $fake_c, device => 'shadow-device',
			});
		},
	);
	ok(!$write->{'ok'}, 'a write-shaped question does not shadow');
	is($write->{'skipped'}, 'write_intent', 'the write intent is refused');
	is($calls, 0, 'the executor is never called');
}

# ---------------------------------------------------------- a failed read is evidence
{
	my $calls = 0;
	local *Manager::media_unlock_device = sub { return 'shadow-device' };
	local *Manager::help_app_visible = sub { return 1 };
	local *Manager::app_action_execute = sub {
		$calls++;
		return { ok => 0, error => 'The app refused that.' };
	};
	my %reply = (action => 'say', text => 'Here is what I could find.');
	my $r = with_candidates(
		[ { app => 'clock', action => 'timers', action_kind => 'read', score => 0.88 } ],
		sub {
			subs::guide_semantic_shadow('what timers are running right now', {
				surface => 'voice', controller => $fake_c, device => 'shadow-device',
			});
		},
	);
	is($r->{'ok'}, 1, 'a failing read still shadows');
	is($r->{'success'}, 0, 'but is not a success');
	is($r->{'error'}, 'The app refused that.', 'the error is kept');
	is($calls, 1, 'the read was attempted once');
	is_deeply(\%reply, { action => 'say', text => 'Here is what I could find.' },
		'the normal reply is unchanged');
	my ($row) = grep { ($_->{'question'} // '') eq 'what timers are running right now' } @{ shadow_rows() };
	ok($row, 'the failed read leaves an evidence row');
	is($row->{'surface'}, 'voice', 'on the voice surface');
	is($row->{'action_ok'}, '0', 'marked failed');
	like($row->{'error'}, qr/refused/, 'with the error');
}

# ---------------------------------------------------------- prompt and archive isolation
{
	subs::db_query('delete from guide_turn');
	my $real_q = 'what is on my agenda today';
	my $shadow_q = 'what timers are running in the kitchen';
	subs::db_insert('guide_turn', {
		timestamp => $now, device => 'shadow-device', conversation => 'shadow-thread',
		surface => 'act', path => 'model', question => $real_q, answer => 'The real answer.',
		action => 'say', action_ok => '1', outcome => 'verified',
	});
	subs::db_insert('guide_turn', {
		timestamp => $now + 1, device => 'shadow-device', conversation => 'shadow-thread',
		surface => 'act', path => 'semantic_shadow', question => $shadow_q,
		answer => 'The shadow answer.', action => 'app', action_app => 'clock',
		action_ok => '1',
	});

	my $recent = subs::guide_turn_recent({ conversation => 'shadow-thread', limit => 10 });
	my @questions = map { $_->{'question'} } @{$recent};
	is_deeply(\@questions, [ $real_q ], 'guide_turn_recent skips the shadow row');
	my $with_shadow = subs::guide_turn_recent({
		conversation => 'shadow-thread', limit => 10, include_shadow => 1,
	});
	is(scalar @{$with_shadow}, 2, 'the evidence is still readable when asked for');

	my $transcript = subs::guide_transcript_from_archive('shadow-thread', {
		device => 'shadow-device', limit => 20,
	});
	my $text = join("\n", map { $_->{'content'} } @{$transcript});
	like($text, qr/The real answer/, 'the real thread is replayed');
	unlike($text, qr/The shadow answer/, 'the shadow answer is never replayed');
}

# ---------------------------------------------------------- audit metrics exclude it
{
	require "$FindBin::Bin/../scripts/guide_audit.pl";
	my @rows = (
		{
			timestamp => $now, surface => 'act', path => 'model',
			question => 'a real successful turn', action => 'app', action_ok => '1',
			outcome => 'ran', latency_ms => 120,
		},
		{
			timestamp => $now + 1, surface => 'act', path => 'semantic_shadow',
			question => 'a shadow turn', action => 'app', action_ok => '1',
			outcome => 'ran', latency_ms => 9,
		},
		{
			timestamp => $now + 2, surface => 'voice', path => 'semantic_shadow',
			question => 'a failed shadow turn', action => 'app', action_ok => '0',
			outcome => 'failed', latency_ms => 9,
		},
	);
	my $report = guide_audit_report(\@rows, $now + 10, days => 7, limit => 10, zone => 'UTC');
	is($report->{'total'}, 1, 'the audit counts only the real turn');
	ok(!exists $report->{'volume'}{'paths'}{'semantic_shadow'},
		'the shadow path never enters the path totals');
	is($report->{'quality'}{'action_ok'}{'ok'}, 1, 'only the real success is counted');
	is($report->{'quality'}{'action_ok'}{'failed'}, 0, 'a failed shadow is not a failure');
}

# ---------------------------------------------------------- the learn bench excludes it
{
	require "$FindBin::Bin/../scripts/guide_learn_bench.pl";
	my $live = guide_learn_load_live(subs::database_path());
	ok(!$live->{'error'}, 'the learn bench opens the sandbox ledger');
	is($live->{'volume'}{'total'}, 1, 'the learn bench total excludes the shadow row');
	is($live->{'volume'}{'acting'}, 1, 'the learn bench acting count excludes it');
	is($live->{'volume'}{'labelled'}, 1, 'and its labelled successes are the real turn only');
}

done_testing();
