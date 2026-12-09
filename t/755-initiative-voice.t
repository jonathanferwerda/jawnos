# tests-for: lib/JawnOS/Domain/HealthInitiative.pm perl/jobs.pl lib/JawnOS/Domain/Loader.pm
# covers:    The unattended Health turn: health_initiative_speak_tick speaks the
#            resting hint once a day, unprompted, only when the Health card's
#            switch is on, the house is unlocked, the hour is waking, this
#            machine has a speaker, and the house has not spoken the day. The
#            settings, the hint, the clock and the speaker are all stubbed, so
#            this test reads no database and no live speaker.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use POSIX ();
use Time::Local qw(timegm);
use JawnOSTest;
use RepoSource;

require JawnOS::Domain::HealthInitiative;
require JawnOS::Platform::Audio;

# The real speaking gate, kept before the tick cases stub it out.
my $real_speaks_here = \&subs::health_initiative_speaks_here;

my $root = repo_root();

# The tick's per-machine lock lives under runtime_dir; point it at a throwaway
# directory so the test never touches the real run/ tree.
my $LOCK_DIR = tempdir(CLEANUP => 1);

# 2026-12-08 10:00, 08:00, 21:00 and 03:00 UTC. The house clock is stubbed to
# UTC below, so these are the hours the tick sees.
my $NOW_TEN  = timegm(0, 0, 10, 8, 11, 126) * 1000;
my $NOW_EIGHT = timegm(0, 0, 8, 8, 11, 126) * 1000;
my $NOW_TWENTY_ONE = timegm(0, 0, 21, 8, 11, 126) * 1000;
my $NOW_THREE = timegm(0, 0, 3, 8, 11, 126) * 1000;
my $DAY = '2026-12-08';

# --- the world the tick runs in -----------------------------------------------
# A settings store keyed the way setting_grabber reads it, the machine's own
# device standing in for the default row.
my %SETTINGS;
my @WRITES;
my @HINT_CALLS;
my @SAID;
my $HINT = { ok => 1, app => 'health', day => $DAY, text => "You've sounded flat today - want to log it?" };

sub set_setting {
	my ($app, $setting, $device, $value) = @_;
	$SETTINGS{ join("\x1f", $app, $setting, $device) } = $value;
	return;
}

sub reset_world {
	%SETTINGS = ();
	@WRITES   = ();
	@HINT_CALLS = ();
	@SAID     = ();
	$HINT = { ok => 1, app => 'health', day => $DAY, text => "You've sounded flat today - want to log it?" };
	return;
}

# The house clock is UTC and put back afterwards, whatever the test's own TZ.
sub house_utc {
	my $had = exists $ENV{'TZ'};
	my $old = $ENV{'TZ'};
	$ENV{'TZ'} = 'UTC';
	POSIX::tzset();
	return sub {
		if ($had) { $ENV{'TZ'} = $old } else { delete $ENV{'TZ'} }
		POSIX::tzset();
	};
}

{
	no warnings 'redefine';
	local *subs::rightNow = sub { $NOW_TEN };
	local *subs::runtime_dir = sub { $LOCK_DIR };
	local *subs::_hint_claim_settle = sub { };
	local *subs::machine_name = sub { 'TestMachine' };
	local *subs::day_key = sub {
		return POSIX::strftime('%Y-%m-%d', localtime(int($_[0] / 1000)));
	};
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_adopt = sub { return house_utc(); };
	local *subs::device_setter = sub { 'server' };
	local *subs::sound_muted_for = sub { 0 };
	local *subs::health_initiative_speaks_here = sub { 1 };
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		return $SETTINGS{ join("\x1f", $opts->{'app'}, $opts->{'setting'}, $device) };
	};
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		push @WRITES, { %{$opts}, device => $device };
		$SETTINGS{ join("\x1f", $opts->{'app'}, $opts->{'setting'}, $device) } = $opts->{'value'};
		return {};
	};
	local *subs::health_initiative_hint = sub {
		my ($opts) = @_;
		push @HINT_CALLS, $opts;
		return $HINT;
	};
	local *subs::say_it = sub {
		my ($text) = @_;
		push @SAID, $text;
		return;
	};
	my $LOCKED = 0;
	local *Manager::padlock_global_locked = sub { $LOCKED };

	my $tick = \&subs::health_initiative_speak_tick;

	# --- the switch: off by default ------------------------------------------
	reset_world();
	is($tick->($NOW_TEN), 0, 'no switch setting -> no speech');
	is(scalar @SAID, 0, 'and nothing was said');
	is(scalar @HINT_CALLS, 0, 'and the hint was not even asked for');
	is(scalar @WRITES, 0, 'and no day was recorded');

	set_setting('health', 'initiative_voice', 'server', 'off');
	is($tick->($NOW_TEN), 0, 'the switch off -> no speech');

	# A tick saved on another machine is still seen.
	set_setting('health', 'initiative_voice', 'server', '');
	set_setting('health', 'initiative_voice', 'all', 'on');
	is($tick->($NOW_TEN), 1, 'the house row saying on is enough to speak');

	# --- the door and the hour ------------------------------------------------
	reset_world();
	set_setting('health', 'initiative_voice', 'server', 'on');

	$LOCKED = 1;
	is($tick->($NOW_TEN), 0, 'a locked house says nothing unprompted');
	$LOCKED = 0;

	is($tick->($NOW_THREE), 0, 'before eight in the morning is too early');
	is($tick->($NOW_TWENTY_ONE), 0, 'nine at night is the end of the waking day');

	# --- the day marker -------------------------------------------------------
	reset_world();
	set_setting('health', 'initiative_voice', 'server', 'on');
	set_setting('health', 'initiative_spoken_day', 'all', $DAY);
	is($tick->($NOW_TEN), 0, 'a day already spoken stays quiet');
	is(scalar @HINT_CALLS, 0, 'and the hint is not asked for again');

	# --- no resting hint ------------------------------------------------------
	reset_world();
	set_setting('health', 'initiative_voice', 'server', 'on');
	$HINT = {};
	is($tick->($NOW_TEN), 0, 'no resting hint -> no speech');
	is(scalar @SAID, 0, 'and nothing was said');
	is(scalar @WRITES, 0, 'and the day is not marked');

	# --- the one unprompted turn ---------------------------------------------
	reset_world();
	set_setting('health', 'initiative_voice', 'server', 'on');
	is($tick->($NOW_EIGHT), 1, 'eight in the morning is the first minute it speaks');
	is(scalar @SAID, 1, 'the hint is said once');
	like($SAID[0], qr/want to log/, 'the words are the hint the Today page carries');
	is(scalar @HINT_CALLS, 1, 'the hint is asked for once');
	is($HINT_CALLS[0]->{'allow'}, 1, 'the tick opens its own door for the derivation');
	is($HINT_CALLS[0]->{'now'}, $NOW_EIGHT, 'the hint is derived for the tick moment');
	is(ref $HINT_CALLS[0]->{'day_of'}, 'CODE', 'and bucketed by the house day');

	my @day_writes = grep { $_->{'setting'} eq 'initiative_spoken_day' } @WRITES;
	is(scalar @day_writes, 1, 'the day marker is written once');
	is($day_writes[0]->{'app'}, 'health', 'the marker is a Health setting');
	is($day_writes[0]->{'setting'}, 'initiative_spoken_day', 'the marker names the day it marks');
	is($day_writes[0]->{'value'}, $DAY, 'the marker carries the house day');
	is($day_writes[0]->{'device'}, 'all', 'the marker is house-wide, not per machine');

	is($tick->($NOW_TEN), 0, 'a second tick the same day is silent');
	is(scalar @SAID, 1, 'and the person hears it once');

	# --- the speaker and the speaker machine ---------------------------------
	{
		no warnings 'redefine';
		local *subs::health_initiative_speaks_here = $real_speaks_here;
		local *subs::device_setter = sub { 'server' };
		local *JawnOS::Platform::Audio::first_playback_pcm = sub { undef };
		local *JawnOS::Platform::Audio::player_available = sub { 0 };

		is(subs::health_initiative_speaks_here(), 0, 'a server with no card and no player stays quiet');

		local *JawnOS::Platform::Audio::first_playback_pcm = sub { 'hw:0,0' };
		is(subs::health_initiative_speaks_here(), 1, 'a server with a playback card speaks');

		local *JawnOS::Platform::Audio::first_playback_pcm = sub { undef };
		local *JawnOS::Platform::Audio::player_available = sub { 1 };
		is(subs::health_initiative_speaks_here(), 1, 'a machine whose player exists speaks');

		local *subs::device_setter = sub { 'mobile' };
		local *JawnOS::Platform::Audio::first_playback_pcm = sub { 'hw:0,0' };
		is(subs::health_initiative_speaks_here(), 0, 'the handheld never speaks the house hint');

		local *subs::device_setter = sub { 'controller' };
		is(subs::health_initiative_speaks_here(), 0, 'a controller never speaks it');
	}

	# --- a muted machine does not spend the day ------------------------------
	reset_world();
	set_setting('health', 'initiative_voice', 'server', 'on');
	local *subs::sound_muted_for = sub { 1 };
	is($tick->($NOW_TEN), 0, 'a muted machine says nothing');
	is(scalar @WRITES, 0, 'and keeps the day for an unmuted one');
	local *subs::sound_muted_for = sub { 0 };
}

# --- the wiring, from the source ---------------------------------------------
my $jobs = read_file("$root/perl/jobs.pl");
like($jobs, qr/name\s*=>\s*'health rest hint'.*?health_initiative_speak_tick/s,
	'the slow loops carry the health rest hint row');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::HealthInitiative' for qw\([^)]*health_initiative_speak_tick[^)]*\)/,
	'the tick is mapped in the domain loader');
like($loader, qr/JawnOS::Domain::HealthInitiative' for qw\([^)]*health_initiative_speaks_here[^)]*\)/,
	'the speaker gate is mapped too');

require JawnOS::Domain::Loader;
ok(subs::provides('health_initiative_speak_tick'), 'the tick answers by name');
ok(subs::provides('health_initiative_speaks_here'), 'the speaker gate answers by name');

done_testing();
