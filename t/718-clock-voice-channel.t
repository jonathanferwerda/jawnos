# tests-for: lib/JawnOS/Domain/Clock.pm lib/JawnOS/Domain/Clock2.pm lib/JawnOS/Domain/Loader.pm
# covers:    On a phone, a reminder that speaks without chiming renders its
#           words to a WAV and sends that file on the alarm channel, so the
#           voice wakes a locked phone instead of being left to the media
#           stream. Chime-only and silent alarms keep the chime/mute path, and
#           a voice file stops the note from speaking the same words twice.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(write_file);
use JawnOSTest;

subs::preload($_) for qw(
	rightNow device_setter silence_active app_package format_name ui lang
	clock_timer_finish clock_alarm_ring clock_device_timer clock_device_ring
	clock_device_broadcast clock_valid_timer_sound clock_valid_alarm_sound
	clock_sound_file clock_send_console notification_sender clock_machines
	clock_relay clock_alarm_cmd clock_app_has_nfc_start clock_alarm_ring_length
	misc_setting say_render_wav random_string_creator open_session_uuid
);

my $NOW = 1_700_000_000_000;

my $dir = tempdir(CLEANUP => 1);
local $subs::clock_voice_dir = $dir;

my @broadcasts;
my $note;
my $src = "$dir/source.wav";

sub clear_capture { @broadcasts = (); $note = undef; }

sub voice_ok {
	my ($label) = @_;
	like($broadcasts[-1]{'file'} // '', qr{jawn-voice-.*\.wav\z},
		$label . ' sends the rendered voice file');
}

# --- the timer: voice-only on a phone goes through the alarm channel ---------
{
	no warnings 'redefine';
	local *subs::rightNow = sub { $NOW };
	local *subs::device_setter = sub { 'mobile' };
	local *subs::silence_active = sub { 0 };
	local *subs::app_package = sub { 'com.jawnos.app' };
	local *subs::format_name = sub { $_[0] };
	local *subs::ui = sub { $_[0] };
	local *subs::lang = sub { $_[0] };
	local *subs::misc_setting = sub { '' };
	local *subs::say_render_wav = sub { write_file($src, 'RIFF'); return $src; };
	local *subs::random_string_creator = sub { 'rnd' };
	local *subs::clock_send_console = sub { 1 };
	local *subs::clock_device_broadcast = sub {
		my ($action, %extra) = @_;
		push @broadcasts, { action => $action, %extra };
		return 1;
	};
	local *subs::notification_sender = sub { $note = $_[0]; return 1; };

	clear_capture();
	subs::clock_timer_finish({
		uuid => 't-voice', kind => 'notification', label => 'Take out the garbage',
		chime => 0, speak => 1, volume => 70, ends_at => $NOW, state => 'running',
	}, $NOW);
	is(scalar @broadcasts, 1, 'a voice-only reminder sends one alarm-channel broadcast');
	like($broadcasts[0]{'action'} // '', qr/JAWN_CLOCK_TIMER\z/,
		'it is the timer channel');
	voice_ok('the timer');
	is($broadcasts[0]{'loop'}, 0, 'the timer voice plays once');
	is($broadcasts[0]{'volume'}, 70, 'at the timer volume');
	ok($note && $note->{'silent'}, 'the phone notice stays quiet');
	ok($note && !$note->{'speak'}, 'and does not speak the words a second time');

	clear_capture();
	subs::clock_timer_finish({
		uuid => 't-chime', kind => 'notification', label => 'Tea',
		chime => 1, speak => 1, volume => 70, ends_at => $NOW, state => 'running',
	}, $NOW);
	ok($broadcasts[0] && ($broadcasts[0]{'file'} // '') eq 'public/sounds/notifications/chime.mp3',
		'a chime reminder still sends the chime file');
	ok($note && $note->{'chime'} == 0, 'the phone notice does not double the chime');
	ok($note && $note->{'speak'}, 'and the voice bridge speaks');
}

# --- the alarm: a voice-only alarm speaks on the alarm channel ---------------
{
	no warnings 'redefine';
	local *subs::rightNow = sub { $NOW };
	local *subs::device_setter = sub { 'mobile' };
	local *subs::silence_active = sub { 0 };
	local *subs::app_package = sub { 'com.jawnos.app' };
	local *subs::format_name = sub { $_[0] };
	local *subs::ui = sub { $_[0] };
	local *subs::lang = sub { $_[0] };
	local *subs::misc_setting = sub { '' };
	local *subs::say_render_wav = sub { write_file($src, 'RIFF'); return $src; };
	local *subs::random_string_creator = sub { 'rnd' };
	local *subs::clock_send_console = sub { 1 };
	local *subs::clock_alarm_cmd = sub { 1 };
	local *subs::clock_relay = sub { 1 };
	local *subs::clock_machines = sub { [] };
	local *subs::open_session_uuid = sub { undef };
	local *Manager::appointment_writer = sub { 1 };
	local *subs::clock_app_has_nfc_start = sub { 0 };
	local *subs::clock_device_broadcast = sub {
		my ($action, %extra) = @_;
		push @broadcasts, { action => $action, %extra };
		return 1;
	};
	local *subs::notification_sender = sub { $note = $_[0]; return 1; };

	clear_capture();
	subs::clock_alarm_ring({
		uuid => 'a-voice', label => 'Wake up', sound => 'notifications/ring.mp3',
		chime => 0, speak => 1, volume => 70, ramp => 0,
	}, $NOW, $NOW);
	like($broadcasts[0]{'action'} // '', qr/JAWN_CLOCK_RING\z/,
		'a voice-only alarm still sends the ring channel');
	voice_ok('the alarm');
	is($broadcasts[0]{'loop'}, 1, 'the alarm voice repeats until answered');
	ok($note && !$note->{'speak'}, 'the note does not speak over the rendered voice');

	clear_capture();
	subs::clock_alarm_ring({
		uuid => 'a-silent', label => 'Quiet', sound => 'notifications/ring.mp3',
		chime => 0, speak => 0, volume => 70, ramp => 0,
	}, $NOW, $NOW);
	like($broadcasts[0]{'action'} // '', qr/JAWN_CLOCK_RING\z/,
		'a silent alarm still shows its ring face');
	is($broadcasts[0]{'volume'} // -1, 0, 'and plays at zero so it makes no sound');
}

done_testing();
