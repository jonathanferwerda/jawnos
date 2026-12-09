# tests-for: perl/help.pl lib/JawnOS/Manager/Part29.pm scripts/jawncode_bench.pl docs/jawncode-retrieval.md
# covers:    Stage 2 bounded definition retrieval. With 10k approved definitions
#            the prompt lists the app's own rows plus the top K for the turn's
#            object words, not the whole shelf; a matching definition is found
#            and a distant one is not; the capabilities tool searches the same
#            rows; the fallback (no jawncode_index_*) and the Stage 1 index both
#            work; and the allow-list still names every definition so an
#            exact-named one runs, reading the compact snapshot without decoding
#            a full spec. Fixtures only - no real database, numbers or
#            addresses.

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
require JawnOS::Domain::Loader;

# The mockable domain subs must exist before a `local *` can replace them.
subs::preload($_) for qw(
	agent_tool_active_definitions agent_tool_active_bindings agent_tool_active_gestures
	agent_tool_active_cache_clear _agent_tool_rows
);

package BenchFakeController;
sub new { return bless {}, shift }

package main;

# One approved definition in the shape agent_tool_active_definitions returns.
sub fake_full_def {
	my ($name, %opt) = @_;
	my $desc = $opt{'desc'} // ('a synthetic ability named ' . $name);
	my $words = $opt{'words'} // ('synthetic ' . $name);
	my $app = $opt{'app'} // '';
	my $surfaces = $opt{'surfaces'} // [ 'guide' ];
	return {
		name => $name,
		desc => $desc,
		words => $words,
		compiled => {
			kind => 'capability',
			capability => {
				name => $name,
				desc => $desc,
				words => [ $words ],
				surfaces => $surfaces,
				app => $app,
				slots => { folder => { type => 'string', required => 1 } },
				body => [ { prim => 'say', text => 'ok' } ],
			},
		},
	};
}

# 10k unrelated definitions, one the question names, and one scoped to email.
sub fake_house {
	my ($n) = @_;
	my @out;
	for my $i (1 .. $n) {
		push @out, fake_full_def('bench_cap_' . $i,
			desc => 'synthetic capability ' . $i,
			words => 'synthetic words ' . $i);
	}
	push @out, fake_full_def('grill_sausages',
		desc => 'cook the sausages on the griddle',
		words => 'griddle sausages cooking breakfast');
	push @out, fake_full_def('mail_digest',
		desc => 'read the mail digest',
		words => 'mail digest inbox',
		app => 'email');
	return \@out;
}

my $QUESTION = 'start the griddle sausages cooking';
my $K = $help::DEFINITION_PROMPT_TOP_K;
ok($K >= 10 && $K <= 50, 'the retrieval K is small and sensible');

my $house = fake_house(10000);

{
	# The fallback: no Stage 1 index is mapped or available.
	local *subs::setting_grabber = sub { return '[]' };
	local *subs::agent_tool_active_definitions = sub { return $house };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	# The index is present now, so `provides` no longer masks it. Both index
	# calls answer undef, which is the fallback state _jawncode_index_call
	# understands.
	local *subs::jawncode_index_snapshot = sub { return undef };
	local *subs::jawncode_index_search   = sub { return undef };

	my $live = help::live_ability_lines('guide', '', $QUESTION);
	like($live, qr/^  grill_sausages(?: -|$)/m,
		'the definition the question names is retrieved');
	unlike($live, qr/bench_cap_9999/,
		'a distant non-matching definition is not listed');
	like($live, qr/Only abilities matching this turn are listed/,
		'the live block says the list is narrowed');

	my @shown = $live =~ /^  (bench_cap_\d+|grill_sausages|mail_digest)(?:\s|$)/mg;
	cmp_ok(scalar @shown, '<=', 2 * $K, 'the prompt lists at most the top K');
	cmp_ok(scalar @shown, '>=', 1, 'and at least the match');

	my $learned = help::learned_tool_lines(1, 'guide', '', $QUESTION);
	like($learned, qr/"action":"grill_sausages"/,
		'the learned block retrieves the same definition');
	unlike($learned, qr/"action":"bench_cap_9999"/,
		'and leaves the distant one out');

	# The app-scoped rows come first even when the question names nothing there.
	my $scoped = help::live_ability_lines('guide', 'email', 'tidy the folders');
	like($scoped, qr/^  mail_digest(?: -|$)/m,
		'an app-scoped definition is always offered');
	unlike($scoped, qr/grill_sausages/,
		'and a row for another app is not');

	# A named app does not hide the top-K for the turn's own words: the
	# app's rows and the match from another app both appear.
	my $both = help::live_ability_lines('guide', 'email', $QUESTION);
	like($both, qr/^  mail_digest(?: -|$)/m,
		'an app-scoped row participates beside the turn\'s matches');
	like($both, qr/^  grill_sausages(?: -|$)/m,
		'and the matching row from another app is still listed');

	# A no-hit question does not fall back to the whole shelf.
	my $none = help::live_ability_lines('guide', '', 'tidy the folders');
	unlike($none, qr/bench_cap_\d+/, 'a no-hit question lists no distant rows');

	# The capabilities tool searches the same definitions by object word.
	my $speech = Manager::guide_verb_execute(
		BenchFakeController->new,
		{ action => 'capabilities', query => $QUESTION }, {});
	like($speech, qr/grill_sausages/,
		'capabilities finds the definition by the person\'s object words');

	# The allow-list is not narrowed: an exact-named definition still runs.
	my @named = grep { ($_->{'name'} // '') eq 'grill_sausages' }
		@{ help::definition_verb_names('guide') };
	is(scalar @named, 1, 'the exact-named definition is still on the allow-list');
	ok(help::live_verb_names('guide')->{'grill_sausages'},
		'and the live verb set still carries it');
	ok(help::live_verb_names('guide')->{'bench_cap_9999'},
		'a definition the prompt did not list is still allowed by name');
}

{
	# The Stage 1 API path: a local mock of snapshot/search. The compact rows
	# carry no `compiled`, which is exactly the shape the index returns.
	my $compact = [
		{
			name => 'grill_sausages', uuid => 'u-grill', kind => 'capability',
			surfaces => [ 'guide' ], app => '', group => 'records',
			words => 'griddle sausages cooking',
			desc => 'cook the sausages on the griddle',
			slots => { minutes => { type => 'number', required => 1 } },
			source_hash => '', spec_hash => '', updated => 0,
		},
		{
			name => 'folder_tidy', uuid => 'u-fold', kind => 'capability',
			surfaces => [ 'guide' ], app => '', group => 'records',
			words => 'tidy the folders',
			desc => 'tidy the folders',
			slots => {}, source_hash => '', spec_hash => '', updated => 0,
		},
		{
			name => 'mail_digest', uuid => 'u-mail', kind => 'capability',
			surfaces => [ 'guide' ], app => 'email', group => 'records',
			words => 'mail digest inbox',
			desc => 'read the mail digest',
			slots => {}, source_hash => '', spec_hash => '', updated => 0,
		},
	];
	local *subs::setting_grabber = sub { return '[]' };
	local *subs::agent_tool_active_definitions = sub { return [] };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	local *subs::provides = sub {
		my ($n) = @_;
		return ($n eq 'jawncode_index_snapshot' || $n eq 'jawncode_index_search') ? 1 : 0;
	};
	local *subs::jawncode_index_snapshot = sub {
		return { version => 1, rows => $compact, by_name => {} };
	};
	local *subs::jawncode_index_search = sub {
		my ($terms, $opts) = @_;
		$opts = {} unless ref $opts eq 'HASH';
		my $want_app = $opts->{'app'} // '';
		my @hits;
		foreach my $r (@$compact) {
			next if length $want_app && ($r->{'app'} // '') ne $want_app;
			my $blob = lc(join(' ', $r->{'name'} // '', $r->{'words'} // '', $r->{'desc'} // ''));
			my $score = 0;
			foreach my $t (@{ ref $terms eq 'ARRAY' ? $terms : [] }) {
				$score++ if index($blob, lc $t) >= 0;
			}
			# An empty term list is the bounded catalogue the real index
			# returns for a named app; a term list keeps only true matches.
			push @hits, $r if $score || !@{ ref $terms eq 'ARRAY' ? $terms : [] };
		}
		return \@hits;
	};

	my $live = help::live_ability_lines('guide', '', $QUESTION);
	like($live, qr/^  grill_sausages - cook the sausages on the griddle$/m,
		'the index snapshot supplies the compact row and its desc');
	unlike($live, qr/folder_tidy/, 'a non-matching index row is not listed');

	# The index path also keeps the app-scoped rows beside the global top-K.
	my $both = help::live_ability_lines('guide', 'email', $QUESTION);
	like($both, qr/^  mail_digest - read the mail digest$/m,
		'the index app query supplies the scoped row');
	like($both, qr/^  grill_sausages(?: -|$)/m,
		'beside the global term match');

	my $speech = Manager::guide_verb_execute(
		BenchFakeController->new,
		{ action => 'capabilities', query => $QUESTION }, {});
	like($speech, qr/grill_sausages/,
		'capabilities uses the index search too');
}

{
	# The allow-list reads the compact snapshot: name and surfaces are all it
	# needs, so no full spec is decoded. The fallback is armed to die, which
	# proves live_verb_names did not touch it.
	my $compact = [
		map { { name => 'bench_cap_' . $_, surfaces => [ 'voice' ] } } 1 .. 10000
	];
	local *subs::setting_grabber = sub { return '[]' };
	local *subs::agent_tool_active_definitions = sub { die 'the fallback decoded a spec' };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	local *subs::jawncode_index_snapshot = sub {
		return { version => 'fixture', rows => $compact, by_name => {} };
	};

	my $verbs = help::live_verb_names('voice');
	my @names = grep { /^bench_cap_\d+$/ } keys %{$verbs};
	is(scalar @names, 10000,
		'the compact snapshot supplies every voice definition to the allow-list');
	ok($verbs->{'bench_cap_9999'}, 'including the last row');
}

{
	# Snapshot absent: the approved rows still answer the allow-list, through
	# their compiled bundle as before.
	local *subs::setting_grabber = sub { return '[]' };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	local *subs::agent_tool_active_definitions = sub {
		return [ fake_full_def('fallback_voice', surfaces => [ 'voice' ]) ];
	};
	local *subs::jawncode_index_snapshot = sub { return undef };

	my $verbs = help::live_verb_names('voice');
	ok($verbs->{'fallback_voice'},
		'the approved rows answer when the snapshot is absent');
}

done_testing();
