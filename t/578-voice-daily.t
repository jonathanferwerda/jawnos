# tests-for: lib/JawnOS/Domain/DailyVoice.pm lib/JawnOS/Domain/Ai.pm perl/gb/09_voice_actions_house.pl lib/JawnOS/Controller/manager_people.pm lib/JawnOS/Routes/manager_people.pm lib/JawnOS/Controller/manager_budget2.pm lib/JawnOS/Routes/manager_budget2.pm lib/JawnOS/Controller/manager_misc.pm lib/JawnOS/Routes/manager_misc.pm perl/help/topics_apps.pl perl/help/topics_people.pl perl/help/topics_business.pl perl/help/topics_features.pl
# covers:    the daily voice funnel in front of the Guide. Several phrasings per
#           intent are accepted; a write is proposed and only runs after a yes;
#           an ambiguous name, an unknown city or a period with no rows returns
#           undef so the Guide keeps the turn. The world clock reads the house
#           time-zone helper, a friend is written through the people route, a
#           bill is settled through the budget route, a shop purchase is read
#           from the warehouse route, and "read that again" repeats the stored
#           words without running a write a second time.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/help.pl';
require 'JawnOS/Domain/DailyVoice.pm';
require 'JawnOS/Domain/Ai.pm';

&subs::preload($_) for qw(rightNow clock_zone_valid clock_zone_text controller_builder
	format_name guide_resolve_target home voice_card_show watch_reply say_it
	voice_funnel_enabled ai_role_models);

package TestLog;
sub info  { }
sub warn  { }
sub error { }
package main;

# The console channel is data: record what the server would send.
our @ws_sent;
{
	package Websocket;
	sub console_command {
		my ($cmd, @args) = @_;
		return { cmd => $cmd, args => \@args };
	}
	sub send {
		my ($app, $msg) = @_;
		push @main::ws_sent, { app => $app, msg => $msg };
		return 1;
	}
}

my $now = 1_800_000_000_000;
local *subs::rightNow = sub { return $now };
local *subs::clock_zone_valid = sub {
	my ($zone) = @_;
	return (defined $zone && $zone =~ m{^(?:Asia|Europe|America|Australia|Pacific|Atlantic|Africa)/}) ? 1 : 0;
};
local *subs::clock_zone_text = sub {
	my ($ms, $zone, $format) = @_;
	return '08:15am' if defined $format && $format eq '%I:%M%P';
	return '2027-01-15';
};
local *subs::controller_builder = sub { return bless {}, 'FakeController' };
local *subs::format_name = sub {
	my ($name) = @_;
	$name = '' unless defined $name;
	$name =~ s/_/ /g;
	return join(' ', map { ucfirst } split / /, $name);
};
local $subs::log = bless {}, 'TestLog';
local *subs::voice_card_show = sub { };
local *subs::watch_reply = sub { return 1 };
my @spoken;
local *subs::say_it = sub { push @spoken, $_[0]; return 1 };
local *subs::voice_funnel_enabled = sub { return 0 };
local *subs::ai_role_models = sub { return (); };

# The one store the repeat test writes; the sandbox keeps it out of the house.
local *subs::home = sub {
	my ($path) = @_;
	return $JawnOSTest::SANDBOX . '/voice-last' if defined $path && $path =~ /voice-last/;
	return $path;
};

# ------------------------------------------------------------ name resolution
my %resolve = (
	brian    => { ok => 1, target => { app => 'brian', name => 'Brian' } },
	jordan   => { ok => 0, reason => 'ambiguous' },
	calendar => { ok => 1, target => { app => 'appointments' } },
	mail     => { ok => 1, target => { app => 'mail' } },
	weather  => { ok => 1, target => { app => 'weather' } },
);
local *subs::guide_resolve_target = sub {
	my ($name, %opts) = @_;
	$name = '' unless defined $name;
	$name =~ s/^\s+|\s+$//g;
	return $resolve{$name} || { ok => 0 };
};

# ------------------------------------------------------------ the action bridge
# The funnel calls the same bridge the Guide does. The stub records the action
# and answers with whatever the current test set for that app/do.
my @calls;
my %reply_for;
local *Manager::app_action_execute = sub {
	my ($c, $action, $opts) = @_;
	push @calls, { action => $action, opts => $opts };
	my $key = ($action->{'app'} // '') . '/' . ($action->{'do'} // '');
	my $r = $reply_for{$key};
	return $r->($action, $opts) if ref $r eq 'CODE';
	return $r if ref $r eq 'HASH';
	return { ok => 0, error => 'no stub for ' . $key };
};

sub last_call { return $calls[-1] }

# ------------------------------------------------------------ 6. world clock
{
	my $tokyo = &subs::voice_daily_answer('what time is it in Tokyo', { chip_id => 'watch-a' });
	ok($tokyo && $tokyo->{'handled'}, 'a world-clock question is answered without a model');
	is($tokyo->{'kind'}, 'world_clock', 'the world clock names its kind');
	like($tokyo->{'speech'}, qr/8:15am/, 'the local time is spoken');
	like($tokyo->{'speech'}, qr/Tokyo/, 'the city is spoken');

	my $london = &subs::voice_daily_answer("what's the time in London", { chip_id => 'watch-a' });
	ok($london && $london->{'handled'}, 'a second phrasing of the world clock is answered');
	like($london->{'speech'}, qr/London/, 'London is named');

	my $ny = &subs::voice_daily_answer('tell me the time in New York', { chip_id => 'watch-a' });
	ok($ny && $ny->{'handled'}, 'a third phrasing of the world clock is answered');
	like($ny->{'speech'}, qr/New York/, 'New York is named');

	ok(!&subs::voice_daily_answer('what time is it in Atlantis', { chip_id => 'watch-a' }),
		'an unknown city is left to the Guide');
	ok(!&subs::voice_daily_answer('what time is it', { chip_id => 'watch-a' }),
		'a local-time question is not claimed by the city resolver');
}

# ------------------------------------------------------------ 30. add a friend
{
	$reply_for{'people/friend'} = {
		ok => 0, confirm => 1, staged => 'friend-1',
		speech => 'I can make that person a friend. Say yes to confirm.',
	};
	foreach my $text ( 'add Brian as a friend', 'make Brian my friend', 'Brian is my friend' ) {
		@calls = ();
		my $r = &subs::voice_daily_answer($text, { chip_id => 'watch-a' });
		ok($r && $r->{'handled'}, '"' . $text . '" is answered');
		is($r->{'kind'}, 'friend', 'the friend answer names its kind');
		like($r->{'speech'}, qr/Say yes to confirm/, 'the write is proposed first');
		my $call = last_call();
		is($call->{'action'}->{'app'}, 'people', 'the people action is used');
		is($call->{'action'}->{'do'}, 'friend', 'the friend action is used');
		is($call->{'action'}->{'params'}->{'app'}, 'brian', 'the resolved person app is passed');
		is($call->{'action'}->{'params'}->{'value'}, 'friend', 'the value is friend');
		ok($call->{'opts'}->{'voice'}, 'the turn is marked as voice so it stages');
	}

	@calls = ();
	ok(!&subs::voice_daily_answer('add Jordan as a friend', { chip_id => 'watch-a' }),
		'an ambiguous name is left to the Guide');
	is(scalar @calls, 0, 'an ambiguous name does not reach the write');

	$reply_for{'people/friend'} = { ok => 0, error => 'that app is hidden here' };
	ok(!&subs::voice_daily_answer('add Brian as a friend', { chip_id => 'watch-a' }),
		'a refused write is left to the Guide');
}

# ------------------------------------------------------------ 67. pay a bill
{
	$reply_for{'budget/pay_bill'} = {
		ok => 0, confirm => 1, staged => 'pay-1',
		speech => 'I can pay that bill. Say yes to confirm.',
	};
	my %want = (
		'pay the hydro bill'    => 'hydro',
		'pay the electric bill' => 'electric',
		'pay rent'              => 'rent',
	);
	foreach my $text ( sort keys %want ) {
		@calls = ();
		my $r = &subs::voice_daily_answer($text, { chip_id => 'watch-a' });
		ok($r && $r->{'handled'}, '"' . $text . '" is answered');
		is($r->{'kind'}, 'pay', 'the pay answer names its kind');
		like($r->{'speech'}, qr/Say yes to confirm/, 'the payment is proposed first');
		my $call = last_call();
		is($call->{'action'}->{'app'}, 'budget', 'the budget action is used');
		is($call->{'action'}->{'do'}, 'pay_bill', 'the pay_bill action is used');
		is($call->{'action'}->{'params'}->{'vendor'}, $want{$text}, 'the vendor is read from the words');
		ok($call->{'opts'}->{'voice'}, 'the turn is marked as voice so it stages');
	}

	@calls = ();
	$reply_for{'budget/pay_bill'} = { ok => 0, error => 'I could not find an open Hydro bill.' };
	ok(!&subs::voice_daily_answer('pay the hydro bill', { chip_id => 'watch-a' }),
		'a vendor with no open bill is left to the Guide');
}

# ------------------------------------------------------------ 70. shop purchase
{
	$reply_for{'warehouse/purchases'} = {
		ok => 1,
		speech => 'You spent 42.50 at Costco last month: milk, eggs.',
		data => { vendor => 'Costco', period => 'last month', count => 2, total => 42.5, items => [ 'milk', 'eggs' ] },
	};
	@calls = ();
	my $r = &subs::voice_daily_answer('what did I buy at Costco last month', { chip_id => 'watch-a' });
	ok($r && $r->{'handled'}, 'a shop purchase question is answered');
	is($r->{'kind'}, 'purchases', 'the purchase answer names its kind');
	like($r->{'speech'}, qr/42\.50/, 'the total is spoken');
	my $call = last_call();
	is($call->{'action'}->{'app'}, 'warehouse', 'the warehouse action is used');
	is($call->{'action'}->{'do'}, 'purchases', 'the purchases action is used');
	is($call->{'action'}->{'params'}->{'vendor'}, 'costco', 'the vendor is read from the words');
	is($call->{'action'}->{'params'}->{'period'}, 'last_month', 'the period is read from the words');

	@calls = ();
	my $yesterday = &subs::voice_daily_answer('what did I get from Costco yesterday', { chip_id => 'watch-a' });
	ok($yesterday && $yesterday->{'handled'}, 'a second phrasing of the purchase question is answered');
	is(last_call()->{'action'}->{'params'}->{'period'}, 'yesterday', 'yesterday is passed');

	$reply_for{'warehouse/purchases'} = {
		ok => 1, speech => 'You spent 20.00 at Costco last month across 2 purchases.',
		data => { vendor => 'Costco', period => 'last month', count => 2, total => 20, items => [] },
	};
	my $blank = &subs::voice_daily_answer('what did I buy at Costco last month', { chip_id => 'watch-a' });
	ok($blank && $blank->{'handled'}, 'a blank item still answers with the vendor total');

	$reply_for{'warehouse/purchases'} = {
		ok => 1, speech => 'I have no purchases at Costco last month.',
		data => { vendor => 'Costco', period => 'last month', count => 0, total => 0, items => [] },
	};
	ok(!&subs::voice_daily_answer('what did I buy at Costco last month', { chip_id => 'watch-a' }),
		'a period with no purchase rows is left to the Guide');
}

# ------------------------------------------------------------ 117. window forward
{
	@ws_sent = ();
	my $cal = &subs::voice_daily_answer('bring the calendar to the front', { chip_id => 'watch-a' });
	ok($cal && $cal->{'handled'}, 'a bring-forward is answered');
	is($cal->{'kind'}, 'window', 'the window answer names its kind');
	like($cal->{'speech'}, qr/brought .* to the front/, 'the window is brought forward');
	my ($sent) = grep { ($_->{'msg'}->{'console'}->{'cmd'} // '') eq 'openApp' } @ws_sent;
	ok($sent, 'the openApp console verb is sent');
	is($sent->{'msg'}->{'console'}->{'args'}->[0], 'appointments', 'the calendar resolves to the appointment window');

	@ws_sent = ();
	&subs::voice_daily_answer('show me the mail window', { chip_id => 'watch-a' });
	($sent) = grep { ($_->{'msg'}->{'console'}->{'cmd'} // '') eq 'openApp' } @ws_sent;
	is($sent->{'msg'}->{'console'}->{'args'}->[0], 'mail', 'the mail window is named');

	@ws_sent = ();
	&subs::voice_daily_answer('bring the weather forward', { chip_id => 'watch-a' });
	($sent) = grep { ($_->{'msg'}->{'console'}->{'cmd'} // '') eq 'openApp' } @ws_sent;
	is($sent->{'msg'}->{'console'}->{'args'}->[0], 'weather', 'the weather window is named');

	@ws_sent = ();
	ok(!&subs::voice_daily_answer('bring the fridge to the front', { chip_id => 'watch-a' }),
		'an unknown window is left to the Guide');
	is(scalar @ws_sent, 0, 'an unknown window sends no console command');
}

# ------------------------------------------------------------ 98. read that again
{
	local *Manager::app_action_pending_take = sub { return undef };
	@spoken = ();
	@calls = ();
	ok(&subs::voice_last_reply_store({ chip_id => 'watch-read' }, 'It is 8:15am in Tokyo.'),
		'the last reply is stored for the speaker');
	foreach my $text ( 'read that again', 'say that again', 'repeat that', 'what did you say' ) {
		my $r = &subs::voice_brain($text, { chip_id => 'watch-read' });
		ok($r && $r->{'handled'}, '"' . $text . '" is claimed');
		is($r->{'action'}, 'repeat', '"' . $text . '" repeats the last reply');
		is($r->{'said'}, 'It is 8:15am in Tokyo.', 'the stored words are said again');
	}
	is(scalar @calls, 0, 'repeating never runs an app write');
	ok(!&subs::voice_brain('read that again', { chip_id => 'watch-other' }),
		'another watch has no stored reply, so the Guide keeps the turn');
}

# ------------------------------------------------------------ the registry
{
	my $friend = help::app_action_find('people', 'friend');
	ok($friend, 'the people friend action is declared');
	is($friend->{'kind'}, 'write', 'the friend action is a write');
	is($friend->{'route'}, '/manager/people/relationship', 'the friend action uses the people route');
	ok(length($friend->{'confirm'} // ''), 'the friend action confirms');
	like($friend->{'speech'}->({ ok => 1, app => 'brian', relationship => 'friend' }, {}), qr/Brian is a friend now/, 'the friend speech names the person');

	my $pay = help::app_action_find('budget', 'pay_bill');
	ok($pay, 'the budget pay_bill action is declared');
	is($pay->{'kind'}, 'write', 'the pay action is a write');
	is($pay->{'route'}, '/manager/budget/payable/settle', 'the pay action uses the settle route');
	ok(length($pay->{'confirm'} // ''), 'the pay action confirms');
	like($pay->{'speech'}->({ ok => 1, vendor => 'hydro', amount => 42.5, account => 'chequing' }, {}),
		qr/I paid the Hydro bill of 42\.50 from Chequing/, 'the pay speech names the bill and account');

	my $buy = help::app_action_find('warehouse', 'purchases');
	ok($buy, 'the warehouse purchases action is declared');
	is($buy->{'kind'}, 'read', 'the purchases action is a read');
	is($buy->{'route'}, '/manager/warehouse/purchases', 'the purchases action uses the purchases route');
	like($buy->{'speech'}->({ vendor => 'Costco', period => 'last month', count => 2, total => 42.5, items => [ 'milk', 'eggs' ] }, {}),
		qr/milk, eggs/, 'the purchase speech names the items when they are there');
	like($buy->{'speech'}->({ vendor => 'Costco', period => 'last month', count => 2, total => 20, items => [] }, {}),
		qr/across 2 purchases/, 'the purchase speech says the total when the item is blank');
}

done_testing();
