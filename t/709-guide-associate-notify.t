# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Controller/manager_help.pm
# covers:    The Guide associate's reminder: a Clock notification is turned into
#           the Clock timer action with its when resolved in the house zone, so
#           "remind me tomorrow at 9am" becomes a notification rather than an
#           appointment + alarm. kind=appointment and moments past the timer cap
#           keep the old appointment path, and a spoken hour ("nine") is read.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require JawnOS::Domain::Loader;
subs::preload($_) for qw(
	guide_resolve_when guide_remind_action guide_time_phrase guide_notification_action
	resolve_when rightNow clock_zone_house clock_zone_adopt clock_zone_text
);

my $now = 1_800_000_000_000;   # 2027-01-15 08:00 UTC

{
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::clock_zone_house = sub { 'America/New_York' };

	my $ts = subs::guide_resolve_when('tomorrow at nine');
	ok($ts > $now, 'a spoken word hour resolves ahead of now');
	is(subs::clock_zone_text($ts, 'America/New_York', '%H:%M'), '09:00',
		'and lands at 9am in the house zone');

	my $a = subs::guide_remind_action({
		action => 'remind', text => 'take out the trash',
		when => 'tomorrow at nine', app => 'garbage',
	});
	is($a->{'action'}, 'app', 'the reminder becomes the Clock action');
	is($a->{'app'}, 'clock', 'for the Clock app');
	is($a->{'do'}, 'timer', 'the timer action');
	my $p = $a->{'params'} || {};
	is($p->{'kind'}, 'notification', 'as a notification');
	is($p->{'label'}, 'take out the trash', 'carrying the reminder words');
	is($p->{'app'}, 'garbage', 'and the attached appointment');
	is($p->{'at'}, $ts, 'at the resolved moment');
	ok(!exists $p->{'silent'}, 'not silent unless asked');

	my $b = subs::guide_remind_action({
		action => 'remind', text => 'make dinner', when => 'in 20 minutes',
		app => 'dinner', silent => 1, machines => 'all',
	});
	my $bp = $b->{'params'} || {};
	is($bp->{'kind'}, 'notification', 'a relative reminder is a notification');
	is($bp->{'silent'}, 1, 'with its silent flag');
	is($bp->{'machines'}, 'all', 'and its machine targets');
	is($bp->{'at'}, $now + 20 * 60000, 'twenty minutes ahead');

	my $c = subs::guide_remind_action({
		action => 'remind', kind => 'appointment',
		text => 'dentist', when => 'tomorrow at nine', app => 'people',
	});
	is($c->{'action'}, 'remind', 'kind=appointment keeps the appointment path');
	is($c->{'kind'}, 'appointment', 'and its marker');

	my $d = subs::guide_remind_action({ action => 'remind', text => 'long', when => 'in 30 days' });
	is($d->{'action'}, 'remind', 'a moment past the timer cap keeps the old path');

	my $e = subs::guide_remind_action({ action => 'say', text => 'hi' });
	is($e->{'action'}, 'say', 'another verb is untouched');

	# --- the time phrase and the server-owned notification time --------------
	is(subs::guide_time_phrase('remind the phone to take out the trash in 10 minutes'),
		'in 10 minutes', 'the phrase in a sentence is found');
	is(subs::guide_time_phrase('start a silent notification to make dinner in 20 minutes'),
		'in 20 minutes', 'and a relative length');
	is(subs::guide_time_phrase('remind me tomorrow at 9am to take out the trash'),
		'tomorrow at 9am', 'and a day with a time');
	is(subs::guide_time_phrase('remind me tomorrow at nine'),
		'tomorrow at nine', 'and a spoken hour');
	is(subs::guide_time_phrase('remind me at 8pm'),
		'8pm', 'and a bare clock time');

	my $wrong = $now + 4 * 3600 * 1000;
	my $app = subs::guide_notification_action({
		action => 'app', app => 'clock', do => 'timer',
		params => { action => 'start', kind => 'notification',
			label => 'take out the trash', at => $wrong },
	}, 'remind the phone to take out the trash in 10 minutes');
	is($app->{'action'}, 'app', 'the app action stays an app action');
	is(($app->{'params'} || {})->{'when'}, 'in 10 minutes',
		'and takes the words from the sentence');
	ok(!exists(($app->{'params'} || {})->{'at'}),
		'the model-supplied epoch is dropped');

	my $rel = subs::guide_notification_action({
		action => 'app', app => 'clock', do => 'timer',
		params => { action => 'start', kind => 'notification',
			label => 'x', minutes => 10, at => $wrong },
	}, 'remind me in ten minutes');
	ok(!exists(($rel->{'params'} || {})->{'at'}), 'a relative length drops the epoch');
	is(($rel->{'params'} || {})->{'minutes'}, 10, 'and keeps the length');

	my $ask = subs::guide_notification_action({
		action => 'app', app => 'clock', do => 'timer',
		params => { action => 'start', kind => 'notification', label => 'x', at => $wrong },
	}, 'remind me to take out the trash');
	is($ask->{'action'}, 'ask', 'no readable time becomes a question');

	my $kept = subs::guide_notification_action({
		action => 'app', app => 'clock', do => 'timer',
		params => { action => 'start', kind => 'notification',
			label => 'x', when => 'in 5 minutes', at => $wrong },
	}, 'whatever');
	is(($kept->{'params'} || {})->{'when'}, 'in 5 minutes', 'a when is kept');
	ok(!exists(($kept->{'params'} || {})->{'at'}), 'and the epoch is dropped');

	my $via = subs::guide_notification_action(
		{ action => 'remind', text => 'go', when => 'in 5 minutes' }, 'whatever');
	is($via->{'action'}, 'app', 'a remind still becomes the timer action');

	# A plain timer's model epoch is corrected from the words too.
	is(subs::guide_time_phrase('set a timer for 10 minutes'),
		'in 10 minutes', 'a "for N minutes" timer phrase is found');
	my $plain = subs::guide_notification_action({
		action => 'app', app => 'clock', do => 'timer',
		params => { action => 'start', label => 'tea', at => $wrong },
	}, 'set a timer for 10 minutes');
	is(($plain->{'params'} || {})->{'when'}, 'in 10 minutes',
		'a plain timer takes the words');
	ok(!exists(($plain->{'params'} || {})->{'at'}), 'and drops the epoch');
	ok(!exists(($plain->{'params'} || {})->{'kind'}),
		'a plain timer stays a plain timer');

	my $plain_ask = subs::guide_notification_action({
		action => 'app', app => 'clock', do => 'timer',
		params => { action => 'start', label => 'tea', at => $wrong },
	}, 'set a timer');
	is($plain_ask->{'action'}, 'ask', 'a timer with no readable time is a question too');
}

done_testing();
