# tests-for: perl/help.pl lib/JawnOS/Domain/Power.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_power.pm lib/JawnOS/Routes/manager_power.pm scripts/jawnos_power.pl templates/apps/power.html.ep public/js/manager/power.js perl/help/topics_apps.pl lib/JawnOS/Domain/GuidePower.pm perl/gb/app_actions.jawncode perl/gb/11_voice_actions_system.pl perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode
# covers:    Screen brightness: the declared power read and write actions,
#            the deterministic intent for absolute and relative brightness
#            requests, the spoken answer, and the Power card wiring.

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
require './perl/gb/11_voice_actions_system.pl';
require './perl/gb/13_voice_actions_media.pl';
require './perl/help.pl';

sub plan_for { my ($q) = @_; return eval { &help::guide_intent_plan($q) } }

# ---- the declared actions --------------------------------------------------
my $read = help::app_action_find('power', 'brightness');
ok(ref $read eq 'HASH', 'power/brightness is declared');
is($read->{'kind'} // '', 'read', 'the brightness read is a read');
is($read->{'route'} // '', '/manager/power_status', 'it reads the power status');
is($read->{'method'} // '', 'get', 'with a GET');

my $write = help::app_action_find('power', 'brightness_set');
ok(ref $write eq 'HASH', 'power/brightness_set is declared');
is($write->{'kind'} // '', 'write', 'the brightness write is a write');
is($write->{'route'} // '', '/manager/power/brightness', 'it posts the brightness route');
is($write->{'method'} // '', 'post', 'with a POST');
ok(exists $write->{'params'}{'percent'}, 'and declares the percent slot');
ok(ref $write->{'verify'} eq 'HASH' && ($write->{'verify'}{'do'} // '') eq 'brightness',
	'and verifies by reading the brightness back');

# ---- the spoken answers ----------------------------------------------------
{
	my $said = $read->{'speech'}->({ ok => 1, brightness => { supported => 1, percent => 42 } });
	is($said, 'The screen brightness is 42 percent.', 'the read says the percentage in words');
	my $none = $read->{'speech'}->({ ok => 1, brightness => { supported => 0 } });
	is($none, 'This machine has no screen brightness control.', 'and says so without a backlight');
	my $set = $write->{'speech'}->({ ok => 1, supported => 1, brightness => { supported => 1, percent => 35 } }, { percent => '35' });
	is($set, 'The screen brightness is 35 percent.', 'the write reads the percentage back');
}

# ---- deterministic intent --------------------------------------------------
{
	my $set = plan_for('set the screen brightness to 35%');
	is($set->{'action'} // '', 'app', 'an absolute brightness request is an app action');
	is($set->{'app'} // '', 'power', 'on the power app');
	is($set->{'do'} // '', 'brightness_set', 'with the brightness writer');
	is($set->{'params'}{'percent'} // '', '35', 'and the spoken percentage');

	my $bare = plan_for('brightness 60');
	is($bare->{'do'} // '', 'brightness_set', 'brightness 60 is a write');
	is($bare->{'params'}{'percent'} // '', '60', 'at 60 percent');

	my $readplan = plan_for("what's my screen brightness");
	is($readplan->{'action'} // '', 'app', 'a brightness question is an app read');
	is($readplan->{'do'} // '', 'brightness', 'of the brightness action');

	my $how = plan_for('how bright is the screen');
	is($how->{'do'} // '', 'brightness', 'how bright is the screen is the same read');

	my $bad = plan_for('set the screen brightness to 150');
	is($bad, undef, 'a value outside 0..100 declines');

	my $phone = plan_for('set the phone brightness to 50');
	is($phone, undef, 'a phone brightness request declines');

	# Relative requests read the current level first.
	local *subs::power_brightness_read = sub { { ok => 1, supported => 1, percent => 60 } };
	my $dim = plan_for('dim the screen');
	is($dim->{'do'} // '', 'brightness_set', 'dim the screen is a write');
	is($dim->{'params'}{'percent'} // '', '50', 'ten points lower');

	my $up = plan_for('turn the brightness up');
	is($up->{'params'}{'percent'} // '', '70', 'turning it up raises ten points');

	my $more = plan_for('reduce brightness by 25');
	is($more->{'params'}{'percent'} // '', '35', 'an explicit step is honoured');

	my $floor = plan_for('reduce brightness by 90');
	is($floor->{'params'}{'percent'} // '', '0', 'and never goes below zero');

	local *subs::power_brightness_read = sub { { ok => 1, supported => 0 } };
	is(plan_for('dim the screen'), undef, 'a machine without a backlight declines a relative request');
}

# ---- the Power card wiring -------------------------------------------------
{
	my $template = do { local $/; open my $fh, '<', 'templates/apps/power.html.ep' or die $!; <$fh> };
	like($template, qr/id="power_brightness"/, 'the Sleep and display card carries the brightness slider');
	like($template, qr/Screen brightness/, 'with the fixed on-screen label');
	my $js = do { local $/; open my $fh, '<', 'public/js/manager/power.js' or die $!; <$fh> };
	like($js, qr{/manager/power/brightness}, 'the app posts the brightness route');
	like($js, qr/power_brightness_note/, 'and shows the unsupported note');
}

done_testing();
