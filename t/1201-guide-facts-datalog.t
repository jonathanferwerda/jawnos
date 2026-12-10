# tests-for: lib/JawnOS/Domain/GuideFacts.pm perl/gb/guide_facts.jawncode lib/JawnOS/Domain/Datalog.pm lib/JawnOS/Manager/Part26.pm
# covers:    the Guide's typed fact store: the jawncode program reads, the
#            sealed profile becomes typed dated facts with provenance and no
#            raw text, dedupe chooses one value/date while corroboration keeps
#            both sources, decay drops a stale feeling and an old house section
#            but keeps identity, only asked topics select, a venting entry can
#            never become a durable identity fact, a selected fact's explain
#            chain reaches its observed pointer, and the block builder asks the
#            rule path first yet falls back to the same line-builders' prompt.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	setting_grabber setting_setter setting_deleter
	secret_seal secret_open secret_setting_read
	rightNow
	datalog_read datalog_eval datalog_explain
	guide_facts_program guide_facts_from_profile guide_facts_derive
	guide_facts_explain guide_facts_render
);
require(root() . '/lib/JawnOS/Manager/Part26.pm');

my $NOW = 1_800_000_000_000;
my $DAY = 86_400_000;

# A typed fact for the pure test seam. The default argument is the predicate
# itself, which is enough where the test only cares about identity/date.
sub mkfact {
	my (%o) = @_;
	return {
		pred     => $o{pred},
		args     => $o{args} || [ { type => 'enum', value => $o{pred} } ],
		scope    => $o{scope} || 'house',
		source   => $o{source} || 'test',
		ts       => $o{ts},
		ref      => $o{ref},
		evidence => $o{evidence} || {},
	};
}

subtest 'the declared program reads from the checked-in jawncode' => sub {
	ok(-f root() . '/perl/gb/guide_facts.jawncode', 'the program is a source file, not a hidden second rule set');
	my $program = subs::guide_facts_program();
	ok(defined $program && length $program, 'guide_facts_program returns the source');
	my $read = subs::datalog_read($program);
	ok($read->{ok}, 'the program reads with the jawncode reader');
	cmp_ok(scalar @{ $read->{facts} || [] }, '>=', 15, 'the adapter and topic declarations are facts');
	cmp_ok(scalar @{ $read->{rules} || [] }, '>=', 9, 'the dedupe/decay/relevance rules are declared');
};

subtest 'the sealed profile becomes typed facts with provenance, never raw text' => sub {
	my $profile = {
		feeling => {
			label => 'raw feeling words', intensity => 72, polarity => 45,
			evidence => 'raw evidence phrase', venting => 0,
			ts => $NOW - 3_600_000, uuid => 'entry-feel',
		},
		facts => [
			{ kind => 'value', text => 'raw identity words', ts => $NOW - 7_200_000, uuid => 'entry-id' },
		],
		house => {
			money => { ts => $NOW - 3_600_000, lines => [ 'raw house line one', 'second line' ] },
		},
	};
	my $built = subs::guide_facts_from_profile($profile, { now => $NOW });
	ok($built->{ok}, 'the profile builds a fact set');

	my ($feel) = grep { $_->{pred} eq 'feeling' } @{ $built->{facts} };
	ok($feel, 'the feeling is one typed fact');
	is($feel->{scope}, 'feeling', 'with its scope');
	is($feel->{source}, 'journal', 'and its source adapter');
	is_deeply($feel->{evidence}, { uuid => 'entry-feel' }, 'and its entry pointer');
	is($feel->{ref}, 'journal:entry-feel:feeling', 'with a stable ref');
	is($feel->{args}[0]{type}, 'digest', 'the feeling words are a digest, not text');
	is($feel->{args}[1]{type}, 'number', 'the intensity is a typed number');

	my ($money) = grep { $_->{pred} eq 'money' } @{ $built->{facts} };
	ok($money, 'each cached house section is one typed fact');
	is($money->{scope}, 'house', 'with the house scope');
	is($money->{source}, 'money', 'and the adapter as source');
	is($money->{evidence}{setting}, 'journal_guide_profile', 'and the setting as evidence');
	is($money->{evidence}{section}, 'money', 'and the section it came from');
	is($money->{ts}, $NOW - 3_600_000, 'dated by the section cache stamp');

	my $terms = join("\n", map { join("\x1f", @$_) } @{ $built->{terms} });
	unlike($terms, qr/raw feeling words/i, 'the feeling label never enters a ground term');
	unlike($terms, qr/raw evidence phrase/i, 'the evidence phrase never enters a ground term');
	unlike($terms, qr/raw identity words/i, 'the stated fact never enters a ground term');
	unlike($terms, qr/raw house line/i, 'a house summary line never enters a ground term');

	my $display = join("\n", map { @{ $_ || [] } } values %{ $built->{display} });
	like($display, qr/raw feeling words/, 'display text is resolved from the profile at render time');
};

subtest 'dedupe keeps one value/date and corroboration remembers both sources' => sub {
	my @facts = (
		mkfact(pred => 'money', scope => 'house', source => 'money', ts => $NOW - 1_000, ref => 'house:money:1'),
		mkfact(pred => 'money', scope => 'house', source => 'store', ts => $NOW - 1_000, ref => 'house:store:1'),
	);
	my $d = subs::guide_facts_derive({ facts => \@facts, now => $NOW, topics => { money => 1 } });
	ok($d->{ok}, 'the dedupe program evaluates');
	is(scalar @{ $d->{answers} }, 2, 'both sources answer the money question');
	is(scalar @{ $d->{corroborated} }, 1, 'two sources corroborate the same value and date');
	is(scalar @{ $d->{selected} }, 1, 'but only one line is selected');
	is($d->{selected}[0][5], 'house:money:1', 'the deterministic lowest ref is the one rendered');

	my @same_source = (
		mkfact(pred => 'money', ts => $NOW - 1_000, ref => 'house:money:a'),
		mkfact(pred => 'money', ts => $NOW - 1_000, ref => 'house:money:b'),
	);
	my $s = subs::guide_facts_derive({ facts => \@same_source, now => $NOW, topics => { money => 1 } });
	is(scalar @{ $s->{corroborated} }, 0, 'the same source twice is not corroboration');
};

subtest 'decay drops a stale feeling and an old house fact but keeps identity' => sub {
	my @facts = (
		mkfact(pred => 'feeling', scope => 'feeling', source => 'journal', ts => $NOW - 8 * $DAY, ref => 'journal:old:feeling'),
		mkfact(pred => 'money', scope => 'house', source => 'money', ts => $NOW - 31 * $DAY, ref => 'house:money:old'),
		mkfact(pred => 'identity', scope => 'identity', source => 'journal', ts => $NOW - 100 * $DAY, ref => 'journal:old:identity', evidence => { uuid => 'oldid' }),
	);
	my $d = subs::guide_facts_derive({
		facts => \@facts, now => $NOW,
		topics => { feelings => 1, money => 1, identity => 1 },
	});
	is(scalar @{ $d->{expired} }, 2, 'the eight-day feeling and the thirty-one-day house fact expire');
	is(scalar @{ $d->{selected} }, 1, 'only the durable fact survives');
	is($d->{selected}[0][0], 'selected', 'selected is the rendered relation');
	is($d->{selected}[0][1], 'identity', 'identity does not decay');
};

subtest 'relevance selects only the asked topics' => sub {
	my @facts = (
		mkfact(pred => 'money', ts => $NOW - 1_000, ref => 'house:money:r'),
		mkfact(pred => 'schedule', scope => 'house', source => 'appointments', ts => $NOW - 1_000, ref => 'house:appointments:r'),
	);
	my $time = subs::guide_facts_derive({ facts => \@facts, now => $NOW, topics => { time => 1 } });
	is(scalar @{ $time->{selected} }, 1, 'a time question selects one fact');
	is($time->{selected}[0][1], 'schedule', 'and it is the schedule fact, not the ledger');

	my $none = subs::guide_facts_derive({ facts => \@facts, now => $NOW, topics => {} });
	is(scalar @{ $none->{selected} }, 0, 'with no topic asked nothing is selected');
};

subtest 'a venting entry can never become a durable identity fact' => sub {
	my @facts = (
		mkfact(pred => 'feeling_venting', scope => 'feeling', source => 'journal', ts => $NOW - 1_000, ref => 'journal:v1:feeling', evidence => { uuid => 'v1' }),
		mkfact(pred => 'identity', scope => 'identity', source => 'journal', ts => $NOW - 1_000, ref => 'journal:v1:identity', evidence => { uuid => 'v1' }),
		mkfact(pred => 'identity', scope => 'identity', source => 'journal', ts => $NOW - 1_000, ref => 'journal:ok1:identity', evidence => { uuid => 'ok1' }),
	);
	my $d = subs::guide_facts_derive({ facts => \@facts, now => $NOW, topics => { feelings => 1, identity => 1 } });
	ok($d->{ok}, 'the venting program evaluates');
	is(scalar @{ $d->{mood_only} }, 1, 'the venting feeling is recorded as mood only');
	is(scalar @{ $d->{identity_denied} }, 1, "the same entry's identity fact is denied");
	is(scalar @{ $d->{answers} }, 2, 'the feeling and the other entry still answer');
	my @identity = grep { $_->[1] eq 'identity' } @{ $d->{selected} };
	is(scalar @identity, 1, "only the other entry's identity is selected");
	is($identity[0][5], 'journal:ok1:identity', "the vented entry's identity never reaches the Guide");
};

subtest 'a selected fact explains back to its observed pointer' => sub {
	my $profile = {
		feeling => {
			label => 'settled', intensity => 60, polarity => 70,
			evidence => 'a calm morning', venting => 0,
			ts => $NOW - 3_600_000, uuid => 'explain-feel',
		},
		house => {
			money => { ts => $NOW - 1_000, lines => [ 'They spent a little.' ] },
		},
	};
	my $opts = { profile => $profile, now => $NOW, topics => { feelings => 1, money => 1 } };
	my $d = subs::guide_facts_derive($opts);
	ok($d->{ok}, 'the profile derives');
	my ($selected) = grep { $_->[1] eq 'money' } @{ $d->{selected} };
	ok($selected, 'the money fact is selected');
	my $ref = $selected->[5];

	my $ex = subs::guide_facts_explain($selected, $opts);
	ok($ex->{ok}, 'the explain call evaluates the same program and EDB');
	ok($ex->{proved}, 'the selected fact is proved');
	my %head = map { $_->{head}[0] => 1 } @{ $ex->{proof} || [] };
	ok($head{'fresh'} && $head{'answers'} && $head{'selected'}, 'the chain runs observed -> fresh -> answers -> selected');

	my $observed_ref;
	for my $step (@{ $ex->{proof} || [] }) {
		for my $atom (@{ $step->{body} || [] }) {
			$observed_ref = $atom->[6]
				if ($atom->[0] // '') eq 'observed' && ($atom->[6] // '') eq $ref;
		}
	}
	is($observed_ref, $ref, 'the proof reaches the observed fact and its evidence pointer');
};

subtest 'the block builder asks datalog first and keeps the line-builders as fallback' => sub {
	local *subs::rightNow = sub { $NOW };
	local $subs::device = 'guide-facts-test';
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_appointments', value => 'off' });
	subs::setting_setter({ app => 'handbook', setting => 'guide_learn_money', value => 'off' });
	Manager::handbook_journal_profile_save({
		version => 1, updated => $NOW,
		feeling => {
			label => 'settled', intensity => 60, polarity => 70,
			evidence => 'a calm morning', venting => 0,
			ts => $NOW - 3_600_000, uuid => 'block-feel',
		},
		facts => [
			{ kind => 'value', text => 'Values quiet mornings', ts => $NOW - 7_200_000, uuid => 'block-id' },
		],
	});

	my $question = 'who am I and how am I feeling?';
	my $rules = Manager::handbook_journal_profile_block($question, 1);
	like($rules, qr/FROM THEIR JOURNAL/, 'the rule path renders the journal section');
	like($rules, qr/settled/, 'with the feeling');
	like($rules, qr/Values quiet mornings/, 'and the stated fact');

	my $fallback;
	{
		local *subs::datalog_eval = sub { return { ok => 0, error => 'stub_failure' } };
		$fallback = Manager::handbook_journal_profile_block($question, 1);
	}
	like($fallback, qr/FROM THEIR JOURNAL/, 'the line builders still render when datalog fails');
	is($rules, $fallback, 'the rule output and the fallback prompt are identical');
};

done_testing();
