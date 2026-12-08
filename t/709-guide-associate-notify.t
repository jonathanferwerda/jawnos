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
	guide_resolve_when guide_remind_action resolve_when rightNow
	clock_zone_house clock_zone_adopt clock_zone_text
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
}

done_testing();
