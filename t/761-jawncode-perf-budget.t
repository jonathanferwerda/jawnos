# tests-for: perl/help.pl lib/JawnOS/Manager/Part29.pm scripts/jawncode_bench.pl docs/jawncode-retrieval.md
# covers:    Stage 3B performance budget at 100k compact definitions. The
#            prompt lists the app's own rows plus at most K retrieved rows, and
#            both builders stay under a stated line and character budget while
#            the matching definition is present and a distant one is absent.
#            definition_verb_names/live_verb_names read the compact snapshot
#            (the fallback is armed to die); the fallback still answers when the
#            index functions return undef; the capabilities tool finds the
#            matching definition; an unlisted definition stays on the allow-list
#            and resolves for execution. The bounded recent-definition hot set
#            lists a recently run name on a turn whose words do not match it.
#            Fixtures only - no real database, numbers or addresses.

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

# The mockable names must exist before a `local *` can replace them.
subs::preload($_) for qw(
	agent_tool_active_definitions agent_tool_active_bindings agent_tool_active_gestures
	jawncode_index_snapshot jawncode_index_search
);

package BenchFakeController;
sub new { return bless {}, shift }

package main;

my $QUESTION = 'start the griddle sausages cooking';
my $K = $help::DEFINITION_PROMPT_TOP_K;
my $N = 100_000;

# The budget this test enforces: the app's own rows (none in the sample turn)
# plus K retrieved rows plus a fixed scaffolding allowance of 10 lines, and
# 6,000 characters for either builder. The measured output is far below both;
# the point is that neither grows with N.
my $LINE_BUDGET = $K + 10;
my $CHAR_BUDGET = 6000;

# One compact shape shared by every synthetic row: compaction/prompt code only
# reads it, so the fixture does not multiply memory.
my $SHARED_SLOTS = { folder => { type => 'string', required => 1 } };

sub compact_row {
	my ($name, %opt) = @_;
	return {
		name => $name, uuid => '', kind => 'capability',
		surfaces => $opt{'surfaces'} // [ 'guide' ],
		app => $opt{'app'} // '', group => $opt{'group'} // '',
		words => $opt{'words'} // ('synthetic words ' . $name),
		desc => $opt{'desc'} // ('a synthetic ability named ' . $name),
		slots => $opt{'slots'} // $SHARED_SLOTS,
		source_hash => '', spec_hash => '', updated => 0,
	};
}

# 100k compact definitions plus the one the sample names and one scoped to email.
my @ROWS;
for my $i (1 .. $N) {
	push @ROWS, compact_row('bench_cap_' . $i,
		words => 'synthetic words ' . $i, desc => 'synthetic capability ' . $i);
}
push @ROWS, compact_row('grill_sausages',
	words => 'griddle sausages cooking breakfast',
	desc => 'cook the sausages on the griddle',
	slots => { minutes => { type => 'number', required => 1 } });
push @ROWS, compact_row('mail_digest',
	words => 'mail digest inbox', desc => 'read the mail digest', app => 'email');

my %BY_NAME = map { ($_->{'name'} => $_) } @ROWS;

# The Stage 1 API as the prompt sees it: a compact snapshot, and a search that
# returns only rows carrying the turn's words (or the app catalogue for empty
# terms). The coderefs count their calls so the test can assert the prompt asked
# a bounded number of times; each block localizes them into place.
sub mock_snapshot {
	my ($calls) = @_;
	return sub {
		$calls->{'snapshot'}++;
		return { version => 't761', rows => \@ROWS, by_name => \%BY_NAME };
	};
}

sub mock_search {
	my ($calls) = @_;
	return sub {
		my ($terms, $opts) = @_;
		$calls->{'search'}++;
		$opts = {} unless ref $opts eq 'HASH';
		my $limit = $opts->{'limit'} // 20;
		my $want_app = $opts->{'app'} // '';
		my @hits;
		if (ref $terms eq 'ARRAY' && @$terms) {
			foreach my $r (@ROWS) {
				next if length $want_app && ($r->{'app'} // '') ne $want_app;
				my $blob = lc(join(' ', $r->{'name'}, $r->{'words'}, $r->{'desc'}));
				next unless grep { index($blob, lc $_) >= 0 } @$terms;
				push @hits, $r;
				last if @hits >= $limit;
			}
		}
		elsif (length $want_app) {
			foreach my $r (@ROWS) {
				next unless ($r->{'app'} // '') eq $want_app;
				push @hits, $r;
				last if @hits >= $limit;
			}
		}
		return \@hits;
	};
}

# One approved definition in the shape agent_tool_active_definitions returns.
sub fake_full_def {
	my ($name, %opt) = @_;
	my $desc = $opt{'desc'} // ('a synthetic ability named ' . $name);
	my $words = $opt{'words'} // ('synthetic ' . $name);
	return {
		name => $name, desc => $desc, words => $words,
		compiled => {
			kind => 'capability',
			capability => {
				name => $name, desc => $desc, words => [ $words ],
				surfaces => $opt{'surfaces'} // [ 'guide' ],
				app => $opt{'app'} // '',
				slots => { folder => { type => 'string', required => 1 } },
				body => [ { prim => 'say', text => 'ok' } ],
			},
		},
	};
}

# ---- the prompt is bounded at 100k ------------------------------------------
{
	help::retrieval_recent_clear();
	my %calls = (snapshot => 0, search => 0);
	local *subs::jawncode_index_snapshot = mock_snapshot(\%calls);
	local *subs::jawncode_index_search = mock_search(\%calls);
	local *subs::setting_grabber = sub { return '[]' };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	local *subs::agent_tool_active_definitions = sub { die 'the index path decoded a full spec' };

	my $live = help::live_ability_lines('guide', '', $QUESTION);
	my $live_lines = () = $live =~ /\n/g;
	ok($live_lines <= $LINE_BUDGET,
		"the live block is bounded by app-scoped + K + scaffolding (<= $LINE_BUDGET lines)");
	ok(length($live) <= $CHAR_BUDGET,
		"the live block stays under the $CHAR_BUDGET character budget");
	like($live, qr/^  grill_sausages(?: -|$)/m,
		'the definition the question names is listed');
	unlike($live, qr/bench_cap_77777/,
		'a distant non-matching definition is not listed');
	like($live, qr/Only abilities matching this turn are listed/,
		'the live block says the list is narrowed');

	my $live_search_calls = $calls{'search'};
	is($live_search_calls, 1,
		'one global index search answers the live block');
	cmp_ok($calls{'snapshot'}, '<=', 3,
		'the snapshot is asked a bounded number of times');

	my $learned = help::learned_tool_lines(1, 'guide', '', $QUESTION);
	my $learned_lines = () = $learned =~ /\n/g;
	ok($learned_lines <= $LINE_BUDGET,
		"the learned block is bounded (<= $LINE_BUDGET lines)");
	ok(length($learned) <= $CHAR_BUDGET,
		"the learned block stays under the $CHAR_BUDGET character budget");
	like($learned, qr/"action":"grill_sausages"/,
		'the learned block retrieves the same definition');
	unlike($learned, qr/"action":"bench_cap_77777"/,
		'and leaves the distant one out');
	is($calls{'search'}, 2,
		'one more index search answers the learned block');

	# The app-scoped rows are the first term of the budget: an app row is
	# offered even when the turn's words do not name it.
	my $scoped = help::live_ability_lines('guide', 'email', 'tidy the folders');
	like($scoped, qr/^  mail_digest(?: -|$)/m,
		'an app-scoped definition is always offered');
	my $scoped_lines = () = $scoped =~ /\n/g;
	ok($scoped_lines <= 1 + $LINE_BUDGET,
		'app-scoped rows add to the same bounded budget');
}

# ---- the allow-list reads the compact snapshot ------------------------------
{
	my %calls = (snapshot => 0, search => 0);
	local *subs::jawncode_index_snapshot = mock_snapshot(\%calls);
	local *subs::jawncode_index_search = mock_search(\%calls);
	local *subs::setting_grabber = sub { return '[]' };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	# The fallback is not merely unused: reading it is a failure.
	local *subs::agent_tool_active_definitions = sub { die 'the allow-list decoded a full spec' };

	my $defs = help::definition_verb_names('guide');
	is(scalar @{$defs}, $N + 2,
		'the compact snapshot supplies every definition to the allow-list');
	ok((grep { ($_->{'name'} // '') eq 'bench_cap_' . $N } @{$defs}),
		'including the last row');

	my $verbs = help::live_verb_names('guide');
	ok($verbs->{'bench_cap_' . $N}, 'the live verb set carries the whole snapshot');
	ok($verbs->{'grill_sausages'}, 'and the matching definition');
}

# ---- the fallback still answers when the index returns undef ---------------
{
	help::retrieval_recent_clear();
	my @small;
	for my $i (1 .. 50) {
		push @small, fake_full_def('fallback_cap_' . $i,
			words => 'synthetic words ' . $i, desc => 'synthetic capability ' . $i);
	}
	push @small, fake_full_def('grill_sausages',
		words => 'griddle sausages cooking breakfast',
		desc => 'cook the sausages on the griddle');

	local *subs::setting_grabber = sub { return '[]' };
	local *subs::agent_tool_active_definitions = sub { return \@small };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	local *subs::jawncode_index_snapshot = sub { return undef };
	local *subs::jawncode_index_search = sub { return undef };

	my $live = help::live_ability_lines('guide', '', $QUESTION);
	like($live, qr/^  grill_sausages(?: -|$)/m,
		'the fallback retrieves the definition the question names');
	unlike($live, qr/fallback_cap_50/,
		'and leaves a distant row out');

	# An unlisted definition is still on the allow-list and still resolves for
	# execution: retrieval narrows the prompt, never what may run.
	ok(help::live_verb_names('guide')->{'fallback_cap_42'},
		'a definition the prompt did not list is still allowed by name');
	my $lookup = Manager::_guide_definition_lookup('fallback_cap_42');
	ok(ref $lookup eq 'HASH' && ($lookup->{'name'} // '') eq 'fallback_cap_42',
		'and the executor still looks it up by name');
	my $result = Manager::guide_verb_execute(
		BenchFakeController->new, { action => 'fallback_cap_42' }, {});
	ok(ref $result eq 'HASH',
		'the exact-named definition reaches the definition executor');
	unlike($result->{'error'} // '', qr/no such command/,
		'and is not refused as an unknown command');
}

# ---- capabilities finds the matching definition -----------------------------
{
	help::retrieval_recent_clear();
	my %calls = (snapshot => 0, search => 0);
	local *subs::jawncode_index_snapshot = mock_snapshot(\%calls);
	local *subs::jawncode_index_search = mock_search(\%calls);
	local *subs::setting_grabber = sub { return '[]' };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	local *subs::agent_tool_active_definitions = sub { die 'capabilities decoded a full spec' };

	my $speech = Manager::guide_verb_execute(
		BenchFakeController->new,
		{ action => 'capabilities', query => $QUESTION }, {});
	like($speech, qr/grill_sausages/,
		'capabilities finds the definition by the person\'s object words');
	ok($calls{'search'} >= 1, 'and asked the index');
}

# ---- the bounded recent-definition hot set ----------------------------------
{
	help::retrieval_recent_clear();
	ok(help::retrieval_note_recent('bench_cap_4242'), 'a name can be noted as recent');
	is_deeply(help::retrieval_recent_names(), [ 'bench_cap_4242' ],
		'the recent set carries it');
	ok(!help::retrieval_note_recent('Not A Name!'), 'an invalid name is refused');

	for my $i (1 .. 15) { help::retrieval_note_recent('recent_cap_' . $i); }
	is(scalar @{ help::retrieval_recent_names() }, $help::RETRIEVAL_RECENT_MAX,
		'the recent set is bounded');
	help::retrieval_note_recent('recent_cap_15');
	my @names = @{ help::retrieval_recent_names() };
	is($names[0], 'recent_cap_15', 'a repeated recent name moves to the front');
	is(scalar(grep { $_ eq 'recent_cap_15' } @names), 1, 'and is not duplicated');

	# A turn whose words do not match the recent name still lists it. The index
	# search returns no row for "tidy the folders"; the snapshot's by_name map
	# and the recent promotion put bench_cap_4242 back.
	help::retrieval_recent_clear();
	help::retrieval_note_recent('bench_cap_4242');
	my %calls = (snapshot => 0, search => 0);
	local *subs::jawncode_index_snapshot = mock_snapshot(\%calls);
	local *subs::jawncode_index_search = mock_search(\%calls);
	local *subs::setting_grabber = sub { return '[]' };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::agent_tool_active_gestures = sub { return [] };
	local *subs::agent_tool_active_definitions = sub { die 'the hot set decoded a full spec' };

	my $hot = help::live_ability_lines('guide', '', 'tidy the folders');
	like($hot, qr/^  bench_cap_4242(?: -|$)/m,
		'a recent definition is listed on a turn whose words do not match it');
	unlike($hot, qr/bench_cap_77777/,
		'and the hot set does not drag in unrelated rows');

	# The executor notes a definition only when it actually ran. The lookup and
	# execute are stubbed so this asserts the wiring, not the compiler.
	help::retrieval_recent_clear();
	{
		local *Manager::_guide_definition_lookup = sub { return { name => $_[0] } };
		local *Manager::_guide_definition_execute = sub { return { ok => 1 } };
		local *subs::setting_grabber = sub { return '[]' };
		local *subs::agent_tool_active_bindings = sub { return [] };
		local *subs::agent_tool_active_gestures = sub { return [] };
		my $result = Manager::guide_verb_execute(
			BenchFakeController->new, { action => 'recent_fixture' }, {});
		ok(ref $result eq 'HASH' && $result->{'ok'}, 'the fixture definition ran');
		is_deeply(help::retrieval_recent_names(), [ 'recent_fixture' ],
			'a definition that ran is noted as recent');
	}
	{
		help::retrieval_recent_clear();
		local *Manager::_guide_definition_lookup = sub { return { name => $_[0] } };
		local *Manager::_guide_definition_execute = sub { return { ok => 0, error => 'refused' } };
		local *subs::setting_grabber = sub { return '[]' };
		local *subs::agent_tool_active_bindings = sub { return [] };
		local *subs::agent_tool_active_gestures = sub { return [] };
		Manager::guide_verb_execute(
			BenchFakeController->new, { action => 'refused_fixture' }, {});
		is_deeply(help::retrieval_recent_names(), [],
			'a definition that did not run is not noted');
	}

	help::retrieval_recent_clear();
}

done_testing();
