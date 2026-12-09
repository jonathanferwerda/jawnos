#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/LifeVoice.pm lib/JawnOS/Domain/Guide.pm perl/gb/app_actions.jawncode perl/gb/guide_tools.jawncode perl/gb/app_actions_generated.pl perl/gb/guide_tools_generated.pl perl/gb/03_engines_and_tools.pl perl/gb/09_voice_actions_house.pl
# covers:    The broad repeating-reminder fast path: the activity is taken from
#           anywhere in the sentence, the recurrence and horizon are passed
#           through as words, the first occurrence is computed at the requested
#           local time, and a birthday uses the saved person's next birthday.
#           Silent, chime-only and voice-only turns carry their flags to the
#           Clock repeat action; the Guide's one-off remind carries the same
#           flags to the Clock timer.
use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::Collection;
use JawnOSTest;
use Time::Local qw(timelocal);

require './perl/help.pl';
require 'JawnOS/Domain/VoiceFunnel.pm';
require 'JawnOS/Domain/LifeVoice.pm';
require 'JawnOS/Domain/Resolve.pm';
require 'JawnOS/Domain/Guide.pm';

{ package FakeQuery; sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} || [] }) } }

# A fixed clock: Tuesday, December 2 2025 at 15:00 UTC. The suite pins TZ=UTC.
my $now = timelocal(0, 0, 15, 2, 11, 125) * 1000;

local *subs::rightNow = sub { return $now };
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };
local *subs::format_name = sub {
	my $s = shift // '';
	$s =~ s/_/ /g;
	return join ' ', map { ucfirst } grep { length } split / /, $s;
};
local *Manager::help_app_visible = sub { return 1 };

# The saved people directory: one mother's next birthday is December 20.
local *subs::resolve_when = sub {
	my ($text) = @_;
	return timelocal(0, 0, 0, 20, 11, 60) * 1000 if ($text // '') =~ /december\s+20/i;
	return undef;
};
local *subs::saved_birthday_ms = sub {
	my ($name) = @_;
	return timelocal(0, 0, 0, 20, 11, 60) * 1000 if ($name // '') =~ /mom/;
	return undef;
};
local *subs::birthday_directory = sub { return { mom => 'December 20 1960' } };

# The app-action bridge: a write is held for the next "yes" and the call is
# recorded so the test can see exactly what the resolver proposed.
my @calls;
local *subs::controller_builder = sub { return bless {}, 'FakeController' };
local *Manager::app_action_execute = sub {
	my ($c, $action, $opts) = @_;
	push @calls, {
		app => $action->{'app'}, do => $action->{'do'},
		params => { %{ $action->{'params'} || {} } }, opts => $opts,
	};
	return {
		ok => 0, confirm => 1, staged => 'staged-test',
		speech => 'I can do that. Confirm it and I will. Say yes to confirm.',
	};
};

sub answer_life { return &subs::voice_life_answer($_[0], { chip_id => 'device123' }) }

# ---------------------------------------------------------------- example 1
{
	@calls = ();
	my $r = answer_life('remind me to take out the garbage every Tuesday at 7pm');
	ok($r && $r->{'handled'}, 'the weekly garbage reminder is proposed');
	is($r->{'kind'}, 'reminder', 'it names its kind');
	is($r->{'text'}, 'take out the garbage', 'the activity is taken from before the schedule');
	is($calls[-1]->{'app'}, 'clock', 'the Clock action is used');
	is($calls[-1]->{'do'}, 'repeat', 'the repeat action is named');
	my $p = $calls[-1]->{'params'};
	is($p->{'schedule'}, 'every tuesday', 'the recurrence reaches the action');
	is($p->{'start'}, timelocal(0, 0, 19, 2, 11, 125) * 1000, 'start is the next Tuesday at 7pm');
	is($p->{'app'}, 'reminders', 'the reminder app is the default');
	ok(!exists $p->{'chime'} && !exists $p->{'speak'} && !exists $p->{'silent'},
		'no delivery flags unless asked');
	like($r->{'speech'}, qr/every Tuesday at 7pm/, 'the day and hour are spoken');
}

# ---------------------------------------------------------------- example 2
{
	@calls = ();
	my $r = answer_life('remind me to do a thing every week for the next 2 months');
	ok($r && $r->{'handled'}, 'the weekly reminder with a horizon is proposed');
	is($r->{'text'}, 'do a thing', 'the activity keeps its words');
	my $p = $calls[-1]->{'params'};
	is($p->{'schedule'}, 'every week for the next 2 months', 'the horizon reaches the action');
	is($p->{'start'}, timelocal(0, 0, 9, 9, 11, 125) * 1000, 'start is next week at 9am');
	like($r->{'speech'}, qr/every week at 9am for the next 2 months/, 'the horizon is spoken');
}

# ---------------------------------------------------------------- example 3
{
	@calls = ();
	my $r = answer_life('remind me to say happy birthday to my mom on each of her birthdays at 10am for the next 20 years');
	ok($r && $r->{'handled'}, 'the birthday reminder is proposed');
	is($r->{'text'}, 'say happy birthday to my mom', 'the activity keeps "happy birthday" and the person');
	my $p = $calls[-1]->{'params'};
	is($p->{'schedule'}, "my mom's birthdays for the next 20 years", 'the person is named in the schedule so the planner cannot guess a pronoun');
	is($p->{'start'}, timelocal(0, 0, 10, 20, 11, 125) * 1000,
		'start is the next birthday at 10am');
	like($r->{'speech'}, qr/on each of her birthdays at 10am/, 'the birthday and hour are spoken');
}

# ---------------------------------------------------------------- birthday phrase
{
	@calls = ();
	my $r = answer_life(q{remind me to call my mom on my mom's next 20 birthdays at 10am});
	ok($r && $r->{'handled'}, "a person's next birthdays are proposed");
	is($r->{'text'}, 'call my mom', 'the activity keeps the person');
	my $p = $calls[-1]->{'params'};
	is($p->{'schedule'}, "my mom's next 20 birthdays", 'the birthday phrase reaches the action');
	is($p->{'start'}, timelocal(0, 0, 10, 20, 11, 125) * 1000,
		'start is that person\'s next birthday at 10am');
}

# ---------------------------------------------------------------- delivery flags
{
	@calls = ();
	my $quiet = answer_life('remind me silently to take out the garbage every Tuesday at 7pm');
	ok($quiet && $quiet->{'handled'}, 'a silent reminder is proposed');
	my $qp = $calls[-1]->{'params'};
	is($qp->{'silent'}, 1, 'silent reaches the action');
	is($qp->{'text'}, 'take out the garbage', 'the silent word is not part of the activity');
	like($quiet->{'speech'}, qr/It will be silent/, 'silence is spoken back');

	@calls = ();
	my $chime = answer_life(q{remind me to take out the garbage every Tuesday at 7pm, chime it but don't say it});
	ok($chime && $chime->{'handled'}, 'a chime-only reminder is proposed');
	my $cp = $calls[-1]->{'params'};
	is($cp->{'chime'}, 1, 'the chime is on');
	is($cp->{'speak'}, 0, 'the voice is off');
	is($cp->{'text'}, 'take out the garbage', 'the flag words are not part of the activity');
	like($chime->{'speech'}, qr/It will chime without speaking/, 'the delivery is spoken back');

	@calls = ();
	my $voice = answer_life(q{remind me to take out the garbage every Tuesday at 7pm, say it but don't chime});
	ok($voice && $voice->{'handled'}, 'a voice-only reminder is proposed');
	my $vp = $calls[-1]->{'params'};
	is($vp->{'chime'}, 0, 'the chime is off');
	is($vp->{'speak'}, 1, 'the voice is on');
	is($vp->{'text'}, 'take out the garbage', 'the flag words are not part of the activity');
	like($voice->{'speech'}, qr/It will speak without chiming/, 'the delivery is spoken back');
}

# ---------------------------------------------------------------- declines
{
	@calls = ();
	my $weekly = answer_life('remind me to water the plants weekly');
	ok($weekly && $weekly->{'handled'}, 'a trailing weekly adverb is understood');
	is($calls[-1]->{'params'}->{'schedule'}, 'every week', 'the adverb reaches the action as a recurrence');
	is($calls[-1]->{'params'}->{'text'}, 'water the plants', 'the adverb is not part of the activity');

	ok(!defined answer_life('remind me to take the daily pill'),
		'a daily word inside the activity is not a recurrence');
	ok(!defined answer_life('remind me in twenty minutes'),
		'a one-off reminder is still left to the Guide');
	ok(!defined answer_life('remind me tomorrow at 9am to call Alex'),
		'a one-off day and time is left to the Guide');
	ok(!defined answer_life('remind me every Tuesday'),
		'a recurrence with no activity is a decline');
	@calls = ();
	my $candles = answer_life('remind me to buy birthday candles every Tuesday');
	ok($candles && $candles->{'handled'}, 'a birthday word inside the activity keeps the weekday reminder');
	is($calls[-1]->{'params'}->{'schedule'}, 'every tuesday', 'the recurrence is the weekday');
	is($calls[-1]->{'params'}->{'text'}, 'buy birthday candles', 'the activity keeps the birthday word');
}

# ---------------------------------------------------------------- Guide one-off flags
{
	local *subs::guide_resolve_when = sub { return $now + 3600 * 1000 };

	my $a = &subs::guide_remind_action({
		action => 'remind', text => 'take out the trash', when => 'in an hour',
		chime => 1, speak => 0,
	});
	is($a->{'action'}, 'app', 'the Guide reminder becomes the Clock action');
	is(($a->{'params'} || {})->{'chime'}, 1, 'the chime flag is carried to the timer');
	is(($a->{'params'} || {})->{'speak'}, 0, 'and the voice flag too');

	my $b = &subs::guide_notification_action({
		action => 'app', app => 'clock', do => 'timer',
		params => { action => 'start', when => 'in 5 minutes', chime => 0, speak => 1 },
	}, 'whatever');
	is(($b->{'params'} || {})->{'chime'}, 0, 'the notification keeps an explicit chime 0');
	is(($b->{'params'} || {})->{'speak'}, 1, 'and an explicit speak 1');
}

done_testing();
