# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Memory.pm
# covers:    The Guide's answer to a disambiguation question. guide_ask_candidates
#           numbers the shown contenders (or asks a yes/no when exactly one is
#           left), the picker reads ordinals, numbers, kind words and unambiguous
#           names, and refuses to guess between two same-named contenders. The
#           resolver consumes the stored pending choice: a pick rewrites the app
#           and clears it, a negative single reply says Okay, and unrelated or
#           unclear words fall through without choosing. An ambiguous ask from the
#           resolver stores the choice so the next turn can select it.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	guide_ask_candidates guide_resolve_action guide_resolve_target guide_target_label
	guide_memory_load guide_memory_save guide_memory_note
	guide_memory_pending_get guide_memory_pending_set guide_memory_pending_clear guide_choice_rescue
	guide_memory_recall
	memory_new memory_normalize memory_focus_update memory_storage_form
	memory_recall_query memory_recall_bounds memory_recall_period
	db_query db_insert update_database setting_setter setting_grabber rightNow device_setter
);

# One schema pass, then a clean set of guide memories so a pending choice never
# leaks in from another test or a previous run.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-choice-test' });
subs::update_database({});
subs::db_query("delete from settings where app = ? and setting like ?", '__president', 'guide_memory_%');

my $CLOCK = 1_800_000_000_000;
my $DEVICE = 'guide-choice-test';

my %CAND = (
	music => { kind => 'app', app => 'music', uuid => 'u-music', name => 'Music', construct => '', label => 'Music', score => 100 },
	club  => { kind => 'club', app => 'music_club', uuid => 'u-club', name => 'The Club', construct => 'club', label => 'The Club', score => 95 },
	north => { kind => 'club', app => 'club_north', uuid => 'u-north', name => 'North Club', construct => 'club', label => 'North Club', score => 100 },
	south => { kind => 'club', app => 'club_south', uuid => 'u-south', name => 'South Club', construct => 'club', label => 'South Club', score => 100 },
	garden_a => { kind => 'garden', app => 'garden_alpha', uuid => 'u-ga', name => 'Garden', construct => 'garden', label => 'Garden', score => 100 },
	garden_b => { kind => 'garden', app => 'garden_beta', uuid => 'u-gb', name => 'Garden', construct => 'garden', label => 'Garden', score => 100 },
);

# The shown shortlist is what the resolver stores, so build pending choices from
# guide_ask_candidates rather than hand-writing labels the question would replace.
sub shown {
	my @candidates = @_;
	return subs::guide_ask_candidates('pick', \@candidates)->{'candidates'} || [];
}

sub fresh_pending {
	my ($candidates, %extra) = @_;
	return {
		question => 'Which one did you mean?',
		action => { action => 'open_app', app => 'club' },
		candidates => $candidates,
		single => 0,
		asked_at => $CLOCK,
		turn_uuid => '',
		%extra,
	};
}

# ---------------------------------------------------------------- the question
{
	my $ask = subs::guide_ask_candidates('club', [ $CAND{music}, $CAND{club} ]);
	is($ask->{'action'}, 'ask', 'two contenders are an ask');
	is($ask->{'single'}, 0, 'two contenders are not a yes/no');
	like($ask->{'text'}, qr/^Which one did you mean:/, 'the question opens with a short prompt');
	like($ask->{'text'}, qr/1\) /, 'option 1 is numbered');
	like($ask->{'text'}, qr/; 2\) /, 'option 2 is numbered');
	is(scalar @{ $ask->{'candidates'} }, 2, 'both shown contenders are returned');
	is($ask->{'candidates'}[0]{'app'}, 'music', 'the first contender is first');
	like($ask->{'candidates'}[0]{'label'}, qr/Music/, 'and carries a label');

	my $one = subs::guide_ask_candidates('the club', [ $CAND{club} ]);
	is($one->{'action'}, 'ask', 'one contender is still an ask');
	is($one->{'single'}, 1, 'but it is a yes/no');
	like($one->{'text'}, qr/^Did you mean .*The Club/, 'asked as "Did you mean ...?"');
	is(scalar @{ $one->{'candidates'} }, 1, 'with its one candidate');

	my $none = subs::guide_ask_candidates('xyzzy', []);
	is($none->{'action'}, 'ask', 'an unknown name is an ask');
	is($none->{'single'}, 0, 'not a yes/no');
	is_deeply($none->{'candidates'}, [], 'with no candidates to store');
	like($none->{'text'}, qr/I do not know "xyzzy" yet/, 'and says it does not know the name');
}

# ---------------------------------------------------------------- the picker
{
	my @cases = (
		{ name => 'a bare number picks the first',      text => '1',             cands => [ $CAND{music}, $CAND{club} ], want => 0 },
		{ name => 'a bare number picks the second',     text => '2',             cands => [ $CAND{music}, $CAND{club} ], want => 1 },
		{ name => 'a number word picks the second',     text => 'two',           cands => [ $CAND{music}, $CAND{club} ], want => 1 },
		{ name => '"first" picks the first',             text => 'first',         cands => [ $CAND{music}, $CAND{club} ], want => 0 },
		{ name => '"1st" picks the first',               text => '1st',           cands => [ $CAND{music}, $CAND{club} ], want => 0 },
		{ name => '"the second one" picks the second',  text => 'the second one',cands => [ $CAND{music}, $CAND{club} ], want => 1 },
		{ name => '"#2" picks the second',              text => '#2',            cands => [ $CAND{music}, $CAND{club} ], want => 1 },
		{ name => '"number two" picks the second',      text => 'number two',    cands => [ $CAND{music}, $CAND{club} ], want => 1 },
		{ name => 'a kind word picks the club',         text => 'the club',      cands => [ $CAND{music}, $CAND{club} ], want => 1 },
		{ name => 'an app name picks its candidate',    text => 'music',         cands => [ $CAND{music}, $CAND{club} ], want => 0 },
		{ name => 'a label phrase picks its candidate', text => 'the music one', cands => [ $CAND{music}, $CAND{club} ], want => 0 },
		{ name => '"fourth" picks the fourth',          text => 'fourth',        cands => [ $CAND{music}, $CAND{club}, $CAND{north}, $CAND{south} ], want => 3 },
		{ name => '"#4" picks the fourth',              text => '#4',            cands => [ $CAND{music}, $CAND{club}, $CAND{north}, $CAND{south} ], want => 3 },
	);
	for my $case (@cases) {
		my ($pick, $why) = subs::_guide_choice_pick(
			{ candidates => $case->{'cands'}, single => 0 }, $case->{'text'});
		is($pick, $case->{'want'}, $case->{'name'});
		is($why, '', $case->{'name'} . ' (no ambiguity)');
	}

	my ($same_pick, $same_why) = subs::_guide_choice_pick(
		{ candidates => [ $CAND{garden_a}, $CAND{garden_b} ], single => 0 }, 'the garden one');
	ok(!defined $same_pick, 'two same-named candidates are not guessed between');
	is($same_why, 'unclear', 'and read as unclear');

	my ($miss_pick, $miss_why) = subs::_guide_choice_pick(
		{ candidates => [ $CAND{music}, $CAND{club} ], single => 0 }, 'completely unrelated xylophone');
	ok(!defined $miss_pick, 'unrelated words pick nothing');
	is($miss_why, 'unclear', 'and read as unclear');

	my $single = { candidates => [ $CAND{club} ], single => 1 };
	my ($yes, $yes_why) = subs::_guide_choice_pick($single, 'yes');
	is($yes, 0, '"yes" takes a single contender');
	is($yes_why, '', 'with no ambiguity');
	my ($no, $no_why) = subs::_guide_choice_pick($single, 'no');
	ok(!defined $no, '"no" declines a single contender');
	is($no_why, 'negative', 'and reads as a negative');
	my ($named, $named_why) = subs::_guide_choice_pick($single, 'yes, the club');
	is($named, 0, 'a single contender can still be named after "yes"');
	is($named_why, '', 'with no ambiguity');
}

# ---------------------------------------------------------------- resolver: ask stores, reply picks
{
	local $subs::device = $DEVICE;
	local *subs::rightNow = sub { $CLOCK };
	local *subs::device_setter = sub { $DEVICE };
	my $conv = 'choice-integration';
	subs::guide_memory_pending_clear($conv);

	# The house index is ambiguous for "the club"; the resolver must ask and
	# remember what it asked. The stub persists for both calls, but the second
	# call's app is a selection, so it is resolved before the target lookup.
	local *subs::guide_resolve_target = sub {
		return { ok => 0, reason => 'ambiguous', candidates => [ $CAND{music}, $CAND{club} ] };
	};

	my $ask = subs::guide_resolve_action({ action => 'open_app', app => 'the club' },
		conversation => $conv, question => 'open the club');
	is($ask->{'action'}, 'ask', 'an ambiguous target becomes an ask');
	like($ask->{'text'}, qr/1\) /, 'the ask is numbered');

	my $stored = subs::guide_memory_pending_get($conv);
	ok(ref $stored eq 'HASH', 'the ambiguous ask stores a pending choice');
	is($stored->{'single'}, 0, 'as a multi choice');
	is(scalar @{ $stored->{'candidates'} }, 2, 'with both contenders');
	is($stored->{'action'}{'action'}, 'open_app', 'and the action it was about to run');
	is($stored->{'question'}, 'open the club', 'and the question that asked it');

	my $picked = subs::guide_resolve_action({ action => 'open_app', app => '2' },
		conversation => $conv, question => '2');
	is($picked->{'action'}, 'open_app', 'the follow-up keeps the action kind');
	is($picked->{'app'}, 'music_club', 'the reply rewrites the app to the chosen contender');
	is($picked->{'app_uuid'}, 'u-club', 'and carries its uuid');
	like($picked->{'app_label'}, qr/The Club/, 'and its label');
	ok(!defined subs::guide_memory_pending_get($conv), 'and the pending choice is cleared');

	# A multi choice accepts a named reply too.
	subs::guide_memory_pending_set($conv, fresh_pending(shown($CAND{music}, $CAND{club})));
	my $named = subs::guide_resolve_action({ action => 'open_app', app => 'the club' },
		conversation => $conv, question => 'the club');
	is($named->{'app'}, 'music_club', 'a named reply picks the same contender');
	ok(!defined subs::guide_memory_pending_get($conv), 'and clears the choice');

	# The stored action is the request being answered. A follow-up that only
	# names the target keeps the arguments the model did not repeat.
	my $arg_conv = 'choice-args';
	subs::guide_memory_pending_set($arg_conv, fresh_pending(
		shown($CAND{music}, $CAND{club}),
		action => { action => 'update', app => 'club', delay => '5 minutes' },
	));
	my $arg_pick = subs::guide_resolve_action({ action => 'update', app => '2' },
		conversation => $arg_conv, question => '2');
	is($arg_pick->{'action'}, 'update', 'the follow-up keeps the pending verb');
	is($arg_pick->{'app'}, 'music_club', 'and the chosen target');
	is($arg_pick->{'delay'}, '5 minutes', 'and the pending arguments the model did not repeat');
	ok(!defined subs::guide_memory_pending_get($arg_conv), 'and clears the choice');

	my $override_conv = 'choice-args-override';
	subs::guide_memory_pending_set($override_conv, fresh_pending(
		shown($CAND{music}, $CAND{club}),
		action => { action => 'update', app => 'club', delay => '5 minutes' },
	));
	my $override = subs::guide_resolve_action(
		{ action => 'update', app => '2', delay => '9 minutes' },
		conversation => $override_conv, question => '2, but 9 minutes');
	is($override->{'delay'}, '9 minutes', 'a newly stated argument overrides the stored one');
}

# ---------------------------------------------------------------- rescue: prose instead of an action
{
	local $subs::device = $DEVICE;
	local *subs::rightNow = sub { $CLOCK };
	local *subs::device_setter = sub { $DEVICE };

	my $conv = 'choice-rescue';
	subs::guide_memory_pending_set($conv, fresh_pending(
		shown($CAND{music}, $CAND{club}),
		action => { action => 'update', app => 'club', delay => '5 minutes' },
	));
	my $rescued = subs::guide_choice_rescue(
		{ action => 'say', text => 'The second one is the club.' },
		conversation => $conv, question => 'the second one');
	is($rescued->{'action'}, 'update', 'a prose reply is rescued into the pending action');
	is($rescued->{'app'}, 'music_club', 'with the chosen target');
	is($rescued->{'delay'}, '5 minutes', 'and the stored arguments');
	ok(!defined subs::guide_memory_pending_get($conv), 'and the choice is cleared');

	# A real model action is never overridden.
	subs::guide_memory_pending_set($conv, fresh_pending(shown($CAND{music}, $CAND{club})));
	my $kept = subs::guide_choice_rescue(
		{ action => 'open_app', app => 'music' },
		conversation => $conv, question => 'the second one');
	ok(!defined $kept, 'a normal action is left to the resolver');

	# A non-selection is left to the model.
	my $aside = subs::guide_choice_rescue(
		{ action => 'say', text => 'Here is the weather.' },
		conversation => $conv, question => 'what is the weather');
	ok(!defined $aside, 'an unrelated prose reply is not rescued');

	# A negative single reply still cancels.
	my $no_conv = 'choice-rescue-no';
	subs::guide_memory_pending_set($no_conv, fresh_pending(shown($CAND{club}), single => 1));
	my $no = subs::guide_choice_rescue({ action => 'say', text => 'No?' },
		conversation => $no_conv, question => 'no');
	is($no->{'action'}, 'say', 'a negative rescue becomes a reply');
	is($no->{'text'}, 'Okay.', 'that says okay');
	ok(!defined subs::guide_memory_pending_get($no_conv), 'and clears the choice');

	# An empty model reply is rescued too.
	my $missing_conv = 'choice-rescue-missing';
	subs::guide_memory_pending_set($missing_conv, fresh_pending(shown($CAND{music}, $CAND{club})));
	my $missing = subs::guide_choice_rescue(undef,
		conversation => $missing_conv, question => '2');
	is($missing->{'app'}, 'music_club', 'no model action still selects the second');
}

# ---------------------------------------------------------------- resolver: yes / no / fall through
{
	local $subs::device = $DEVICE;
	local *subs::rightNow = sub { $CLOCK };
	local *subs::device_setter = sub { $DEVICE };

	my $yes_conv = 'choice-yes';
	subs::guide_memory_pending_set($yes_conv, fresh_pending(shown($CAND{club}), single => 1));
	my $yes = subs::guide_resolve_action({ action => 'open_app', app => 'yes' },
		conversation => $yes_conv, question => 'yes');
	is($yes->{'app'}, 'music_club', 'a yes to a single contender picks it');
	ok(!defined subs::guide_memory_pending_get($yes_conv), 'and clears the choice');

	my $no_conv = 'choice-no';
	subs::guide_memory_pending_set($no_conv, fresh_pending(shown($CAND{club}), single => 1));
	my $no = subs::guide_resolve_action({ action => 'open_app', app => 'no' },
		conversation => $no_conv, question => 'no');
	is($no->{'action'}, 'say', 'a no to a single contender becomes a reply');
	is($no->{'text'}, 'Okay.', 'that says okay');
	ok(!defined subs::guide_memory_pending_get($no_conv), 'and clears the choice');

	my $miss_conv = 'choice-miss';
	subs::guide_memory_pending_set($miss_conv, fresh_pending(shown($CAND{music}, $CAND{club})));
	my $miss = subs::guide_resolve_action({ action => 'open_app', app => 'zzqx unrelated 998877' },
		conversation => $miss_conv, question => 'zzqx unrelated 998877');
	ok($miss->{'app'} ne 'music' && $miss->{'app'} ne 'music_club',
		'unrelated words are not rewritten to a contender');
	ok(defined subs::guide_memory_pending_get($miss_conv), 'and the choice is kept');

	my $same_conv = 'choice-same';
	subs::guide_memory_pending_set($same_conv, fresh_pending(shown($CAND{garden_a}, $CAND{garden_b})));
	my $same = subs::guide_resolve_action({ action => 'open_app', app => 'garden' },
		conversation => $same_conv, question => 'garden');
	ok($same->{'app'} ne 'garden_alpha' && $same->{'app'} ne 'garden_beta',
		'two same-named contenders are not chosen');
	ok(defined subs::guide_memory_pending_get($same_conv), 'and the choice is kept for another try');
}

# ---------------------------------------------------------------- choice from recall
# A reply that names a period instead of a number ("the one from yesterday") picks
# the candidate whose name the recalled turn mentions, but never guesses when both
# candidates appear in that period.
{
	my $RECALL_NOW = 1_800_000_000_000;   # a Friday, so yesterday is in this week
	local $subs::device = $DEVICE;
	local *subs::rightNow = sub { $RECALL_NOW };
	local *subs::device_setter = sub { $DEVICE };
	local *subs::clock_zone_house = sub { 'UTC' };

	my $yesterday = $RECALL_NOW - 86_400_000;
	my $last_week = $RECALL_NOW - 7 * 86_400_000;

	my $conv = 'choice-recall';
	subs::guide_memory_pending_clear($conv);
	subs::db_query('delete from guide_turn where conversation = ?', $conv);
	subs::db_insert('guide_turn', {
		uuid => 'recall-club', timestamp => $yesterday, device => $DEVICE,
		conversation => $conv, surface => 'act', question => 'what about the club',
		answer => 'You mean The Club.', topic => 'clubs',
	});
	subs::db_insert('guide_turn', {
		uuid => 'recall-music', timestamp => $last_week, device => $DEVICE,
		conversation => $conv, surface => 'act', question => 'I mentioned music',
		answer => 'The music app.', topic => 'music',
	});

	subs::guide_memory_pending_set($conv, fresh_pending(shown($CAND{music}, $CAND{club})));
	my $club = subs::guide_resolve_action(
		{ action => 'open_app', app => 'the one from yesterday' },
		conversation => $conv, question => 'the one from yesterday');
	is($club->{'app'}, 'music_club', '"the one from yesterday" picks the club');
	is($club->{'app_uuid'}, 'u-club', 'and carries its uuid');
	like($club->{'app_label'} // '', qr/The Club/, 'and its label');
	ok(!defined subs::guide_memory_pending_get($conv), 'and clears the choice');

	subs::guide_memory_pending_set($conv, fresh_pending(shown($CAND{music}, $CAND{club})));
	my $music = subs::guide_resolve_action(
		{ action => 'open_app', app => 'I mentioned last week' },
		conversation => $conv, question => 'I mentioned last week');
	is($music->{'app'}, 'music', '"I mentioned last week" picks music');
	is($music->{'app_uuid'}, 'u-music', 'and carries its uuid');
	ok(!defined subs::guide_memory_pending_get($conv), 'and clears the choice');

	# Two candidates in the same period is not a choice: the house must ask again.
	my $both = 'choice-recall-both';
	subs::guide_memory_pending_clear($both);
	subs::db_query('delete from guide_turn where conversation = ?', $both);
	subs::db_insert('guide_turn', {
		uuid => 'both-club', timestamp => $yesterday, device => $DEVICE,
		conversation => $both, surface => 'act', question => 'what about the club',
		answer => '', topic => 'clubs',
	});
	subs::db_insert('guide_turn', {
		uuid => 'both-music', timestamp => $yesterday + 1000, device => $DEVICE,
		conversation => $both, surface => 'act', question => 'I mentioned music',
		answer => '', topic => 'music',
	});
	subs::guide_memory_pending_set($both, fresh_pending(shown($CAND{music}, $CAND{club})));
	my $unpicked;
	{
		local *subs::guide_resolve_target = sub { { ok => 0, reason => 'none', candidates => [] } };
		$unpicked = subs::guide_resolve_action(
			{ action => 'open_app', app => 'the one from yesterday' },
			conversation => $both, question => 'the one from yesterday');
	}
	is($unpicked->{'app'}, 'the one from yesterday',
		'two candidates in the period are not guessed between');
	ok(defined subs::guide_memory_pending_get($both), 'and the choice is kept');
}

done_testing();
