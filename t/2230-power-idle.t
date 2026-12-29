#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Power.pm lib/JawnOS/Domain/PhoneSettings.pm lib/JawnOS/Domain/PowerLog.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_power.pm lib/JawnOS/Routes/manager_power.pm scripts/jawnos_power.pl scripts/jawnos_idle_x11.py templates/apps/power.html.ep public/js/manager/power.js perl/help/topics_apps.pl perl/jobs.pl perl/utility_jobs.pl
# covers:    The idle power saver: screen-off clock, temporary Power saver on a
#            computer, Android Battery saver plus the house phone saver on a
#            phone, wake restore, the X11 idle helper and the XFCE screen timer.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use Mojo::JSON qw(decode_json encode_json);
use Symbol qw(gensym);
use RepoSource;

my $root = repo_root();
my $scratch = tempdir(CLEANUP => 1);
my $sys = tempdir(CLEANUP => 1);
my $empty_sys = tempdir(CLEANUP => 1);

make_path(
	"$sys/class/power_supply/BAT0",
	"$sys/class/power_supply/AC",
	"$sys/devices/system/cpu/cpufreq/policy0",
);
write_file("$sys/class/power_supply/BAT0/capacity", "80\n");
write_file("$sys/class/power_supply/BAT0/status", "Discharging\n");
write_file("$sys/class/power_supply/AC/type", "Mains\n");
write_file("$sys/class/power_supply/AC/online", "0\n");
write_file("$sys/devices/system/cpu/cpufreq/policy0/scaling_governor", "schedutil\n");
write_file("$sys/devices/system/cpu/cpufreq/policy0/scaling_available_governors", "powersave schedutil performance\n");

local $ENV{'JAWNOS_POWER_SYSFS'} = $sys;
local $ENV{'JAWNOS_POWER_CONFIG_FILE'} = "$scratch/config.json";
local $ENV{'JAWNOS_POWER_STATE_FILE'} = "$scratch/state.json";
local $ENV{'JAWNOS_POWER_IDLE_FILE'} = "$scratch/idle.json";
local $ENV{'JAWNOS_POWER_SAVER_FILE'} = "$scratch/phone_saver";
local $ENV{'JAWNOS_POWER_TAKEOVER_FILE'} = "$scratch/takeover.json";
local $ENV{'JAWNOS_POWER_DRY_RUN'} = 1;
local $ENV{'JAWNOS_POWER_RK818_DISABLE'} = 1;
local $ENV{'JAWNOS_POWER_BOOT_ID'} = 'boot-one';

require "$root/lib/JawnOS/Domain/Power.pm";

no warnings 'redefine';
*subs::device_setter = sub { 'computer' };
my $now = 1_790_000_000_000;
*subs::rightNow = sub { $now };

my $screen_off = 0;
my $media_playing = 0;
my @calls;
*subs::power_helper = sub {
	my ($command, @args) = @_;
	push @calls, [ $command, @args ];
	return { ok => 1, supported => 1, method => 'x11', screen_off => $screen_off, idle_ms => 0, media_playing => $media_playing }
		if $command eq 'idle';
	return { ok => 1, supported => 1, plan => $args[0], limit => $args[1] }
		if $command eq 'apply';
	return { ok => 1, supported => 1, units => [] } if $command eq 'manager';
	return { ok => 1, supported => 0, reason => 'test stub' } if $command eq 'takeover' || $command eq 'boost' || $command eq 'charge';
	return { ok => 1, supported => 1 };
};

# ### The config and the helper [1]
is(subs::power_default_config()->{'idle'}{'enabled'}, 1, 'the idle saver defaults on');
is(subs::power_default_config()->{'idle'}{'minutes'}, 10, 'and waits ten minutes');
my $cleaned = subs::power_config_clean({ idle => { enabled => 0, minutes => 15 } });
is($cleaned->{'idle'}{'enabled'}, 0, 'the idle switch is stored');
is($cleaned->{'idle'}{'minutes'}, 15, 'and its wait');
is(subs::power_config_clean({ idle => { enabled => 1, minutes => 7 } })->{'idle'}{'minutes'}, 10,
	'a wait outside the offered list falls back to ten');
my $bad_idle = subs::power_idle_set({ minutes => 7 });
is($bad_idle->{'ok'}, 0, 'a bad idle wait is refused');
my $saved_idle = subs::power_idle_set({ enabled => 1, minutes => 5 });
ok($saved_idle->{'ok'}, 'the idle setting saves');
is(subs::power_config()->{'idle'}{'minutes'}, 5, 'and is read back');
subs::power_idle_set({ enabled => 1, minutes => 10 });

# ### The computer idle saver [2]
{
	my $config = {
		manage => 1, auto => 1,
		ac => { plan => 'balanced', limit => 60, boost => 0 },
		battery => { plan => 'balanced', limit => 60, boost => 0 },
		idle => { enabled => 1, minutes => 10 },
	};
	subs::power_config_save($config);
	my $wanted = { plan => 'balanced', limit => 60, boost => 0 };
	my $base_state = {
		at => $now, source => 'battery', plan => 'balanced', limit => 60, boost => 0,
		boot => 'boot-one', ok => 1, error => '', supported => 1,
	};
	subs::power_last_applied_save($base_state);
	unlink "$scratch/idle.json";

	$screen_off = 0;
	@calls = ();
	my $on = subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $base_state, mobile => 0 });
	is($on->{'active'}, 0, 'a screen that is on has no idle saver');
	my @applies = grep { $_->[0] eq 'apply' } @calls;
	is(scalar @applies, 0, 'and writes nothing');

	$screen_off = 1;
	my $first = subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $base_state, mobile => 0 });
	is($first->{'skipped'}, 'idle waiting', 'the first screen-off tick starts the clock');
	my $state = subs::power_idle_state();
	is($state->{'screen_off_since'}, $now, 'the screen-off time is stored');

	$now += 9 * 60_000;
	$now += 60_000;
	@calls = ();
	my $ten = subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $base_state, mobile => 0 });
	is($ten->{'active'}, 1, 'ten minutes of a dark screen starts the saver');
	is($ten->{'skipped'}, 'idle saver', 'and says why');
	@applies = grep { $_->[0] eq 'apply' } @calls;
	is(scalar @applies, 1, 'one CPU plan write');
	is_deeply($applies[0], [ 'apply', 'saver', 60 ], 'the saver plan keeps the saved limit');
	my $applied = subs::power_last_applied();
	is($applied->{'plan'}, 'saver', 'the applied row says saver');
	is($applied->{'idle'}, 1, 'and marks it as the idle override');
	$state = subs::power_idle_state();
	is($state->{'active'}, 1, 'the override is active');
	is($state->{'source'}, 'battery', 'for the battery source');

	@calls = ();
	$now += 10_000;
	my $still = subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $applied, mobile => 0 });
	is($still->{'active'}, 1, 'the next tick keeps the saver');
	@applies = grep { $_->[0] eq 'apply' } @calls;
	is(scalar @applies, 0, 'without rewriting it');

	$screen_off = 0;
	@calls = ();
	my $woke = subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $applied, mobile => 0 });
	is($woke->{'active'}, 0, 'a screen that wakes ends the override');
	is($woke->{'skipped'}, 'idle restored', 'and restores the saved plan');
	@applies = grep { $_->[0] eq 'apply' } @calls;
	is(scalar @applies, 1, 'one restore write');
	is_deeply($applies[0], [ 'apply', 'balanced', 60 ], 'back to the saved plan and limit');
	my $after = subs::power_last_applied();
	is($after->{'plan'}, 'balanced', 'the applied row is the saved plan again');
	is($after->{'idle'}, 0, 'and is not an idle override');
	is(subs::power_idle_state()->{'screen_off_since'}, 0, 'the screen-off clock is cleared');

	# Audio or video playing holds the saver off and ends an active override.
	unlink "$scratch/idle.json";
	subs::power_config_save($config);
	subs::power_last_applied_save($base_state);
	$screen_off = 1;
	$media_playing = 0;
	subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $base_state, mobile => 0 });
	$now += 10 * 60_000;
	my $playing_before = subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $base_state, mobile => 0 });
	is($playing_before->{'active'}, 1, 'the override starts before playback');
	@calls = ();
	$media_playing = 1;
	my $media_end = subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => subs::power_last_applied(), mobile => 0 });
	is($media_end->{'active'}, 0, 'media playing ends the idle override');
	is($media_end->{'skipped'}, 'media playing', 'and says why');
	my @media_restored = grep { $_->[0] eq 'apply' } @calls;
	is_deeply($media_restored[0], [ 'apply', 'balanced', 60 ], 'restoring the saved plan');
	is(subs::power_idle_state()->{'screen_off_since'}, 0, 'and clearing the screen-off clock');
	@calls = ();
	$now += 10 * 60_000;
	my $media_wait = subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => subs::power_last_applied(), mobile => 0 });
	is($media_wait->{'active'}, 0, 'a dark screen with media playing does not start the saver');
	is($media_wait->{'skipped'}, 'media playing', 'still because media is playing');
	@calls = ();
	$media_playing = 0;
	subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => subs::power_last_applied(), mobile => 0 });
	$now += 10 * 60_000;
	my $after_media = subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => subs::power_last_applied(), mobile => 0 });
	is($after_media->{'active'}, 1, 'the saver starts ten minutes after playback ends');
	$screen_off = 0;
	$media_playing = 0;
	subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => subs::power_last_applied(), mobile => 0 });

	# A plan that is already Power saver, or an Auto plan, is left alone.
	$screen_off = 1;
	subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $base_state, mobile => 0 });
	$now += 10 * 60_000;
	my $saver_tick = subs::power_idle_tick({
		config => $config, source => 'battery', wanted => { plan => 'saver', limit => 60, boost => 0 },
		last => { %{$base_state}, plan => 'saver' }, mobile => 0,
	});
	is($saver_tick->{'active'}, 0, 'an already-saver plan is not overridden');
	my $auto_tick = subs::power_idle_tick({
		config => $config, source => 'battery', wanted => { plan => 'auto', limit => 60, boost => 0 },
		last => { %{$base_state}, plan => 'auto' }, mobile => 0,
	});
	is($auto_tick->{'active'}, 0, 'an Auto plan is left to the machine');

	# A source change during the override re-applies the saver with the new
	# source's saved limit, and waking restores that source's plan.
	unlink "$scratch/idle.json";
	subs::power_last_applied_save($base_state);
	$screen_off = 1;
	subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $base_state, mobile => 0 });
	$now += 10 * 60_000;
	my $start = subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $base_state, mobile => 0 });
	is($start->{'active'}, 1, 'the override starts again');
	@calls = ();
	my $mains = { plan => 'balanced', limit => 50, boost => 0 };
	my $moved = subs::power_idle_tick({
		config => $config, source => 'ac', wanted => $mains, last => subs::power_last_applied(), mobile => 0,
	});
	is($moved->{'active'}, 1, 'plugging in while idle keeps the saver');
	@applies = grep { $_->[0] eq 'apply' } @calls;
	is_deeply($applies[0], [ 'apply', 'saver', 50 ], 'with the mains limit');
	$screen_off = 0;
	@calls = ();
	subs::power_idle_tick({ config => $config, source => 'ac', wanted => $mains, last => subs::power_last_applied(), mobile => 0 });
	@applies = grep { $_->[0] eq 'apply' } @calls;
	is_deeply($applies[0], [ 'apply', 'balanced', 50 ], 'waking restores the mains plan');

	# Disabling the idle saver restores an active override at once.
	unlink "$scratch/idle.json";
	subs::power_config_save($config);
	subs::power_last_applied_save($base_state);
	$screen_off = 1;
	subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $base_state, mobile => 0 });
	$now += 10 * 60_000;
	subs::power_idle_tick({ config => $config, source => 'battery', wanted => $wanted, last => $base_state, mobile => 0 });
	is(subs::power_idle_state()->{'active'}, 1, 'the override is active before disabling');
	@calls = ();
	my $disabled = subs::power_idle_set({ enabled => 0 });
	ok($disabled->{'ok'}, 'turning the idle saver off saves');
	is(subs::power_idle_state()->{'active'}, undef, 'and clears the override');
	@applies = grep { $_->[0] eq 'apply' } @calls;
	is_deeply($applies[0], [ 'apply', 'balanced', 60 ], 'restoring the saved plan');
	subs::power_idle_set({ enabled => 1, minutes => 10 });
}

# ### The phone idle saver [3]
{
	$ENV{'JAWNOS_POWER_SYSFS'} = $empty_sys;
	my $phone_screen_on = 0;
	my $phone_saver = 0;
	my $phone_media = 0;
	my @device_calls;
	*subs::device_setter = sub { 'mobile' };
	*subs::battery_sample = sub {
		return {
			source => 'bridge', present => 1, percentage => 50,
			status => 'discharging', plugged => 'unplugged',
		};
	};
	*subs::device_call = sub {
		my ($method, $args) = @_;
		push @device_calls, [ $method, { %{ $args || {} } } ];
		if ($method eq 'device.state') {
			return { screen_on => $phone_screen_on, battery_saver => $phone_saver, media_playing => $phone_media };
		}
		if ($method eq 'power.battery_saver') {
			my $want = $args && $args->{'enabled'} ? 1 : 0;
			my $changed = $want != $phone_saver ? 1 : 0;
			$phone_saver = $want;
			return { ok => 1, supported => 1, battery_saver => $phone_saver, changed => $changed };
		}
		return undef;
	};
	my $read = subs::power_battery_read();
	is($read->{'ac'}, 0, 'an UNPLUGGED phone battery is not mains');
	$phone_saver = 0;
	my $phone_config = {
		manage => 1, auto => 1,
		ac => { plan => 'balanced', limit => 100, boost => 0 },
		battery => { plan => 'performance', limit => 100, boost => 0 },
		idle => { enabled => 1, minutes => 10 },
	};
	my $wanted = { plan => 'performance', limit => 100, boost => 0 };
	my $battery = { present => 1, ac => 0, percentage => 50, status => 'discharging', source => 'bridge' };

	unlink "$scratch/idle.json", "$scratch/phone_saver";
	$phone_screen_on = 0;
	subs::power_idle_tick({ config => $phone_config, source => 'battery', wanted => $wanted, battery => $battery, mobile => 1 });
	$now += 10 * 60_000;
	@device_calls = ();
	my $start = subs::power_idle_tick({
		config => $phone_config, source => 'battery', wanted => $wanted,
		battery => $battery, mobile => 1,
	});
	is($start->{'active'}, 1, 'the phone starts its idle saver');
	my @sets = grep { $_->[0] eq 'power.battery_saver' } @device_calls;
	is(scalar @sets, 1, 'and asks the app for Android Battery saver');
	is($sets[0][1]{'enabled'}, 1, 'turning it on');
	ok(subs::power_phone_saver_active(), 'the house phone saver marker is set');
	my $state = subs::power_idle_state();
	is($state->{'phone_battery_saver_before'}, 0, 'it remembers Battery saver was off');
	is($state->{'phone_battery_saver_set'}, 1, 'and that it turned it on');

	@device_calls = ();
	$phone_screen_on = 1;
	my $woke = subs::power_idle_tick({
		config => $phone_config, source => 'battery', wanted => $wanted,
		battery => $battery, mobile => 1,
	});
	is($woke->{'active'}, 0, 'waking ends the phone idle saver');
	@sets = grep { $_->[0] eq 'power.battery_saver' } @device_calls;
	is(scalar @sets, 1, 'it asks the app to turn Battery saver back off');
	is($sets[0][1]{'enabled'}, 0, 'enabled 0');
	ok(!subs::power_phone_saver_active(), 'the phone saver marker is gone');

	# Battery saver already on: skip the system write and leave it on at wake.
	$phone_saver = 1;
	unlink "$scratch/idle.json", "$scratch/phone_saver";
	$phone_screen_on = 0;
	subs::power_idle_tick({ config => $phone_config, source => 'battery', wanted => $wanted, battery => $battery, mobile => 1 });
	$now += 10 * 60_000;
	@device_calls = ();
	my $already = subs::power_idle_tick({
		config => $phone_config, source => 'battery', wanted => $wanted,
		battery => $battery, mobile => 1,
	});
	is($already->{'active'}, 1, 'the phone saver still runs when Android is already saving');
	@sets = grep { $_->[0] eq 'power.battery_saver' } @device_calls;
	is(scalar @sets, 0, 'without writing Android Battery saver');
	@device_calls = ();
	$phone_screen_on = 1;
	subs::power_idle_tick({
		config => $phone_config, source => 'battery', wanted => $wanted,
		battery => $battery, mobile => 1,
	});
	@sets = grep { $_->[0] eq 'power.battery_saver' } @device_calls;
	is(scalar @sets, 0, 'and waking leaves it on');

	# Low battery: leave Android's own saver on at wake.
	$phone_saver = 0;
	unlink "$scratch/idle.json", "$scratch/phone_saver";
	$phone_screen_on = 0;
	subs::power_idle_tick({ config => $phone_config, source => 'battery', wanted => $wanted, battery => $battery, mobile => 1 });
	$now += 10 * 60_000;
	subs::power_idle_tick({
		config => $phone_config, source => 'battery', wanted => $wanted,
		battery => $battery, mobile => 1,
	});
	$phone_screen_on = 1;
	@device_calls = ();
	subs::power_idle_tick({
		config => $phone_config, source => 'battery', wanted => $wanted,
		battery => { %{$battery}, percentage => 10 }, mobile => 1,
	});
	@sets = grep { $_->[0] eq 'power.battery_saver' } @device_calls;
	is(scalar @sets, 0, 'ten percent leaves the system battery saver on at wake');
	is($phone_saver, 1, 'and Android keeps saving');

	# On mains the phone does not start the idle saver.
	unlink "$scratch/idle.json", "$scratch/phone_saver";
	$phone_screen_on = 0;
	$phone_saver = 0;
	@device_calls = ();
	subs::power_idle_tick({
		config => $phone_config, source => 'ac', wanted => { plan => 'balanced', limit => 100, boost => 0 },
		battery => { %{$battery}, ac => 1 }, mobile => 1,
	});
	$now += 10 * 60_000;
	my $mains = subs::power_idle_tick({
		config => $phone_config, source => 'ac', wanted => { plan => 'balanced', limit => 100, boost => 0 },
		battery => { %{$battery}, ac => 1 }, mobile => 1,
	});
	is($mains->{'active'}, 0, 'a plugged-in phone does not idle-save');
	@sets = grep { $_->[0] eq 'power.battery_saver' } @device_calls;
	is(scalar @sets, 0, 'and never touches Android Battery saver');

	# Media playing holds the phone saver off and ends an active one.
	$phone_saver = 0;
	$phone_media = 0;
	unlink "$scratch/idle.json", "$scratch/phone_saver";
	$phone_screen_on = 0;
	subs::power_idle_tick({ config => $phone_config, source => 'battery', wanted => $wanted, battery => $battery, mobile => 1 });
	$now += 10 * 60_000;
	subs::power_idle_tick({ config => $phone_config, source => 'battery', wanted => $wanted, battery => $battery, mobile => 1 });
	is(subs::power_idle_state()->{'active'}, 1, 'the phone override is active before playback');
	$phone_media = 1;
	@device_calls = ();
	my $phone_media_tick = subs::power_idle_tick({ config => $phone_config, source => 'battery', wanted => $wanted, battery => $battery, mobile => 1 });
	is($phone_media_tick->{'active'}, 0, 'media playing ends the phone idle saver');
	is($phone_media_tick->{'skipped'}, 'media playing', 'and says why');
	@sets = grep { $_->[0] eq 'power.battery_saver' } @device_calls;
	is(scalar @sets, 1, 'restoring Android Battery saver');
	is($sets[0][1]{'enabled'}, 0, 'enabled 0');
	ok(!subs::power_phone_saver_active(), 'the phone saver marker is gone');
	@device_calls = ();
	$now += 10 * 60_000;
	my $phone_media_wait = subs::power_idle_tick({ config => $phone_config, source => 'battery', wanted => $wanted, battery => $battery, mobile => 1 });
	is($phone_media_wait->{'active'}, 0, 'a dark screen with media playing does not start the phone saver');
	is($phone_media_wait->{'skipped'}, 'media playing', 'still because media is playing');
	@sets = grep { $_->[0] eq 'power.battery_saver' } @device_calls;
	is(scalar @sets, 0, 'without writing Battery saver');
	$phone_media = 0;
	$phone_screen_on = 1;
	$now += 10_000;

	# A stale marker is ignored.
	write_file("$scratch/phone_saver", time() . "\n");
	utime(time() - 500, time() - 500, "$scratch/phone_saver");
	is(subs::power_phone_saver_active(), 0, 'a stale phone saver marker expires');
	unlink "$scratch/phone_saver";
	is(subs::power_phone_saver_delay(5), 5, 'loops keep their sleep without the marker');
	write_file("$scratch/phone_saver", time() . "\n");
	is(subs::power_phone_saver_delay(5), 20, 'and stretch it four times with the marker');
	unlink "$scratch/phone_saver";
	*subs::device_setter = sub { 'computer' };
	$ENV{'JAWNOS_POWER_SYSFS'} = $sys;
}

# ### The applied plan on a phone records unsupported once [4]
{
	local $ENV{'JAWNOS_POWER_SYSFS'} = $empty_sys;
	*subs::device_setter = sub { 'mobile' };
	my $before = scalar @calls;
	my $answer = subs::power_apply_plan('battery', 'performance', 100);
	is($answer->{'ok'}, 1, 'the phone plan decision is recorded');
	is($answer->{'supported'}, 0, 'as unsupported');
	is(scalar @calls, $before, 'without running a helper');
	my $state = subs::power_last_applied();
	is($state->{'ok'}, 1, 'the tick dedupe can settle on it');
	is($state->{'supported'}, 0, 'and the app still says not available');
	*subs::device_setter = sub { 'computer' };
}

# ### A supported phone bridge applies the saved adaptive choice [4b]
{
	require "$root/lib/JawnOS/Domain/PhoneSettings.pm";
	local $ENV{'JAWNOS_POWER_SYSFS'} = $empty_sys;
	*subs::device_setter = sub { 'mobile' };
	my %phone_settings = (
		refresh_rate => 'standard',
		brightness => 70,
		adaptive_brightness => 'no',
		dark_mode => 0,
		battery_saver => 0,
	);
	my @phone_calls;
	*subs::device_call = sub {
		my ($method, $args) = @_;
		push @phone_calls, [ $method, { %{ $args || {} } } ];
		if ($method eq 'power.battery_saver') {
			my $want = ($args && $args->{'enabled'}) ? 1 : 0;
			$phone_settings{'battery_saver'} = $want;
			return { ok => 1, supported => 1, battery_saver => $want, changed => 1 };
		}
		if ($method eq 'device.settings') {
			my $name = ($args && defined $args->{'name'}) ? $args->{'name'} : '';
			if ($name && exists $phone_settings{$name} && exists $args->{'value'}) {
				$phone_settings{$name} = $args->{'value'};
				return { ok => 1, supported => 1, name => $name, value => $args->{'value'} };
			}
			return { ok => 0, supported => 1, error => 'unsupported' };
		}
		return { ok => 0, supported => 0, error => 'unexpected call' };
	};
	write_file("$scratch/config.json", encode_json({
		manage => 1,
		auto => 1,
		ac => { plan => 'balanced', limit => 100, boost => 0 },
		battery => { plan => 'saver', limit => 70, boost => 0 },
		sleep => { adaptive_brightness => 'no' },
		profiles => { balanced => { adaptive_brightness => 'yes' } },
	}));
	my $answer = subs::power_apply_plan('ac', 'balanced', 100);
	is($answer->{'ok'}, 1, 'a supported phone profile is applied');
	is($answer->{'supported'}, 1, 'and the phone bridge is supported');
	is($phone_settings{'adaptive_brightness'}, 'yes', 'the profile adaptive choice reaches the bridge');
	my @writes = grep { $_->[0] eq 'device.settings' && exists $_->[1]{'value'} } @phone_calls;
	is_deeply([ map { $_->[1]{'name'} } @writes ],
		[qw(refresh_rate adaptive_brightness)],
		'adaptive On skips the fixed brightness level and writes refresh then adaptive last');
	is($writes[-1][1]{'value'}, 'yes', 'and the last write turns adaptive brightness on');
	*subs::device_setter = sub { 'computer' };
}

# ### The log's phone source and plan [5]
{
	require "$root/lib/JawnOS/Domain/PowerLog.pm";
	is(subs::_power_log_flag('1'), 1, 'the power log helpers load');
	my $log = read_file("$root/lib/JawnOS/Domain/PowerLog.pm");
	like($log, qr/unplugged\|none\|unknown/, 'the power log treats UNPLUGGED as not a cable');
	like($log, qr/\$mobile \? undef : .*applied->\{'plan'\}/, 'and does not record the laptop plan on a phone');
}

# ### The Power window wiring [6]
{
	my $routes = read_file("$root/lib/JawnOS/Routes/manager_power.pm");
	like($routes, qr/\[\s*58322\s*,\s*'post'\s*,\s*'\/manager\/power\/idle'\s*,\s*'action_58322'\s*\]/,
		'the idle route is registered');
	my $controller = read_file("$root/lib/JawnOS/Controller/manager_power.pm");
	like($controller, qr/sub action_58322\b/, 'the idle action exists');
	like($controller, qr/power_idle_set\(\$params\)|power_idle_set\(\\%params\)/, 'and saves the idle setting');
	my $template = read_file("$root/templates/apps/power.html.ep");
	like($template, qr/id="power_idle_enabled"/, 'the Power page draws the idle switch');
	like($template, qr/id="power_idle_minutes"/, 'and the wait');
	like($template, qr/id="power_idle_save"/, 'and its Save button');
	my $js = read_file("$root/public/js/manager/power.js");
	like($js, qr/'#power_idle_save'/, 'the chunk binds the idle Save button');
	like($js, qr/function powerIdleSave/, 'with its own save function');
	like($js, qr{/manager/power/idle}, 'through the idle route');
	like($js, qr/status\.idle/, 'and renders the idle state');
	my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
	like($loader, qr/\bpower_idle_tick\b/, 'the idle tick is reachable by name');
	like($loader, qr/\bpower_idle_set\b/, 'and the setting');
	like($loader, qr/\bpower_phone_saver_active\b/, 'and the phone saver marker');
	my $help = read_file("$root/perl/help/topics_apps.pl");
	like($help, qr/Power saver while the screen is off/, 'the help names the idle saver');
	like($help, qr/restores the saved plan when the screen wakes/, 'and says it restores the saved plan');
	like($help, qr/XFCE\\'s own power manager \(xfconf\)/, 'and the XFCE screen timer');
	my $power_src = read_file("$root/lib/JawnOS/Domain/Power.pm");
	like($power_src, qr/power_idle_tick\(\{/, 'the watch calls the idle turn');
	like($power_src, qr/\$probe->\{'media_playing'\}/, 'the idle turn skips while media plays');
	like($power_src, qr/idle => \{ enabled => 1, minutes => 10 \}/, 'the idle config is in the defaults');
	my $jobs = read_file("$root/perl/jobs.pl");
	like($jobs, qr/power_phone_saver_delay\(5\)/, 'the LAN listener stretches while the phone saves');
	like($jobs, qr/power_phone_saver_active\(\) \? 2 : 0\.5/, 'and the mesh poll slows');
	my $utility = read_file("$root/perl/utility_jobs.pl");
	like($utility, qr/\$phone_saver && \$t ne 'navigation'/, 'the utility scheduler stretches non-navigation jobs');
	my $helper = read_file("$root/scripts/jawnos_power.pl");
	like($helper, qr/sub idle_probe\b/, 'the helper has an idle probe');
	like($helper, qr/media_playing/, 'the helper reports media playing');
	like($helper, qr/systemd-inhibit/, 'from an active idle inhibitor');
	like($helper, qr/method => 'xfce'/, 'and prefers XFCE xfconf for the screen timer');
	like($helper, qr/elsif \(\$command eq 'idle'\)/, 'and dispatches the idle command');
	like($helper, qr/dpms-on-ac-off/, 'setting the XFCE DPMS off time');
	like(read_file("$root/scripts/jawnos_idle_x11.py"), qr/XScreenSaverQueryInfo/, 'the X11 probe reads the screen saver idle time');
	like(read_file("$root/scripts/jawnos_idle_x11.py"), qr/DPMSInfo/, 'and the DPMS state');
}

# ### The helper's idle probe and the X11 script [7]
{
	my $script = "$root/scripts/jawnos_power.pl";
	my $err = gensym;
	local $ENV{'DISPLAY'} = '';
	local $ENV{'JAWNOS_X11_DIR'} = "$scratch/no-x";
	my $pid = open3(my $in, my $out, $err, $^X, $script, 'idle');
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	my $data = eval { decode_json($stdout) };
	ok(ref $data eq 'HASH' && $data->{'supported'} == 0, 'the idle probe says unsupported without an X display');
	like($data->{'reason'} || '', qr/display/i, 'and names the missing display');

	my @py_bin = grep { -x "$_/python3" } split /:/, ($ENV{'PATH'} || '/usr/bin:/bin');
	my $py = @py_bin ? "$py_bin[0]/python3" : '';
	SKIP: {
		skip('python3 is not installed', 1) unless length $py;
		local $ENV{'DISPLAY'} = ':987';
		open(my $fh2, '-|', $py, "$root/scripts/jawnos_idle_x11.py") or die "could not run the X11 probe: $!";
		my $json = do { local $/; <$fh2> } // '';
		close $fh2;
		my $answer = eval { decode_json($json) };
		ok(ref $answer eq 'HASH' && !$answer->{'supported'}, 'the X11 probe answers unsupported for a missing display');
	}

	# The XFCE screen timer is preferred over gsettings when xfconf answers.
	my $bin = "$scratch/bin";
	make_path($bin);
	write_file("$bin/xfconf-query", "#!/bin/sh\necho 24\n");
	chmod 0755, "$bin/xfconf-query";
	my $err3 = gensym;
	local $ENV{'JAWNOS_POWER_DRY_RUN'} = 1;
	local $ENV{'JAWNOS_POWER_ETC'} = "$scratch/etc";
	local $ENV{'JAWNOS_POWER_RUN'} = "$scratch/run";
	local $ENV{'PATH'} = "$bin:/usr/bin:/bin";
	my $pid3 = open3(my $in3, my $out3, $err3, $^X, $script, 'settings', '10', '0', 'suspend', 'suspend', '0', 'poweroff', 'shallow');
	close $in3;
	my $json3 = <$out3> // '';
	my $errtext = <$err3> // '';
	close $out3;
	close $err3;
	waitpid($pid3, 0);
	my $settings = eval { decode_json($json3) };
	ok(ref $settings eq 'HASH', 'the helper settings answer is JSON');
	is($settings->{'screen'}{'method'}, 'xfce', 'XFCE xfconf owns the screen timer')
		or diag("settings: $json3 $errtext");
	my ($dpms) = grep { ($_->{'path'} || '') eq '/xfce4-power-manager/dpms-on-ac-off' } @{ $settings->{'screen'}{'writes'} || [] };
	ok($dpms && $dpms->{'value'} == 10, 'and the chosen minutes are written to the XFCE DPMS off key');
}

done_testing();
