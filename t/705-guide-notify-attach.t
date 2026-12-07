# tests-for: lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/09_voice_actions_house.pl
# covers:    A reminder whose words name an activity attaches that app to the
#           Clock notification: the timer bridge is told app=<the app> and
#           kind=notification, and the reply names the app it will start when it
#           fires. An explicit kind=appointment still takes the start-appointment
#           and Clock-alarm path. The Guide's remind tool and the clock_timer
#           capability advertise the vocabulary.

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
		return { staged => 'u-new', app => ($_[1]{'app'} // 'reminders'),
			timestamp => $_[1]{'timestamp'} };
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
		return '';
	};

	# An activity named in the words: the app rides on the notification.
	$next_action = '{"action":"remind","text":"take out the trash","when":"tomorrow at 9am","app":"garbage"}';
	my $v = &subs::voice_brain('remind me to take out the trash tomorrow at 9am',
		{ chip_id => 'watch-loop', ts => $now });
	ok($v && $v->{'handled'}, 'the reminder is claimed');
	is($v->{'action'}, 'remind', 'the turn is a reminder');
	is(scalar @timer_calls, 1, 'it goes to the app-action bridge once');
	my $act = $timer_calls[0]{'action'} || {};
	my $params = $act->{'params'} || {};
	is($act->{'app'}, 'clock', 'the bridge is told the Clock app');
	is($act->{'do'}, 'timer', 'and its timer action');
	is($params->{'kind'}, 'notification', 'as a notification');
	is($params->{'app'}, 'garbage', 'carrying the app the person named');
	is($params->{'at'}, $expected_at, 'at the resolved moment');
	is(scalar @stage_calls, 0, 'no appointment is staged');
	like($replied[0] // '', qr/start Garbage when it fires/,
		'the reply names the app it will start when it fires');

	# Without an app the notification is unchanged and names nothing.
	@timer_calls = ();
	@replied = ();
	$next_action = '{"action":"remind","text":"call Jordan","when":"tomorrow at 9am"}';
	$v = &subs::voice_brain('remind me to call Jordan tomorrow at 9am',
		{ chip_id => 'watch-loop', ts => $now });
	ok($v && $v->{'handled'}, 'an app-less reminder is claimed');
	my $plain = ($timer_calls[0]{'action'}{'params'} || {});
	is($plain->{'kind'}, 'notification', 'it is still a notification');
	ok(!exists $plain->{'app'}, 'and names no app');
	unlike($replied[0] // '', qr/when it fires/, 'the reply starts nothing');

	# kind=appointment keeps the old start-appointment path.
	@timer_calls = ();
	@stage_calls = ();
	@replied = ();
	$next_action = '{"action":"remind","text":"take out the trash","when":"tomorrow at 9am","app":"garbage","kind":"appointment"}';
	$v = &subs::voice_brain('remind me to take out the trash tomorrow at 9am',
		{ chip_id => 'watch-loop', ts => $now });
	ok($v && $v->{'handled'}, 'the appointment reminder is claimed');
	is(scalar @timer_calls, 0, 'it does not go to the timer bridge');
	is(scalar @stage_calls, 1, 'it stages an appointment');
	is($stage_calls[0]{'type'}, 'start', 'as a start appointment');
	is($stage_calls[0]{'app'}, 'garbage', 'on the app the person named');
}

# ------------------------------------------------------------ the advertised vocabulary
my ($remind_tool) = grep { ($_->{'name'} // '') eq 'remind' } @gb::guide_tools;
ok($remind_tool, 'the Guide declares a remind tool');
ok(exists $remind_tool->{'args'}{'kind'}, 'the tool takes a kind argument');
like($remind_tool->{'desc'} // '', qr/start when the notification fires/i,
	'the tool desc says the attached app starts when it fires');
like($remind_tool->{'desc'} // '', qr/kind.*appointment/i,
	'and names kind=appointment for the calendar path');
like($remind_tool->{'desc'} // '', qr/remind me in 20 minutes/i,
	'and the short reminder phrase');
like($remind_tool->{'desc'} // '', qr/remind me tomorrow at 9am/i,
	'and the next-day reminder phrase');

my ($timer_row) = grep {
	($_->{'app'} // '') eq 'clock' && ($_->{'do'} // '') eq 'timer'
} @gb::app_actions;
ok($timer_row, 'the clock timer is a declared capability');
like($timer_row->{'params'}{'app'} // '', qr/start when the notification fires/i,
	'its app param is the appointment to start when the notification fires');

done_testing();
