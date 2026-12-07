# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Guide.pm perl/gb/09_voice_actions_house.pl perl/gb/03_engines_and_tools.pl
# covers:    A spoken reminder with no app inside the Clock timer's length becomes
#           the Clock timer (a future notification with no appointment) through
#           the app-action bridge, honoring "silent"; a named app keeps the
#           appointment path. The Guide's tool and the declared capability both
#           advertise the notification/silent vocabulary.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/help.pl';
require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/gb/14_app_actions_registry.pl';
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Domain/Ai.pm';
require 'JawnOS/Domain/VoiceFunnel.pm';
&subs::preload($_) for qw(voice_brain voice_card_show voice_funnel_enabled ai_role_models
	ai_role_thinking_effective evaluation_model_call_role guide_resolve_action
	guide_resolve_when resolve_when controller_builder watch_reply setting_grabber rightNow
	unformat_name format_name db_update db_select db_insert appt_toggle_checker
	clock_zone_text clock_zone_house clock_zone_adopt);

package TestLog;
sub info { }
sub warn { }
sub error { }
package main;

my $now = 1_800_000_000_000;   # 2027-01-15 08:00 UTC

# ------------------------------------------------------------ the resolver
# "tomorrow at 9am" must be 9am in the house's own zone, not the worker's.
{
	no warnings 'redefine';
	local *subs::rightNow = sub { return $now };
	local *subs::clock_zone_house = sub { return 'America/New_York' };
	my $ts = &subs::guide_resolve_when('tomorrow at 9am');
	ok($ts > $now, 'a tomorrow reminder resolves ahead of now');
	is(&subs::clock_zone_text($ts, 'America/New_York', '%H:%M'), '09:00',
		'and lands at 9am in the house zone');
}

# ------------------------------------------------------------ the voice turn
my (@replied, @timer_calls, @stage_calls);
my $next_action = '';

{
	no warnings 'redefine';
	local *subs::rightNow = sub { return $now };
	local *subs::clock_zone_house = sub { return 'America/New_York' };
	local $subs::log = bless {}, 'TestLog';
	local *subs::voice_card_show = sub { };
	local *subs::voice_funnel_enabled = sub { 0 };
	local *subs::ai_role_models = sub { return ('test-model', '') };
	local *subs::ai_role_thinking_effective = sub { 'off' };
	local *subs::evaluation_model_call_role = sub { return ($next_action, undef) };
	local *subs::guide_resolve_action = sub { return $_[0] };
	local *subs::controller_builder = sub { return undef };
	local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
	local *subs::setting_grabber = sub { return '' };
	local *Manager::app_action_pending_take = sub { return undef };
	local *Manager::guide_stage_appointment = sub {
		push @stage_calls, $_[1];
		return { staged => 'u-new', app => ($_[1]{'app'} // 'reminders') };
	};
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		push @timer_calls, { action => $action, opts => $opts };
		return { ok => 1, speech => 'The notification is set.' };
	};

	my $expected_at = &subs::guide_resolve_when('tomorrow at 9am');
	local *subs::clock_zone_text = sub {
		my ($ms, $zone, $fmt) = @_;
		return '09:00am' if defined $fmt && $fmt eq '%I:%M%P' && $ms == $expected_at;
		return '03:20am' if defined $fmt && $fmt eq '%I:%M%P';
		return '';
	};

	# No app, a moment inside the timer's length: a Clock notification.
	$next_action = '{"action":"remind","text":"call Jordan","when":"tomorrow at 9am"}';
	my $v = &subs::voice_brain('remind me tomorrow at 9am',
		{ chip_id => 'watch-loop', ts => $now });
	ok($v && $v->{'handled'}, 'the reminder is claimed');
	is($v->{'action'}, 'remind', 'the turn is a reminder');
	is(scalar @timer_calls, 1, 'it goes to the app-action bridge once');
	my $call = $timer_calls[0] || {};
	my $act = $call->{'action'} || {};
	is($act->{'app'}, 'clock', 'the bridge is told the Clock app');
	is($act->{'do'}, 'timer', 'and its timer action');
	is(($act->{'params'} || {})->{'action'}, 'start', 'the timer starts');
	is(($act->{'params'} || {})->{'kind'}, 'notification', 'as a notification');
	is(($act->{'params'} || {})->{'silent'}, 0, 'and is not silent by default');
	is(($act->{'params'} || {})->{'at'}, $expected_at, 'at the resolved moment');
	is(($act->{'params'} || {})->{'label'}, 'call Jordan', 'carrying the reminder words');
	is($call->{'opts'}{'voice'}, 1, 'the bridge knows this is a voice turn');
	is($call->{'opts'}{'chip_id'}, 'watch-loop', 'and which wrist spoke');
	is(scalar @stage_calls, 0, 'no appointment is staged');
	like($replied[0] // '', qr/reminder for 9am/, 'it speaks the reminder and its time');
	ok(ref $v->{'timer'} eq 'HASH', 'the bridge result rides back on the answer');

	# A silent reminder asks for a silent notification.
	@timer_calls = ();
	@replied = ();
	$next_action = '{"action":"remind","text":"drink water","when":"in 20 minutes","silent":true}';
	$v = &subs::voice_brain('remind me in 20 minutes, silently',
		{ chip_id => 'watch-loop', ts => $now });
	ok($v && $v->{'handled'}, 'the silent reminder is claimed');
	is(scalar @timer_calls, 1, 'it goes to the bridge once');
	my $silent_params = $timer_calls[0]{'action'}{'params'} || {};
	is($silent_params->{'silent'}, 1, 'the silent flag reaches the timer');
	is($silent_params->{'kind'}, 'notification', 'and it is still a notification');
	like($replied[0] // '', qr/silent notification/, 'it says the notification is silent');
}

# ------------------------------------------------------------ the advertised vocabulary
my ($timer_row) = grep {
	($_->{'app'} // '') eq 'clock' && ($_->{'do'} // '') eq 'timer'
} @gb::app_actions;
ok($timer_row, 'the clock timer is a declared capability');
like($timer_row->{'desc'} // '', qr/silent notification/i,
	'the capability desc names a silent notification');
ok(exists $timer_row->{'params'}{'silent'}, 'it declares silent');
ok(exists $timer_row->{'params'}{'at'}, 'it declares at');
ok(exists $timer_row->{'params'}{'kind'}, 'it declares kind');
is_deeply($timer_row->{'required'}, {}, 'and requires no parameter');

my ($remind_tool) = grep { ($_->{'name'} // '') eq 'remind' } @gb::guide_tools;
ok($remind_tool, 'the Guide declares a remind tool');
like($remind_tool->{'desc'} // '', qr/notification/i, 'the tool desc names a notification');
like($remind_tool->{'desc'} // '', qr/silent/i, 'and silence');
like($remind_tool->{'desc'} // '', qr/remind me in 20 minutes/i,
	'and the short reminder phrase');
like($remind_tool->{'desc'} // '', qr/remind me tomorrow at 9am/i,
	'and the next-day reminder phrase');
ok(exists $remind_tool->{'args'}{'silent'}, 'the tool takes a silent argument');

done_testing();
