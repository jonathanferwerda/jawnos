# tests-for: perl/subroutines.pl lib/JawnOS/Domain/Pay2.pm lib/JawnOS/Manager/Part12.pm templates/apps/phone.html.ep templates/configure/app_notification.html.ep
# covers:    the notification sound library is the folder: a file dropped in
#            public/sounds/notifications is offered by the Clock alarm picker,
#            the Phone ringtone picker and the Configure selector; the safe
#            validators accept it (bare or notifications/) and refuse an escape;
#            and the classic defaults still answer when the value is bad.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(write_file);
use JawnOSTest;

require(root() . '/lib/JawnOS/Manager/Part12.pm');

# A real file in the real library folder, removed before the process exits even
# when an assertion dies. The list is filenames, so its bytes never matter.
my $name = 'clock-library-test-' . $$ . '.ogg';
my $path = root() . '/public/sounds/notifications/' . $name;
END { unlink $path if defined $path && -e $path; }
write_file($path, "test tone\n");

# --- the folder is the library ----------------------------------------------
my $sounds = subs::clock_sounds();
ok(grep { $_ eq $name } @$sounds, 'a new file in the folder is in clock_sounds');
ok(grep { $_ eq 'chime.mp3' } @$sounds, 'the shipped chime is still there');
ok(grep { $_ eq 'ring.mp3' } @$sounds, 'and the shipped ring');

my $alarm_sounds = subs::clock_alarm_sounds();
my %alarm_by_value = map { $_->{'value'} => $_->{'label'} } @$alarm_sounds;
ok(exists $alarm_by_value{'notifications/' . $name},
	'a new notification file is in clock_alarm_sounds');
is($alarm_by_value{'notifications/' . $name}, 'Clock library test ' . $$,
	'its label is the prettified basename');
is($alarm_by_value{'notifications/chime.mp3'}, 'Chime', 'a shipped chime keeps its name');
ok((grep { m{^alarms/} } keys %alarm_by_value), 'the long alarm recordings are still offered');
if (exists $alarm_by_value{'alarms/bros-and-monks.mp3'}) {
	is($alarm_by_value{'alarms/bros-and-monks.mp3'}, 'Bros and Monks',
		'a known long recording keeps its title');
}

# --- the validators accept the library, bare or prefixed --------------------
is(subs::clock_valid_timer_sound($name), 'notifications/' . $name,
	'the timer accepts the new bare name');
is(subs::clock_valid_timer_sound('notifications/' . $name), 'notifications/' . $name,
	'and the new notifications/ path');
is(subs::clock_valid_alarm_sound($name), 'notifications/' . $name,
	'the alarm accepts the new bare name');
is(subs::clock_valid_alarm_sound('notifications/' . $name), 'notifications/' . $name,
	'and the new notifications/ path');
is(subs::clock_valid_alarm_sound('chime.mp3'), 'notifications/chime.mp3',
	'a shipped bare name is still accepted');

# --- no path escapes the two folders ----------------------------------------
is(subs::clock_valid_timer_sound('../evil.mp3'), 'notifications/chime.mp3',
	'a timer rejects a path that walks up');
is(subs::clock_valid_alarm_sound('../evil.mp3'), '',
	'an alarm rejects a path that walks up');
is(subs::clock_valid_alarm_sound('notifications/../../evil.mp3'), '',
	'an alarm rejects a nested escape');
is(subs::clock_valid_alarm_sound('/etc/passwd'), '',
	'an alarm rejects an absolute path');
is(subs::clock_valid_alarm_sound('notifications/nope.mp3'), '',
	'an alarm rejects a missing file');

# --- the Phone ringtone follows the same library ----------------------------
{
	local *subs::setting_grabber = sub { $name };
	is(Manager::phone_ringtone(), 'notifications/' . $name,
		'the phone accepts a bare library file');
}
{
	local *subs::setting_grabber = sub { 'notifications/' . $name };
	is(Manager::phone_ringtone(), 'notifications/' . $name,
		'and the stored notifications/ value');
}
{
	local *subs::setting_grabber = sub { '../evil.mp3' };
	is(Manager::phone_ringtone(), 'notifications/ring.mp3',
		'an escaping ringtone falls back to the classic ring');
}
{
	local *subs::setting_grabber = sub { undef };
	is(Manager::phone_ringtone(), 'notifications/ring.mp3',
		'an unset ringtone falls back to the classic ring');
}
{
	local *subs::setting_grabber = sub { 'notifications/nope.mp3' };
	is(Manager::phone_ringtone(), 'notifications/ring.mp3',
		'a missing ringtone falls back to the classic ring');
}

# --- the classic defaults still answer --------------------------------------
is(subs::clock_valid_timer_sound(''), 'notifications/chime.mp3',
	'an empty timer sound is the chime');
is(subs::clock_valid_timer_sound('not-a-sound.mp3'), 'notifications/chime.mp3',
	'an unknown timer sound is the chime');
is(subs::clock_valid_alarm_sound(''), '',
	'an empty alarm sound is left for the caller to default');
is(subs::clock_valid_alarm_sound('not-a-sound.mp3'), '',
	'an unknown alarm sound is refused');

done_testing();
