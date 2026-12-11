# tests-for: lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Manager/Part29.pm perl/gb/13_voice_actions_media.pl perl/help/topics_apps.pl lib/JawnOS/Domain/VoiceFunnel.pm perl/help.pl lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm
# covers:    The first agent_tools binding row. "turn the volume down" is created
#           by the Guide as a proposed binding for the sound/set_target action, a
#           person approves and merges it, and the canonical spec lands in the
#           synced __president/agent_bindings setting. The Guide then executes
#           the active binding through the app-action bridge with only the
#           declared delta, and the Sound help topic still scopes "turn down the
#           volume" to sound at the funnel threshold.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use JSON::PP ();
use Mojo::JSON qw(decode_json encode_json);

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

require JawnOS::Domain::Loader;

my $root = JawnOSTest::root();

# JawnOSTest loads subroutines.pl, which requires ./perl/gb.pl. Requiring the
# registry again from its real path re-runs only gb.pl's own top level: its part
# files keep the same ./perl/gb/... require keys, so nothing is pushed twice.
require "$root/perl/gb.pl";
require "$root/perl/help.pl";
require 'JawnOS/Manager/Part29.pm';

# Load every module before a local stub replaces its sub: a later `require` would
# recompile the definition over the stub. These are the callers the domain, the
# Guide resolver and the funnel touch.
subs::preload($_) for qw(
	agent_tool_kinds agent_tool_hash
	db_select db_insert db_update db_query
	setting_grabber setting_setter
	machine_hostname signatorial_designer device_setter
	jawn_version rightNow random_string_creator
	error_watch_path error_watch_rel
	guide_aka_read
);

# ---- an in-memory stand-in for the database and settings ---------------------
# Nothing here opens the live database or calls a model; every row lives in these
# hashes for the length of the block. The shape follows t/604-agent-tools.t.

package FakeResult;

sub new {
	my ($class, $rows) = @_;
	return bless { rows => $rows }, $class;
}

sub hashes { return [ @{ $_[0]->{'rows'} } ] }
sub hash   { return $_[0]->{'rows'}->[0] }

package main;

my (%TABLES, %SETTINGS);
my $uuid_seq = 0;
my $clock = 1000;

sub fake_rows {
	my ($table, $params) = @_;
	$params ||= {};
	my @out;
	for my $row ( @{ $TABLES{$table} || [] } ) {
		my $match = 1;
		for my $key ( sort keys %{$params} ) {
			my $want = $params->{$key};
			if (defined $want) {
				$match = 0 unless defined $row->{$key} && $row->{$key} eq $want;
			}
			else {
				$match = 0 if defined $row->{$key};
			}
			last unless $match;
		}
		push @out, { %{$row} } if $match;   # callers decode in place
	}
	return FakeResult->new(\@out);
}

{
	local *subs::db_select = sub {
		my ($table, $columns, $params) = @_;
		return fake_rows($table, $params);
	};
	local *subs::db_query = sub { return FakeResult->new([]) };
	local *subs::db_insert = sub {
		my ($table, $data) = @_;
		my %row = %{$data || {}};
		push @{ $TABLES{$table} ||= [] }, \%row;
		return 1;
	};
	local *subs::db_update = sub {
		my ($table, $data, $params) = @_;
		my $changed = 0;
		for my $row ( @{ $TABLES{$table} || [] } ) {
			my $match = 1;
			for my $key ( sort keys %{$params || {}} ) {
				my $want = $params->{$key};
				if (defined $want) {
					$match = 0 unless defined $row->{$key} && $row->{$key} eq $want;
				}
				else {
					$match = 0 if defined $row->{$key};
				}
				last unless $match;
			}
			next unless $match;
			$row->{$_} = $data->{$_} for sort keys %{$data || {}};
			$changed++;
		}
		return $changed;
	};
	local *subs::setting_grabber = sub {
		my ($settings) = @_;
		my $key = join("\0", $settings->{'app'} // '', $settings->{'setting'} // '', $settings->{'device'} // '');
		return $SETTINGS{$key};
	};
	local *subs::setting_setter = sub {
		my ($settings) = @_;
		my $key = join("\0", $settings->{'app'} // '', $settings->{'setting'} // '', $settings->{'device'} // '');
		$SETTINGS{$key} = $settings->{'value'};
		return 1;
	};
	local *subs::machine_hostname = sub { return 'testhost' };
	local *subs::signatorial_designer = sub { return 'testsig' };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::jawn_version = sub { return '9.9.9' };
	local *subs::rightNow = sub { return ++$clock };
	local *subs::random_string_creator = sub { return 'id' . (++$uuid_seq) };
	local *subs::_agent_tool_head = sub { return 'basecommit' };
	local *subs::error_watch_path = sub { return '/tmp/' . ($_[0] // '') };
	local *subs::error_watch_rel = sub { return $_[0] };
	local *subs::guide_aka_read = sub { return {} };

	# ---- the action the binding will name --------------------------------
	my $action = help::app_action_find('sound', 'set_target');
	ok($action, 'the sound/set_target app action is declared');
	my @declared = grep { ($_->{'app'} // '') eq 'sound' && ($_->{'do'} // '') eq 'set_target' } @gb::app_actions;
	is(scalar(@declared), 1, 'the action is declared exactly once');
	ok($action && ref $action->{'params'} eq 'HASH' && exists $action->{'params'}{'delta'},
		'its declared params include delta');
	is($action && $action->{'kind'}, 'write', 'it is a write action');
	is($action && $action->{'route'}, '/manager/sound/target', 'it posts to the sound target route');
	ok($action && $action->{'confirm'}, 'a write carries a confirm');

	# ---- the Guide asks for the binding ----------------------------------
	my $spec = {
		name => 'volume_down', words => 'turn the volume down',
		desc => 'lower the volume', primitive => 'app',
		params => { app => 'sound', do => 'set_target' },
		args => { delta => '-10' },
		speech => 'Turned it down.',
	};
	my $created = subs::agent_tool_create({
		requested_by => 'guide', kind => 'binding', name => 'volume_down',
		spec => $spec,
	});
	ok($created->{'ok'}, 'the Guide files the volume binding');
	my $uuid = $created->{'uuid'};
	my $row = subs::agent_tool_get($uuid);
	is($row->{'status'}, 'proposed', 'the Guide may only create a proposed row');
	is($row->{'requested_by'}, 'guide', 'the requester is the Guide');

	# ---- a person approves, then merges ----------------------------------
	my $approve = subs::agent_tool_transition($uuid, 'approved', 'person');
	ok($approve->{'ok'}, 'a person approves the binding');
	my $merge = subs::agent_tool_merge($uuid);
	ok($merge->{'ok'}, 'a person merges the binding');
	is($merge->{'device'}, 'all', 'a binding syncs to the house');
	is(subs::agent_tool_get($uuid)->{'status'}, 'merged', 'the binding row is merged');

	my $active = subs::agent_tool_active_bindings();
	my ($listed) = grep { ($_->{'name'} // '') eq 'volume_down' } @{$active};
	ok($listed, 'the active bindings list the merged volume binding');

	my $allow = help::binding_verb_names();
	ok( scalar(grep { ($_->{'name'} // '') eq 'volume_down' } @{$allow}),
		'the binding name is on the local allow-list' );

	my $raw = $SETTINGS{"__president\0agent_bindings\0all"} // '';
	my $stored = eval { decode_json($raw) };
	is(ref $stored, 'ARRAY', '__president/agent_bindings carries a list');
	my $canonical = subs::agent_tool_get($uuid)->{'spec'};
	is($raw, JSON::PP->new->canonical->encode([ $canonical ]),
		'the setting carries the canonical spec');
	is($stored->[0]{'params'}{'app'}, 'sound', 'the canonical spec keeps the app');
	is($stored->[0]{'params'}{'do'}, 'set_target', 'the canonical spec keeps the do');
	is($stored->[0]{'args'}{'delta'}, '-10', 'the canonical spec keeps the declared delta');

	# A machine can hold the merged row before the synced setting arrives (the
	# laptop did). The row is the record, so the binding stays active there.
	delete $SETTINGS{"__president\0agent_bindings\0all"};
	my $from_row = subs::agent_tool_active_bindings();
	ok( scalar(grep { ($_->{'name'} // '') eq 'volume_down' } @{$from_row}),
		'a merged row is active without the synced setting' );

	# ---- the Guide executes the binding through the bridge --------------
	package FakeGuideController;
	sub new { bless {}, shift }

	package main;

	my @calls;
	my $seen_opts;
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		push @calls, { %{ $action || {} } };
		$seen_opts = $opts;
		return { ok => 1, speech => 'Turned it down.' };
	};

	my $out = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'volume_down', delta => '-10',
	});
	is($out, 'Turned it down.', 'the binding speaks the bridge speech');
	is(scalar(@calls), 1, 'the binding reaches the app-action bridge once');
	my $call = $calls[0] || {};
	is($call->{'app'}, 'sound', 'the bridge is given the declared app');
	is($call->{'do'}, 'set_target', 'and the declared do');
	is_deeply($call->{'params'}, { delta => '-10' }, 'and only the declared delta as params');
	ok(!exists $call->{'params'}{'app'} && !exists $call->{'params'}{'do'},
		'app/do are not passed inside params');

	# A binding names its own app. The window in front must not narrow it to
	# "a different app" (the live volume binding failed this way while Reddit
	# was in front).
	@calls = ();
	$seen_opts = undef;
	my $from_other = Manager::guide_verb_execute(FakeGuideController->new, {
		action => 'volume_down', delta => '-10',
	}, { scope_app => 'reddit' });
	is($from_other, 'Turned it down.', 'the binding runs from another window');
	is(scalar(@calls), 1, 'the binding reaches the bridge once from another window');
	is($seen_opts->{'scope_app'}, '', 'the binding\'s own app is not narrowed by the window');

	# ---- a write binding carries its confirmation back ------------------
	{
		local *Manager::app_action_execute = sub {
			return {
				ok => 0, confirm => 1, app => 'sound',
				staged => 'stage-1',
				speech => 'I can change the volume. Confirm it and I will.',
			};
		};
		my $held = Manager::guide_verb_execute(FakeGuideController->new, {
			action => 'volume_down', delta => '-10',
		});
		ok(ref $held eq 'HASH' && $held->{'confirm'}, 'a write binding returns the confirmation');
		is($held->{'staged'}, 'stage-1', 'and the staged id');
		is($held->{'speech'}, 'I can change the volume. Confirm it and I will.', 'and the question');
	}
	{
		my $seen;
		local *Manager::app_action_execute = sub {
			my ($c, $action, $opts) = @_;
			$seen = $action;
			return { ok => 1, speech => 'Set to 5 percent.' };
		};
		my $done = Manager::guide_verb_execute(FakeGuideController->new, {
			action => 'volume_down', delta => '-10', confirmed => 1,
		});
		is($done, 'Set to 5 percent.', 'the confirmed binding runs');
		is($seen->{'confirmed'}, 1, 'the confirmation reaches the bridge');
	}

	# ---- the funnel still scopes the words to sound ----------------------
	my $scope = subs::voice_funnel_scope('turn down the volume');
	ok($scope->{'ok'}, 'the funnel scopes "turn down the volume"');
	is($scope->{'app'}, 'sound', 'the scoped topic is Sound');
	cmp_ok($scope->{'score'} // 0, '>=', 12, 'the match meets the funnel threshold');
}

	# The words that failed in the field: "volume" names Sound's own subject
	# without saying "sound", so the synonym must carry them past the threshold.
	for my $words (
		'turn up the volume to 25%',
		'can you adjust volume a little higher?',
		'can you turn down the volume now?',
	) {
		my $scoped = subs::voice_funnel_scope($words);
		ok($scoped->{'ok'}, "the funnel scopes \"$words\"");
		is($scoped->{'app'}, 'sound', '... to Sound');
		cmp_ok($scoped->{'score'} // 0, '>=', 12, '... at the threshold');
	}
# ---- one resolver for typing and speaking --------------------------------
# The local Guide and the wrist share this entry point; the setting read is
# stubbed here so the test never touches the live database.
{
	local *subs::setting_grabber = sub { return undef };
	my $typed = subs::voice_funnel_resolve('turn up the volume to 25%', 'test-model', '');
	ok($typed && $typed->{'ok'}, 'the typed path scopes without the router');
	is($typed->{'app'}, 'sound', 'and lands on Sound');
	ok(index(help::app_action_lines('sound'), 'set_target') >= 0,
		'and is offered the Sound actions');
	ok(index(help::capability_lines('sound'), 'TIER 3') >= 0,
		'and the same tier-3 contract the voice gets');
}
{
	local *subs::setting_grabber = sub { return undef };
	my $asked;
	local *subs::voice_funnel_router = sub {
		my ($text, $primary, $fallback) = @_;
		$asked = $text;
		return { ok => 1, id => 'sound', app => 'sound', verbs => { app => 1 } };
	};
	my $routed = subs::voice_funnel_resolve('zibble the florp', 'test-model', '');
	ok($routed && $routed->{'ok'}, 'a weak phrase is routed');
	is($routed->{'app'}, 'sound', 'and keeps the router topic');
	is($asked, 'zibble the florp', 'the router saw the words');
}
{
	local *subs::setting_grabber = sub { return undef };
	my $called = 0;
	local *subs::voice_funnel_router = sub { $called = 1; return { ok => 1, app => 'sound' } };
	subs::voice_funnel_resolve('zibble the florp', 'test-model', '', { no_router => 1 });
	is($called, 0, 'no_router skips the model');
}

# The local Guide composes the same blocks the voice does.
my $ctl = do {
	local $/;
	open my $cfh, '<', "$root/lib/JawnOS/Controller/manager_help.pm" or die $!;
	<$cfh>;
};
my $help_pl = do {
	local $/;
	open my $hfh, '<', "$root/perl/help.pl" or die $!;
	<$hfh>;
};
like($ctl, qr/action_apps_for/, 'the local Guide uses the shared app-action selection');
like($help_pl, qr/capability_lines/, 'and appends the tier-3 contract');


done_testing();
