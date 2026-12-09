# tests-for: perl/gb/10_voice_actions_comms.pl perl/gb/app_actions.jawncode perl/gb/app_actions_generated.pl perl/help/topics_devices.pl
# covers:    The Help window's own learning surface is declared as voice app
#            actions: read the learned readings, abilities and lessons; accept
#            or dismiss a learned rule; forget an ability; cancel a held change.
#            Each row names the real route and parameters, a write carries a
#            confirm, and its speech sub reads only the route's JSON, answering
#            one short sentence for both a success and an error.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

# The same files the app requires at boot; already in %INC is a no-op.
require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/gb/10_voice_actions_comms.pl';
require './perl/gb/11_voice_actions_system.pl';
require './perl/gb/12_voice_actions_errand.pl';
require './perl/gb/13_voice_actions_media.pl';
require './perl/help.pl';
require 'JawnOS/Domain/Loader.pm';

my %row = map {
	(($_->{'app'} // '') . '/' . ($_->{'do'} // '')) => $_
} grep { ref $_ eq 'HASH' } @gb::app_actions_fallback;

# The seven rows, with their declared contract shape. `params` is the exact
# parameter set the route reads; `required` is the exact required set.
my @cases = (
	{
		do => 'readings', kind => 'read', method => 'get',
		route => '/manager/help/readings',
		params => [], required => [],
	},
	{
		do => 'abilities', kind => 'read', method => 'get',
		route => '/manager/help/abilities',
		params => [], required => [],
	},
	{
		do => 'lessons', kind => 'read', method => 'get',
		route => '/manager/help/lessons',
		params => [ 'topic', 'keywords' ], required => [],
	},
	{
		do => 'lesson_accept', kind => 'write', method => 'post',
		route => '/manager/help/lesson/accept',
		params => [ 'match', 'rule', 'app', 'when' ], required => [ 'match', 'rule' ],
	},
	{
		do => 'lesson_dismiss', kind => 'write', method => 'post',
		route => '/manager/help/lesson/dismiss',
		params => [ 'signature', 'match' ], required => [],
	},
	{
		do => 'forget', kind => 'write', method => 'post',
		route => '/manager/agent_tools/disable',
		params => [ 'uuid' ], required => [ 'uuid' ],
	},
	{
		do => 'pending_cancel', kind => 'write', method => 'post',
		route => '/manager/help/pending/cancel',
		params => [ 'id' ], required => [],
	},
);

foreach my $case (@cases) {
	my $do   = $case->{'do'};
	my $row  = $row{ 'help/' . $do };
	my $name = "help/$do";

	ok($row, "$name is declared");
	next unless $row;

	is($row->{'kind'}, $case->{'kind'}, "$name keeps its kind");
	is($row->{'method'}, $case->{'method'}, "$name keeps its method");
	is($row->{'route'}, $case->{'route'}, "$name names its route");
	is_deeply(
		[ sort keys %{ $row->{'params'} || {} } ],
		[ sort @{ $case->{'params'} } ],
		"$name declares exactly the route's parameters",
	);
	is_deeply(
		[ sort keys %{ $row->{'required'} || {} } ],
		[ sort @{ $case->{'required'} } ],
		"$name declares exactly the required parameters",
	);
	ok(length($row->{'desc'} // ''), "$name carries a description");
	ok(ref $row->{'speech'} eq 'CODE', "$name has a speech sub");
	$case->{'kind'} eq 'write'
		? ok(length($row->{'confirm'} // ''), "$name carries a confirmation sentence")
		: ok(!defined $row->{'confirm'} || !length $row->{'confirm'}, "$name has no confirm");
}

# ---- speech reads only the route's JSON ------------------------------------
my $speech = sub {
	my ($do, $data, $params) = @_;
	my $row = $row{ 'help/' . $do };
	return '' unless $row && ref $row->{'speech'} eq 'CODE';
	my $said = $row->{'speech'}->($data, $params || {});
	return defined $said ? "$said" : '';
};

# readings: a success counts the rows and names one; empty says so; an error is
# reported rather than guessed.
{
	my $said = $speech->('readings', {
		ok => 1,
		readings => [
			{
				uuid => 'u-fixture-1', name => 'sample_reading',
				words => 'read the sample', desc => 'a fixture reading',
				source => '(define-capability (sample_reading))',
				target => 'fixture.target', app => 'fixture',
			},
		],
	});
	like($said, qr/1 learned reading/, 'readings speech counts one reading');
	like($said, qr/sample reading/, 'readings speech says the name without underscores');

	like($speech->('readings', { ok => 1, readings => [] }),
		qr/not learned any readings/, 'readings speech says there are none');
	like($speech->('readings', { ok => 0, error => 'a fixture error' }),
		qr/could not read.*fixture error/i, 'readings speech reports the error');
}

# abilities: the kind rides beside the name.
{
	my $said = $speech->('abilities', {
		ok => 1,
		abilities => [
			{ uuid => 'u-fixture-2', kind => 'definition', name => 'sample_ability',
				words => 'run the sample', desc => 'a fixture ability', source => 'SOURCE' },
			{ uuid => 'u-fixture-3', kind => 'gesture', name => 'sample_gesture',
				words => 'press it', desc => 'a fixture gesture', source => '' },
		],
	});
	like($said, qr/2 learned abilities/, 'abilities speech counts them');
	like($said, qr/sample ability \(definition\)/, 'abilities speech names one and its kind');

	like($speech->('abilities', { ok => 1, abilities => [] }),
		qr/no learned abilities/, 'abilities speech says there are none');
	like($speech->('abilities', { ok => 0, error => 'a fixture error' }),
		qr/could not read.*fixture error/i, 'abilities speech reports the error');
}

# lessons: the text is spoken when present, else the candidate count.
{
	like($speech->('lessons', {
		ok => 1, lessons => 'Prefer the fixture words.',
		candidates => [ { match => [ 'sample' ], rule => 'Use the sample.' } ],
	}), qr/Prefer the fixture words/, 'lessons speech reads the lesson text');

	like($speech->('lessons', {
		ok => 1, lessons => '',
		candidates => [ { match => [ 'sample' ], rule => 'Use the sample.' } ],
	}), qr/1 rule suggestion/, 'lessons speech counts the candidates when no text');

	like($speech->('lessons', { ok => 0, error => 'a fixture error' }),
		qr/could not read.*fixture error/i, 'lessons speech reports the error');
}

# lesson_accept: the remembered text wins; otherwise the rule is said.
{
	like($speech->('lesson_accept', {
		ok => 1, rule => 'Use the sample rule.', text => 'I will remember that.',
	}), qr/I will remember that/, 'lesson_accept speech says the remembered text');

	like($speech->('lesson_accept', {
		ok => 1, rule => 'Use the sample rule.', text => '',
	}), qr/Use the sample rule/, 'lesson_accept speech falls back to the rule');

	like($speech->('lesson_accept', { ok => 0, error => 'a fixture error' }),
		qr/could not keep.*fixture error/i, 'lesson_accept speech reports the error');
}

# lesson_dismiss, forget and pending_cancel: a short success, an error reported.
{
	is($speech->('lesson_dismiss', { ok => 1 }),
		'I will stop suggesting that rule.', 'lesson_dismiss speech says it will stop');
	like($speech->('lesson_dismiss', { ok => 0, error => 'a fixture error' }),
		qr/could not dismiss.*fixture error/i, 'lesson_dismiss speech reports the error');

	is($speech->('forget', { ok => 1 }),
		'I forgot that learned ability.', 'forget speech says it forgot');
	like($speech->('forget', { ok => 0, error => 'not_found' }),
		qr/could not find that ability/i, 'forget speech explains a missing row');
	like($speech->('forget', { ok => 0, error => 'a fixture error' }),
		qr/could not forget.*fixture error/i, 'forget speech reports the error');

	is($speech->('pending_cancel', { ok => 1 }),
		'I cancelled that held change.', 'pending_cancel speech says it cancelled');
	like($speech->('pending_cancel', { ok => 0, error => 'a fixture error' }),
		qr/could not cancel.*fixture error/i, 'pending_cancel speech reports the error');
}

# Every success and error answer is a non-empty sentence.
foreach my $do (map { $_->{'do'} } @cases) {
	my $ok = $speech->($do, { ok => 1, readings => [], abilities => [], lessons => '', candidates => [] });
	my $bad = $speech->($do, { ok => 0, error => 'a fixture error' });
	like($ok, qr/\S/, "$do success speaks a non-empty sentence");
	like($bad, qr/\S/, "$do error speaks a non-empty sentence");
}

done_testing();
