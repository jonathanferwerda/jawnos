# tests-for: scripts/jawncode_bench.pl perl/help.pl lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Manager/Part29.pm
# covers:    Stage 0 scale properties rather than wall-clock: the lazy app-action
#            index answers every registry row and is rebuilt when the registry
#            size moves; the two prompt builders retrieve a bounded set (app
#            rows plus the top K) rather than listing every definition; the
#            active agent-tool lists memoize an unchanged setting and invalidate
#            on a changed one; and the definition executor compiles a stable
#            source once across two runs. No real database, numbers or
#            addresses; fixtures only.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/gb/10_voice_actions_comms.pl';
require './perl/gb/11_voice_actions_system.pl';
require './perl/gb/12_voice_actions_errand.pl';
require './perl/gb/13_voice_actions_media.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part29.pm';

# The mockable domain subs must exist before a `local *` can replace them.
subs::preload($_) for qw(
	agent_tool_active_definitions agent_tool_active_bindings agent_tool_active_gestures
	agent_tool_active_cache_clear _agent_tool_rows
	agent_tool_definition_validate agent_tool_reading_source capability_lang_hash
);

package BenchFakeController;
sub new { return bless {}, shift }

package main;

# ---- the lazy app-action index ---------------------------------------------
{
	help::_app_action_index();
	is($help::APP_ACTION_INDEX_N, scalar @gb::app_actions,
		'the app-action index records the registry size');

	my @wrong;
	for my $a ( @gb::app_actions ) {
		next unless ref $a eq 'HASH';
		my $found = help::app_action_find($a->{'app'} // '', $a->{'do'} // '');
		push @wrong, (($a->{'app'} // '') . '/' . ($a->{'do'} // ''))
			unless $found && $found == $a;
	}
	is_deeply(\@wrong, [], 'every app-action row is found by app and do');

	is(help::app_action_find('no_such_app', 'no_such_do'), undef,
		'an unknown action is a miss');

	my ($first) = grep { ref $_ eq 'HASH' } @gb::app_actions;
	my $app = $first->{'app'} // '';
	my @expected = grep { ($_->{'app'} // '') eq $app } @gb::app_actions;
	is(scalar @{ help::app_actions($app) }, scalar @expected,
		'the by-app index holds every row for one app');
	is(scalar @{ help::app_actions('no_such_app') }, 0,
		'an unknown app has no actions');
}

# A synthetic compiled definition. No examples, so each contributes exactly one
# prompt line and the cap notice is easy to count.
sub fake_definitions {
	my ($n) = @_;
	my @out;
	for my $i (1 .. $n) {
		my $name = 'bench_cap_' . $i;
		my $desc = 'synthetic capability ' . $i;
		push @out, {
			name => $name,
			desc => $desc,
			words => 'synthetic words ' . $i,
			compiled => {
				kind => 'capability',
				capability => {
					name => $name,
					desc => $desc,
					words => [ 'synthetic words ' . $i ],
					surfaces => [ 'guide' ],
					slots => { folder => { type => 'string', required => 1 } },
					body => [ { prim => 'say', text => 'ok' } ],
				},
			},
		};
	}
	return \@out;
}

# ---- the prompt with many definitions is bounded ----------------------------
{
	my $many = fake_definitions(10000);
	my $cap = $help::ABILITY_PROMPT_CAP;
	ok($cap >= 100 && $cap <= 200, 'the prompt cap is in the documented range');
	my $k = $help::DEFINITION_PROMPT_TOP_K;
	ok($k >= 10 && $k <= 50, 'the definition retrieval K is small and sensible');

	local *subs::setting_grabber = sub { return '[]' };
	local *subs::agent_tool_active_definitions = sub { return $many };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	local *subs::provides = sub { return 0 };
	# Retrieval prefers the Stage 1 index whenever it has rows. This block is the
	# fallback path, so mask both index calls to undef (the state
	# help::_jawncode_index_call understands) and let the mocked approved rows
	# answer, as t/759 does.
	local *subs::jawncode_index_snapshot = sub { return undef };
	local *subs::jawncode_index_search   = sub { return undef };

	my $live = help::live_ability_lines('guide', '');
	my $learned = help::learned_tool_lines(1, 'guide', '');
	my $live_lines = () = $live =~ /\n/g;
	my $learned_lines = () = $learned =~ /\n/g;

	cmp_ok($live_lines, '<=', $k + 12, 'the live block is bounded by the retrieval K');
	cmp_ok($learned_lines, '<=', $k + 12, 'the learned block is bounded by the retrieval K');
	like($live, qr/Only abilities matching this turn are listed/,
		'the live block says the list is narrowed');
	like($learned, qr/Only abilities matching this turn are listed/,
		'the learned block says the list is narrowed');
	unlike($live, qr/and 9880 more; ask "what can you do"/,
		'the old full-list notice is gone');

	my $small = fake_definitions(3);
	local *subs::agent_tool_active_definitions = sub { return $small };
	my $small_live = help::live_ability_lines('guide', '');
	unlike($small_live, qr/Only abilities matching this turn/,
		'no retrieval notice when the whole shelf is shown');
	like($small_live, qr/bench_cap_1/, 'a small list is still listed');
}

# ---- the active-list memo ---------------------------------------------------
{
	subs::agent_tool_active_cache_clear();
	my ($grabs, $row_reads) = (0, 0);
	my $raw = '[]';
	local *subs::setting_grabber = sub { $grabs++; return $raw };
	local *subs::_agent_tool_rows = sub { $row_reads++; return [] };

	my $a = subs::agent_tool_active_definitions();
	my $b = subs::agent_tool_active_definitions();
	is($a, $b, 'an unchanged setting returns the same arrayref');
	# The raw setting value is the cache key, so it is read to look up the entry;
	# in a request setting_grabber's own memo answers that read without touching
	# the database. What the cache saves is the row read and the JSON decode.
	is($grabs, 2, 'the setting value keys both lookups');
	is($row_reads, 1, 'the merged-row fallback is read once across two calls');

	$raw = '[{"name":"fixture_one"}]';
	my $c = subs::agent_tool_active_definitions();
	isnt($a, $c, 'a changed setting is a new cache key');
	is($grabs, 3, 'and the changed setting is read again');
}

# ---- the definition compile cache -----------------------------------------
{
	my $source = subs::agent_tool_reading_source({
		name => 'cache_check', target => 'cache.check', app => 'appointment',
		words => 'read the cache fixture', desc => 'a cache fixture reading',
	});
	my $valid = subs::agent_tool_definition_validate($source);
	ok($valid->{'ok'}, 'the fixture reading compiles') or diag explain $valid->{'errors'};
	my $definition = {
		name => $valid->{'name'},
		source => $valid->{'source'},
		compiled => $valid->{'compiled'},
		spec_hash => $valid->{'hash'},
	};

	$Manager::guide_definition_compile_count = 0;
	my $c = BenchFakeController->new;
	my $r1 = Manager::_guide_definition_execute($c, $definition, {}, {});
	my $r2 = Manager::_guide_definition_execute($c, $definition, {}, {});
	ok(ref $r1 eq 'HASH' && ($r1->{'ok'} || $r1->{'gesture'}), 'the fixture runs the first time');
	ok(ref $r2 eq 'HASH' && ($r2->{'ok'} || $r2->{'gesture'}), 'and the second time');
	is($Manager::guide_definition_compile_count, 1,
		'a stable source compiles once across two runs (the cache is warm)');
}

done_testing();
