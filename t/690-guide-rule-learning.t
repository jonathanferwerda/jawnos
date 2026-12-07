# tests-for: perl/help.pl lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Guide.pm
# covers:    The deterministic rule-learning intents behind the Guide's
#           "Remembered:" line. A "when I say X, Y" (or "make a rule to Y when
#           I ask X") sentence becomes a remember_rule intent with the person's
#           words as the trigger and the whole sentence, magnitude included, as
#           the rule. "You don't need my confirmation for <app>" becomes a
#           confirmation-waiver rule scoped to that app, which
#           guide_rule_confirmation_waived then honours. A controller guard
#           turns a model's bare "Remembered:" claim into a proposal, so the
#           Guide never says a rule was saved without the write.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

my $root = JawnOSTest::root();
require "$root/perl/gb.pl";
require "$root/perl/help.pl";

# ---- the clear shapes ------------------------------------------------------
{
	my $got = help::_rule_intent_plan('when I say lights, turn them down');
	is_deeply($got, {
		action => 'remember_rule',
		match  => [ 'lights' ],
		rule   => 'turn them down',
	}, '"when I say X, Y" remembers X as the trigger and Y as the rule');

	$got = help::_rule_intent_plan('when I say louder, turn the volume up by 10%');
	is_deeply($got->{'match'}, [ 'louder' ], 'the trigger is the person\'s word');
	like($got->{'rule'}, qr/up by 10/, 'the magnitude stays in the rule');

	$got = help::_rule_intent_plan('make a rule to answer briefly when I ask for a summary');
	is_deeply($got, {
		action => 'remember_rule',
		match  => [ 'for a summary' ],
		rule   => 'answer briefly',
	}, 'the "make a rule to Y when I ask X" order is read back to front');

	is(help::_rule_intent_plan('what is the weather tomorrow'), undef,
		'an ordinary question is not a rule');
	is(help::_rule_intent_plan('when I say'), undef,
		'a half sentence names no rule');
}

# ---- the confirmation waiver ----------------------------------------------
{
	my $stored;
	local *subs::setting_grabber = sub {
		my ($s) = @_;
		return undef unless (($s->{'setting'} // '') eq 'guide_rules');
		return $stored;
	};
	local *subs::setting_setter = sub {
		my ($s) = @_;
		$stored = $s->{'value'};
		return 1;
	};

	my $got = help::_rule_intent_plan("you don't need my confirmation for music");
	ok(ref $got eq 'HASH' && ($got->{'action'} // '') eq 'remember_rule',
		'a no-confirmation request is a remember_rule intent');
	like($got->{'app'} // '', qr/music/i, 'it is scoped to the named app');
	like($got->{'rule'} // '', qr/(?:do not|without).{0,40}confirm/i,
		'the rule says, in words, to go without asking');

	my $r = subs::guide_rule_remember(
		$got->{'match'}, $got->{'rule'}, $got->{'app'}, $got->{'when'});
	ok($r->{'ok'}, 'the intent writes through guide_rule_remember');
	is(subs::guide_rule_confirmation_waived('music'), 1,
		'the saved rule waives the confirmation for music');
	is(subs::guide_rule_confirmation_waived('market'), 0,
		'and never for an app it does not name');
}

# ---- the controller guard --------------------------------------------------
{
	my $ctl = do { local (@ARGV, $/) = ("$root/lib/JawnOS/Controller/manager_help.pm"); <> };
	like($ctl, qr/_rule_intent_plan/,
		'the controller runs the deterministic rule intent');
	like($ctl, qr/have not saved it yet/,
		'a model "Remembered:" claim without the write is presented as a proposal');
}

done_testing();
