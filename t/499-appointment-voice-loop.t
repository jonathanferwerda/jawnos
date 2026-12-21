# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Manager/Part28.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm public/js/manager/help.js perl/help/topics_features.pl perl/gb/03_engines_and_tools.pl
# covers:    The spoken appointment loop end to end on the wrist: create stages and
#           holds its id for the next "yes"; a held staged appointment is promoted
#           on yes and discarded on no (and on an unrelated answer); update and
#           delete stage and hold the same way; a bare promote and undo speak their
#           result. The brain claims each of these turns and never asks for a
#           second breath.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require './perl/help.pl';
require './perl/gb/03_engines_and_tools.pl';
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Domain/Ai.pm';
require 'JawnOS/Domain/VoiceFunnel.pm';
&subs::preload($_) for qw(voice_brain voice_card_show voice_funnel_enabled ai_role_models
	ai_role_thinking_effective evaluation_model_call_role guide_resolve_action
	controller_builder watch_reply setting_grabber rightNow unformat_name format_name
	db_update db_select db_insert appt_toggle_checker clock_zone_text);

package TestLog;
sub info { }
sub warn { }
sub error { }
package main;

# the real stage helper, kept before the harness replaces it for the brain tests
my $real_stage = \&Manager::guide_stage_appointment;

# ------------------------------------------------------------ the harness
my (@replied, @promoted, @staged, @stage_calls, @alarms);
my $next_action = '';
my $confirm_setting = 'on';
my $promote_result = { ok => 1 };
my $undo_result = { ok => 1, summary => 'put back the "dentist" appointment' };
my $stage_update_result = { staged => 'u-upd', summary => 'move the dentist appointment' };
my $stage_delete_result = { staged => 'u-del', summary => 'delete the dentist appointment' };
my @discarded;

my $now = 1_800_000_000_000;
local *subs::rightNow = sub { return $now };
# the house clock comes from the time zone setting, not the worker's TZ; the real
# reader is tested with the Clock app, so here it answers a fixed local string and
# a day the harness controls, so a same-day and a tomorrow reminder are both
# testable without depending on the runner's zone.
my $stage_day = '2027-01-15';
my $stage_hour = 17;
my $stage_minute = 0;
local *subs::clock_zone_text = sub {
	my ($ms, $zone, $format) = @_;
	if (defined $format && $format eq '%Y-%m-%d') {
		return ($ms == $now) ? '2027-01-15' : $stage_day;
	}
	return sprintf('%02d', $stage_hour) if defined $format && $format eq '%H';
	return sprintf('%02d', $stage_minute) if defined $format && $format eq '%M';
	return '05:00pm';
};
# the moment the stage route resolves "later today" or "tomorrow" to
my $stage_ts = $now + 14_340_000;

local $subs::log = bless {}, 'TestLog';
local *subs::voice_card_show = sub { };
local *subs::voice_funnel_enabled = sub { 0 };
local *subs::ai_role_models = sub { return ('test-model', '') };
local *subs::ai_role_thinking_effective = sub { 'off' };
local *subs::evaluation_model_call_role = sub { return ($next_action, undef) };
local *subs::guide_resolve_action = sub { return $_[0] };
local *subs::controller_builder = sub { return undef };
local *subs::watch_reply = sub { push @replied, $_[1]; return 1 };
local *subs::setting_grabber = sub {
	my ($h) = @_;
	return $confirm_setting if (($h && $h->{'setting'}) // '') eq 'guide_confirm';
	return '';
};
local *subs::db_update = sub {
	my ($table, $set, $where) = @_;
	push @discarded, { table => $table, set => $set, where => $where }
		if ($table // '') eq 'staged_appointments';
	return 1;
};
local *Manager::guide_stage_appointment = sub {
	my ($c, $params) = @_;
	push @stage_calls, $params;
	my $title = $params->{'title'} // '';
	$title = 'Dentist' unless length $title;
	my $same_day = (&subs::clock_zone_text($stage_ts, undef, '%Y-%m-%d')
		eq &subs::clock_zone_text(&subs::rightNow(), undef, '%Y-%m-%d')) ? 1 : 0;
	my $alarm = {
		action => 'add',
		hour => 0 + &subs::clock_zone_text($stage_ts, undef, '%H'),
		minute => 0 + &subs::clock_zone_text($stage_ts, undef, '%M'),
		label => $title,
		same_day => $same_day,
		at => $stage_ts,
		date => &subs::clock_zone_text($stage_ts, undef, '%Y-%m-%d'),
	};
	return { staged => 'u-new', title => $title, app => ($params->{'app'} // 'dentist'),
		timestamp => $stage_ts, same_day => $same_day, alarm => $alarm };
};
local *Manager::app_action_execute = sub {
	my ($c, $action, $opts) = @_;
	push @alarms, { action => $action, opts => $opts };
	return { ok => 1, speech => 'The alarm is set.' };
};
local *Manager::guide_promote_staged = sub {
	my ($c, $uuid) = @_;
	push @promoted, $uuid;
	return $promote_result;
};
local *Manager::guide_stage_update = sub {
	my ($c, $params) = @_;
	push @staged, { kind => 'update', params => $params };
	return $stage_update_result;
};
local *Manager::guide_stage_delete = sub {
	my ($c, $params) = @_;
	push @staged, { kind => 'delete', params => $params };
	return $stage_delete_result;
};
local *Manager::guide_undo_appointment = sub { return $undo_result };

sub turn {
	my ($text, $chip) = @_;
	@replied = ();
	return subs::voice_brain($text, { chip_id => ($chip // 'watch-loop'), ts => &subs::rightNow() });
}

# ------------------------------------------------------------ the stage decision
# The stage route's helper decides, in the house zone, whether the reminder is
# today and returns it, so the screen does not recompute the day.
{
	no warnings 'redefine';
	local *Manager::guide_stage_appointment = $real_stage;
	local *Manager::guide_when_ms = sub { return $_[0] };
	local *Manager::guide_duration_ms = sub { return undef };
	local *subs::random_string_creator = sub { return 'u-real' };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::unformat_name = sub { return $_[0] };
	local *subs::db_insert = sub { return 1 };
	my $today = &Manager::guide_stage_appointment(undef, {
		app => 'reminders', type => 'start', timestamp => $now, title => 'call Alex Morgan',
	});
	is($today->{'staged'}, 'u-real', 'the real stage helper answers');
	is($today->{'same_day'}, 1, 'the stage response carries same_day for a reminder today');
	my $alarm = $today->{'alarm'} || {};
	ok(ref $today->{'alarm'} eq 'HASH', 'the stage response carries the clock alarm object');
	is($alarm->{'hour'}, 17, 'the alarm hour is the house-zone hour');
	is($alarm->{'minute'}, 0, 'the alarm minute is the house-zone minute');
	is($alarm->{'label'}, 'call Alex Morgan', 'the alarm label is the reminder words');
	is($alarm->{'same_day'}, 1, 'the alarm carries the same-day verdict');
	is($alarm->{'at'}, $now, 'the alarm carries the moment it is for');
	is($alarm->{'date'}, '2027-01-15', 'and the house-zone date');
	$stage_day = '2027-01-16';
	my $later = &Manager::guide_stage_appointment(undef, {
		app => 'reminders', type => 'start', timestamp => $stage_ts, title => 'call Alex Morgan',
	});
	is($later->{'same_day'}, 0, 'and carries same_day 0 for a reminder tomorrow');
	is($later->{'alarm'}{'same_day'}, 0, 'the later-day alarm says it is not today');
	is($later->{'alarm'}{'date'}, '2027-01-16', 'and carries the later house-zone date');
	$stage_day = '2027-01-15';
}

# ------------------------------------------------------------ create
$next_action = '{"action":"create","app":"Dentist","title":"Dentist","when":"tomorrow at 3"}';
my $v = turn('make a dentist appointment tomorrow at three');
ok($v && $v->{'handled'}, 'create is claimed');
is($v->{'action'}, 'create', 'the turn is a create');
is($v->{'staged'}, 'u-new', 'the staged id is returned');
like($replied[0] // '', qr/^Staging Dentist at 5pm, in 3h 59m\. Say yes to save it\.$/,
	'create repeats back the app, its time and how far away it is');
ok(Manager::app_action_pending_peek({ chip_id => 'watch-loop' }),
	'the staged appointment is held for the speaking wrist');

# yes promotes the held staged appointment
@promoted = ();
$v = turn('yes');
ok($v && $v->{'handled'} && $v->{'saved'}, 'a yes saves the held appointment');
is_deeply(\@promoted, ['u-new'], 'the held staged uuid is promoted');
like($replied[0] // '', qr/^Saved Dentist at 5pm, in 3h 59m\.$/,
	'and speaks the saved appointment and its time');
ok(!Manager::app_action_pending_peek({ chip_id => 'watch-loop' }), 'the hold is gone');

# another wrist's yes does not promote it
$next_action = '{"action":"create","app":"Dentist","title":"Dentist","when":"tomorrow at 3"}';
turn('make a dentist appointment tomorrow at three');
$next_action = '{"action":"say","text":"Noted."}';
@promoted = ();
$v = turn('yes', 'watch-other');
is(scalar @promoted, 0, 'a yes from another wrist does not promote');
ok($v && $v->{'handled'}, 'the other wrist is answered normally');
ok(Manager::app_action_pending_peek({ chip_id => 'watch-loop' }), 'the appointment is still held');

# no discards it
@discarded = ();
$v = turn('no');
ok($v && $v->{'handled'} && $v->{'dropped'}, 'a no leaves the appointment unsaved');
is(scalar @discarded, 1, 'the staged row is marked discarded');
is($discarded[0]{'set'}{'status'}, 'discarded', 'the discard state is written');
is($discarded[0]{'where'}{'uuid'}, 'u-new', 'the held uuid is the one discarded');
like($replied[0] // '', qr/left it unsaved/, 'and says so');

# an unrelated answer drops the hold without promoting
$next_action = '{"action":"create","app":"Dentist","title":"Dentist","when":"tomorrow at 3"}';
turn('make a dentist appointment tomorrow at three');
@promoted = ();
@discarded = ();
$next_action = '{"action":"say","text":"It is clear."}';
$v = turn('what is the weather');
is(scalar @promoted, 0, 'an unrelated answer does not promote');
ok(!Manager::app_action_pending_peek({ chip_id => 'watch-loop' }), 'and the hold is dropped');
ok($v && $v->{'handled'}, 'the unrelated utterance is answered normally');

# The Confirmation Requirement off saves in the same breath.
$confirm_setting = 'off';
$next_action = '{"action":"create","app":"Dentist","title":"Dentist","when":"tomorrow at 3"}';
@promoted = ();
$v = turn('make a dentist appointment tomorrow at three');
ok($v && $v->{'handled'} && $v->{'saved'}, 'with the requirement off create saves at once');
is_deeply(\@promoted, ['u-new'], 'the staged appointment is promoted');
like($replied[0] // '', qr/^Saved Dentist at 5pm, in 3h 59m\.$/,
	'and speaks the saved appointment and its time');
ok(!Manager::app_action_pending_peek({ chip_id => 'watch-loop' }), 'nothing is held');
$confirm_setting = 'on';

# ------------------------------------------------------------ remind
# A reminder is a start appointment plus the clock alarm that makes it fire. A
# reminder later today sets both.
$next_action = '{"action":"remind","text":"call Alex Morgan","when":"in 3 hours","app":"people","kind":"appointment"}';
@stage_calls = ();
@alarms = ();
@promoted = ();
$v = turn('remind me to call Alex Morgan in three hours');
ok($v && $v->{'handled'}, 'remind is claimed');
is($v->{'action'}, 'remind', 'the turn is a remind');
is($v->{'staged'}, 'u-new', 'the staged id is returned');
ok(ref $v->{'alarm'} eq 'HASH', 'a same-day reminder carries its clock alarm');
is($stage_calls[0]{'type'}, 'start', 'the reminder is staged as a start appointment');
is($stage_calls[0]{'title'}, 'call Alex Morgan', 'the reminder words become the title');
is($stage_calls[0]{'app'}, 'people', 'the reminder is filed on the app the person named');
like($replied[0] // '', qr/^Staging a reminder to call Alex Morgan at 5pm, in 3h 59m\. Say yes to save it\.$/,
	'remind repeats the words and the time');
ok(Manager::app_action_pending_peek({ chip_id => 'watch-loop' }), 'the reminder is held for the speaking wrist');
is(scalar @alarms, 0, 'no clock alarm is set before the yes');

# yes promotes the held appointment and sets its alarm
@promoted = ();
$v = turn('yes');
ok($v && $v->{'handled'} && $v->{'saved'}, 'a yes saves the held reminder');
is_deeply(\@promoted, ['u-new'], 'the held reminder is promoted');
ok(ref $v->{'alarm'} eq 'HASH', 'the save carries the clock alarm');
is(scalar @alarms, 1, 'and sets the clock alarm');
is($alarms[0]{'action'}{'app'}, 'clock', 'the alarm is the Clock app action');
is($alarms[0]{'action'}{'do'}, 'alarm', 'the alarm is the declared alarm action');
is($alarms[0]{'action'}{'params'}{'action'}, 'add', 'the alarm is added');
is($alarms[0]{'action'}{'params'}{'label'}, 'call Alex Morgan', 'the alarm carries the reminder words');
is($alarms[0]{'action'}{'params'}{'hour'}, $stage_hour, 'the alarm carries the house-zone reminder hour');
is($alarms[0]{'action'}{'params'}{'minute'}, $stage_minute, 'and its house-zone minute');
is($alarms[0]{'action'}{'params'}{'date'}, '2027-01-15', 'and the one-off house-zone date');
is($alarms[0]{'action'}{'params'}{'at'}, $stage_ts, 'and the exact moment it fires');
like($replied[0] // '', qr/^Saved the reminder to call Alex Morgan at 5pm, in 3h 59m\.$/,
	'and speaks the saved reminder');
ok(!Manager::app_action_pending_peek({ chip_id => 'watch-loop' }), 'the hold is gone');

# no discards the reminder without setting its alarm
$next_action = '{"action":"remind","text":"call Alex Morgan","when":"in 3 hours","app":"people","kind":"appointment"}';
turn('remind me to call Alex Morgan in three hours');
@promoted = ();
@alarms = ();
@discarded = ();
$v = turn('no');
ok($v && $v->{'handled'} && $v->{'dropped'}, 'a no leaves the reminder unsaved');
is(scalar @promoted, 0, 'a no does not promote it');
is(scalar @alarms, 0, 'a no sets no alarm');
is(scalar @discarded, 1, 'the staged row is marked discarded');

# The Confirmation Requirement off saves the reminder and its alarm at once.
$confirm_setting = 'off';
$next_action = '{"action":"remind","text":"call Alex Morgan","when":"in 3 hours","app":"people","kind":"appointment"}';
@promoted = ();
@alarms = ();
$v = turn('remind me to call Alex Morgan in three hours');
ok($v && $v->{'handled'} && $v->{'saved'}, 'with the requirement off remind saves at once');
is_deeply(\@promoted, ['u-new'], 'the staged reminder is promoted');
ok(ref $v->{'alarm'} eq 'HASH', 'the immediate save carries the clock alarm');
is(scalar @alarms, 1, 'and its clock alarm is set');
ok(!Manager::app_action_pending_peek({ chip_id => 'watch-loop' }), 'nothing is held');
$confirm_setting = 'on';

# A reminder for a later day now sets a dated one-off Clock alarm as well as the
# appointment, so a later reminder rings like a real alarm on its own day.
$stage_ts = $now + 86_400_000;
$stage_day = '2027-01-16';
$next_action = '{"action":"remind","text":"call Alex Morgan","when":"tomorrow at 3","app":"people","kind":"appointment"}';
@stage_calls = ();
@alarms = ();
@promoted = ();
$v = turn('remind me to call Alex Morgan tomorrow at three');
ok($v && $v->{'handled'}, 'a later-day remind is claimed');
is($v->{'staged'}, 'u-new', 'the later-day reminder is still staged');
ok(ref $v->{'alarm'} eq 'HASH', 'the later-day reminder carries a dated clock alarm');
is($v->{'alarm'}{'date'}, '2027-01-16', 'the alarm carries the later house-zone date');
is($v->{'alarm'}{'at'}, $stage_ts, 'and the exact later moment');
is($stage_calls[0]{'type'}, 'start', 'and is staged as a start appointment');
like($replied[0] // '', qr/Say yes to save it\.$/, 'the later-day remind still asks for a yes');
ok(Manager::app_action_pending_peek({ chip_id => 'watch-loop' }), 'the later-day reminder is held for yes');
is(scalar @alarms, 0, 'no clock alarm is set before the yes');

# yes saves the appointment and sets the dated alarm
$v = turn('yes');
ok($v && $v->{'handled'} && $v->{'saved'}, 'a yes saves the later-day reminder');
is_deeply(\@promoted, ['u-new'], 'the held later-day reminder is promoted');
ok(ref $v->{'alarm'} eq 'HASH', 'the save carries the dated clock alarm');
is(scalar @alarms, 1, 'and sets it');
is($alarms[0]{'action'}{'params'}{'date'}, '2027-01-16', 'the alarm names the later day');
is($alarms[0]{'action'}{'params'}{'at'}, $stage_ts, 'and the exact moment it fires');
ok(!Manager::app_action_pending_peek({ chip_id => 'watch-loop' }), 'the hold is gone');
$stage_ts = $now + 14_340_000;
$stage_day = '2027-01-15';

# ------------------------------------------------------------ the screen
# The screen posts the dated alarm the server staged; it no longer gates the
# alarm on the browser's own day.
my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr/var alarm = \(r && r\.alarm\)/,
	'and takes the alarm object the server returned');
like($help_js, qr/if \(!alarm\)/,
	'the reminder falls back only when the server returns no alarm');
like($help_js, qr/helpStagedAlarmSet\(panel, alarm\);/,
	'and holds the same object for the promote');
unlike($help_js, qr/var same_day = !!\(r && r\.same_day\)/,
	'the screen no longer reads a same-day verdict');
unlike($help_js, qr/if \(!same_day\)/,
	'and no longer gates the Clock alarm on the day');
unlike($help_js, qr/at\.getHours\(\)/, 'the screen never takes the alarm hour from its own clock');
unlike($help_js, qr/at\.getMinutes\(\)/, 'nor the alarm minute');
unlike($help_js, qr/helpReminderSameDay/,
	'the screen no longer recomputes the day itself');
unlike($help_js, qr/toLocaleDateString\('en-CA', \{ timeZone/,
	'and applies no browser time zone to the reminder');

# The Guide offers the verb, and the funnel offers it to the clock family only.
my ($remind_tool) = grep { ($_->{'name'} // '') eq 'remind' } @gb::guide_tools;
ok($remind_tool, 'the Guide declares a remind tool');
is_deeply([ sort keys %{ $remind_tool->{'args'} // {} } ], [ 'app', 'chime', 'kind', 'machines', 'silent', 'speak', 'text', 'until', 'when' ],
	'the remind tool takes text, when, app, silent, chime, speak, until, kind and machines');
like(&help::actions_prompt({ remind => 1 }, 0, ''), qr/"action":"remind"/,
	'the scoped prompt offers remind');
ok(subs::voice_funnel_verbs({ app => 'clock', id => 'clock' })->{'remind'},
	'the clock scope may remind');
ok(!subs::voice_funnel_verbs({ app => 'weather', id => 'weather' })->{'remind'},
	'the weather scope may not');

# ------------------------------------------------------------ update and delete
$next_action = '{"action":"update","app":"Dentist","when":"friday at four","duration":"an hour"}';
@staged = ();
$v = turn('move the dentist appointment to friday at four for an hour');
ok($v && $v->{'handled'}, 'update is claimed');
is($v->{'staged'}, 'u-upd', 'update returns the staged id');
is($staged[0]{'kind'}, 'update', 'it stages an update');
is($staged[0]{'params'}{'app'}, 'dentist', 'the app is normalised');
is($staged[0]{'params'}{'when'}, 'friday at four', 'the spoken time reaches the stage');
is($staged[0]{'params'}{'duration'}, 'an hour', 'the spoken duration reaches the stage');
like($replied[0] // '', qr/Say yes to apply it/, 'update says how to apply it');
ok(Manager::app_action_pending_peek({ chip_id => 'watch-loop' }), 'update is held for yes');

$next_action = '{"action":"delete","app":"Dentist","which":"latest"}';
@staged = ();
$v = turn('delete the dentist appointment');
ok($v && $v->{'handled'}, 'delete is claimed');
is($v->{'staged'}, 'u-del', 'delete returns the staged id');
is($staged[0]{'kind'}, 'delete', 'it stages a delete');
like($replied[0] // '', qr/Say yes to apply it/, 'delete says how to apply it');

# A failed stage speaks the reason and holds nothing.
$next_action = '{"action":"update","app":"Dentist"}';
$stage_update_result = { error => 'I could not find that appointment' };
$v = turn('move the dentist appointment');
like($replied[0] // '', qr/could not change it: I could not find/, 'a failed stage names the reason');
ok(!Manager::app_action_pending_peek({ chip_id => 'watch-loop' }), 'nothing is held on a failure');
$stage_update_result = { staged => 'u-upd', summary => 'move the dentist appointment' };

# ------------------------------------------------------------ promote
$next_action = '{"action":"promote","uuid":"u-direct"}';
@promoted = ();
$v = turn('save it');
ok($v && $v->{'handled'}, 'a bare promote is claimed');
is_deeply(\@promoted, ['u-direct'], 'the named staged appointment is promoted');
is($replied[0] // '', 'Saved it.', 'and speaks the save');

$promote_result = { error => 'that appointment is gone' };
$v = turn('save it');
like($replied[0] // '', qr/could not save it: that appointment is gone/, 'a failed promote speaks the reason');
$promote_result = { ok => 1 };

# A promote with no uuid does not act.
@promoted = ();
$next_action = '{"action":"promote"}';
$v = turn('save it');
ok(!($v && $v->{'handled'}), 'a promote without a uuid is not claimed');
is(scalar @promoted, 0, 'and promotes nothing');

# ------------------------------------------------------------ undo
$next_action = '{"action":"undo"}';
$v = turn('undo that');
ok($v && $v->{'handled'}, 'undo is claimed');
is($v->{'action'}, 'undo', 'the turn is an undo');
like($replied[0] // '', qr/Put back the "dentist" appointment/, 'undo speaks the summary');

$undo_result = { error => 'there is nothing to undo' };
$v = turn('undo that');
like($replied[0] // '', qr/I could not undo it: there is nothing to undo/, 'a failed undo speaks the reason');

# ------------------------------------------------------------ stop
{
	local *subs::appointment_names = sub { {} };
	my $applied;
	{
		local *subs::voice_command_apply = sub {
			my ($app, $want, $meta) = @_;
			push @{ $applied }, [ $app, $want ];
			return { appointment_written => 1, state => 'off' };
		};
		$applied = [];
		@replied = ();
		$next_action = '{"action":"stop","app":"Dentist"}';
		$v = turn('stop dentist');
		ok($v && $v->{'handled'}, 'stop is claimed by the brain');
		is($v->{'action'}, 'stop', 'as a stop action');
		is_deeply($applied, [ [ 'dentist', 'off' ] ], 'and applies the stop to the app');
		like($replied[0] // '', qr/^Stopped Dentist\.$/, 'and speaks that it stopped');
	}
	{
		local *subs::voice_command_apply = sub {
			my ($app, $want, $meta) = @_;
			return { appointment_written => 0, state => 'off' };
		};
		@replied = ();
		$next_action = '{"action":"stop","app":"Dentist"}';
		$v = turn('stop dentist');
		ok($v && $v->{'handled'}, 'stop with nothing running is still claimed');
		like($replied[0] // '', qr/nothing running for Dentist to stop/, 'and says honestly that nothing was running');
	}
}

# ------------------------------------------------------------ money
{
	local *subs::guide_turn_action_rule = sub {
		my ($opts) = @_;
		is($opts->{'question'}, 'How much money do I have?', 'the money rule sees the spoken words');
		return { action => 'money', params => { mode => 'balance' } };
	};
	my @money_calls;
	local *Manager::guide_verb_execute = sub {
		my ($c, $action, $opts) = @_;
		push @money_calls, { %{ $action || {} } };
		return 'The total balance is 123.45.';
	};
	$next_action = '{"action":"say","text":"the model should not be asked"}';
	@replied = ();
	$v = turn('How much money do I have?');
	ok($v && $v->{'handled'}, 'a clear money question is handled by the brain');
	is($v->{'action'}, 'money', 'as the money action');
	is(scalar @money_calls, 1, 'and runs the money verb once');
	is($money_calls[0]{'mode'}, 'balance', 'with the deterministic balance mode');
	is($replied[0] // '', 'The total balance is 123.45.', 'and speaks the money answer');
}

done_testing();

