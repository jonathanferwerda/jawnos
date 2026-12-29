# tests-for: lib/JawnOS/Domain/Power.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_power.pm lib/JawnOS/Routes/manager_power.pm scripts/jawnos_power.pl templates/apps/power.html.ep public/js/manager/power.js perl/help/topics_apps.pl
# suite: exclusive
# covers:    The Power app's sleep and display block: the two timeouts, the
#            lid action shown only on a machine with a lid, the sleep states
#            the machine reports, the logind drop-in bytes, and the fixed
#            settings/sleep helper commands.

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
use Mojo::JSON qw(decode_json);
use Symbol qw(gensym);
use RepoSource;

my $root = repo_root();
my $scratch = tempdir(CLEANUP => 1);
my $sys = tempdir(CLEANUP => 1);
my $proc = tempdir(CLEANUP => 1);
my $bin = tempdir(CLEANUP => 1);
my $bin_screen = tempdir(CLEANUP => 1);
my $log = "$scratch/commands.log";

# A fake Linux machine: one battery, one lid, and a kernel that offers suspend,
# hibernate and both hybrids. The PATH holds only a fake systemctl, so the
# screen timer is honestly unsupported until a second PATH adds gsettings.
make_path(
	"$sys/power",
	"$sys/class/power_supply/BAT0",
	"$proc/acpi/button/lid/LID0",
);
write_file("$sys/power/state", "freeze mem disk\n");
write_file("$sys/power/mem_sleep", "[s2idle] deep\n");
write_file("$sys/class/power_supply/BAT0/type", "Battery\n");
write_file("$sys/class/power_supply/BAT0/capacity", "50\n");
write_file("$sys/class/power_supply/BAT0/status", "Discharging\n");
write_file("$proc/acpi/button/lid/LID0/state", "state:      open\n");

sub fake_command {
	my ($dir, $name) = @_;
	my $path = "$dir/$name";
	write_file($path, "#!/bin/sh\nprintf '%s|%s\\n' '$name' \"\$*\" >> '$log'\nexit 0\n");
	chmod 0755, $path;
	return $path;
}
fake_command($bin, 'systemctl');
my $systemctl = fake_command($bin_screen, 'systemctl');
my $gsettings = fake_command($bin_screen, 'gsettings');

# A fake xfconf-query: it logs the argument list and keeps one file per
# property, so a read returns what a previous write stored.
my $xfconf_store = tempdir(CLEANUP => 1);
write_file("$xfconf_store/ac", "1\n");
write_file("$xfconf_store/battery", "1\n");
write_file("$xfconf_store/power", "3\n");
write_file("$xfconf_store/saver", "false\n");
write_file("$xfconf_store/lock_sleep", "false\n");
write_file("$xfconf_store/power_lock", "true\n");
my $xfconf = "$bin_screen/xfconf-query";
write_file($xfconf, <<'SH');
#!/bin/sh
printf 'xfconf-query|%s\n' "$*" >> "$FAKE_LOG"
prop=; set=; assign=0
while [ $# -gt 0 ]; do
	case "$1" in
		-p) prop=$2; shift 2 ;;
		-s) set=$2; assign=1; shift 2 ;;
		*) shift ;;
	esac
done
	case "$prop" in
		*/lid-action-on-ac) key=ac ;;
		*/lid-action-on-battery) key=battery ;;
		*/power-button-action) key=power ;;
		*/saver/enabled) key=saver ;;
		*/lock/sleep-activation) key=lock_sleep ;;
		*/lock-screen-suspend-hibernate) key=power_lock ;;
		*) key=other ;;
	esac
if [ "$assign" = 1 ]; then
	printf '%s\n' "$set" > "$FAKE_STORE/$key"
elif [ -f "$FAKE_STORE/$key" ]; then
	IFS= read -r value < "$FAKE_STORE/$key"
	printf '%s\n' "$value"
fi
SH
chmod 0755, $xfconf;

local $ENV{'JAWNOS_POWER_SYSFS'} = $sys;
local $ENV{'JAWNOS_POWER_PROC'} = $proc;
local $ENV{'JAWNOS_POWER_CONFIG_FILE'} = "$scratch/config.json";
local $ENV{'JAWNOS_POWER_STATE_FILE'} = "$scratch/state.json";
local $ENV{'JAWNOS_POWER_HELPER'} = "$root/scripts/jawnos_power.pl";
local $ENV{'JAWNOS_POWER_DRY_RUN'} = '';
local $ENV{'JAWNOS_POWER_ETC'} = "$scratch/etc";
local $ENV{'PATH'} = $bin;
local $ENV{'DISPLAY'} = '';
local $ENV{'SUDO_USER'} = '';

require "$root/lib/JawnOS/Domain/Power.pm";

no warnings 'redefine';
*subs::device_setter = sub { 'computer' };
*subs::rightNow = sub { 1_790_000_000_000 };

# --- the saved block and its validation ------------------------------------
{
	my $config = subs::power_config();
	is($config->{'sleep'}{'screen_timeout'}, 0, 'the screen timer defaults to Never');
	is($config->{'sleep'}{'sleep_timeout'}, 0, 'the sleep timer defaults to Never');
	is($config->{'sleep'}{'lid_action'}, 'suspend', 'the lid action defaults to Suspend');
	is($config->{'sleep'}{'power_action'}, 'poweroff', 'the power-button action defaults to Shut down');
	is($config->{'sleep'}{'sleep_type'}, 'suspend', 'the sleep type defaults to Suspend');

	my $clean = subs::power_config_clean({
		ac => { plan => 'performance', limit => 90 },
		battery => { plan => 'saver', limit => 60 },
		sleep => { screen_timeout => 5, sleep_timeout => 60, lid_action => 'hibernate', power_action => 'suspend_lock', sleep_type => 'hibernate' },
	});
	is($clean->{'sleep'}{'screen_timeout'}, 5, 'a valid screen timeout is kept');
	is($clean->{'sleep'}{'sleep_timeout'}, 60, 'a valid sleep timeout is kept');
	is($clean->{'sleep'}{'lid_action'}, 'hibernate', 'a valid lid action is kept');
	is($clean->{'sleep'}{'power_action'}, 'suspend_lock', 'a valid power-button action is kept');
	is($clean->{'sleep'}{'sleep_type'}, 'hibernate', 'a valid sleep type is kept');
	is($clean->{'ac'}{'plan'}, 'performance', 'the mains plan survives a sleep edit');
	is($clean->{'battery'}{'limit'}, 60, 'the battery limit survives a sleep edit');

	my $bad = subs::power_config_clean({
		sleep => { screen_timeout => 7, sleep_timeout => 3, lid_action => 'explode', power_action => 'explode', sleep_type => 'teleport' },
	});
	is($bad->{'sleep'}{'screen_timeout'}, 0, 'an unknown screen timeout falls back to Never');
	is($bad->{'sleep'}{'sleep_timeout'}, 0, 'an unknown sleep timeout falls back to Never');
	is($bad->{'sleep'}{'lid_action'}, 'suspend', 'an unknown lid action falls back');
	is($bad->{'sleep'}{'power_action'}, 'poweroff', 'an unknown power-button action falls back');
	is($bad->{'sleep'}{'sleep_type'}, 'suspend', 'an unknown sleep type falls back');
	is(subs::power_config_clean({ sleep => { suspend_depth => 'deep' } })->{'sleep'}{'suspend_depth'}, 'deep',
		'a known suspend depth is kept');
	is(subs::power_config_clean({ sleep => { suspend_depth => 'teleport' } })->{'sleep'}{'suspend_depth'}, 'shallow',
		'an unknown suspend depth falls back to shallow');

	my $locked = subs::power_config_clean({ sleep => { lid_action => 'suspend_lock' } });
	is($locked->{'sleep'}{'lid_action'}, 'suspend_lock', 'Suspend + Lock is a lid action');

	# A profile block is the same four values, scoped to one plan. A plan the
	# person never changed falls back to the shared block.
	my $fallback = subs::power_sleep_block(subs::power_config(), 'performance');
	is($fallback->{'lid_action'}, 'suspend', 'a profile without its own block falls back to the shared one');
	is($fallback->{'power_action'}, 'poweroff', 'and the shared power-button action');

	my $profiles = subs::power_config_clean({
		sleep => { screen_timeout => 5 },
		profiles => {
			saver => { screen_timeout => 10, sleep_timeout => 30, lid_action => 'ignore', power_action => 'suspend_lock', sleep_type => 'suspend' },
			turbo => { screen_timeout => 5 },
		},
	});
	is($profiles->{'profiles'}{'saver'}{'screen_timeout'}, 10, 'a profile keeps its own screen timeout');
	is($profiles->{'profiles'}{'saver'}{'sleep_timeout'}, 30, 'and its own sleep timeout');
	is($profiles->{'profiles'}{'saver'}{'lid_action'}, 'ignore', 'and its own lid action');
	is($profiles->{'profiles'}{'saver'}{'power_action'}, 'suspend_lock', 'and its own power-button action');
	is($profiles->{'sleep'}{'screen_timeout'}, 5, 'the shared block still exists');
	ok(!exists $profiles->{'profiles'}{'turbo'}, 'an unknown profile is dropped');

	my $bad_profile = subs::power_config_clean({
		profiles => { saver => { screen_timeout => 7, lid_action => 'explode' } },
	});
	is($bad_profile->{'profiles'}{'saver'}{'screen_timeout'}, 0, 'an unknown profile timeout falls back');
	is($bad_profile->{'profiles'}{'saver'}{'lid_action'}, 'suspend', 'and an unknown profile lid action falls back');
}

# --- what the machine reports ----------------------------------------------
{
	my $caps = subs::power_sleep_capabilities();
	is($caps->{'lid'}, 1, 'the lid state file makes this a machine with a lid');
	is_deeply($caps->{'types'}, [qw(suspend hibernate hybrid_sleep suspend_then_hibernate)],
		'mem and disk offer every sleep state');
	is($caps->{'systemd'}, 1, 'the fake systemctl is found');
	is($caps->{'screen'}{'supported'}, 0, 'no gsettings or xset is honestly unsupported');
	like($caps->{'screen'}{'reason'}, qr/gsettings|xset/, 'and says why');

	{
		local $ENV{'JAWNOS_POWER_PROC'} = tempdir(CLEANUP => 1);
		is(subs::power_sleep_capabilities()->{'lid'}, 0, 'a machine with no lid state file has no lid');
	}
	{
		local $ENV{'PATH'} = $bin_screen;
		my $screen = subs::power_sleep_capabilities()->{'screen'};
		is($screen->{'supported'}, 1, 'gsettings makes the screen timer supported');
		is($screen->{'method'}, 'gsettings', 'and names the method');
	}

	write_file("$sys/power/state", "freeze mem\n");
	is_deeply([subs::power_supported_sleep_types()], ['suspend'], 'without disk only suspend is offered');
	write_file("$sys/power/state", "disk\n");
	is_deeply([subs::power_supported_sleep_types()], ['hibernate'], 'disk alone offers hibernate');
	write_file("$sys/power/state", "freeze mem disk\n");
	{
		local $ENV{'PATH'} = tempdir(CLEANUP => 1);
		is_deeply([subs::power_supported_sleep_types()], [], 'without systemctl no state is offered');
	}
}

# --- saving refuses what the machine cannot do -----------------------------
{
	local $ENV{'JAWNOS_POWER_DRY_RUN'} = 1;
	my $saved = subs::power_sleep_set({
		screen_timeout => 10,
		sleep_timeout => 15,
		lid_action => 'hibernate',
		power_action => 'suspend_lock',
		sleep_type => 'hibernate',
	});
	ok($saved->{'ok'}, 'a supported block is saved');
	ok($saved->{'applied'}{'dry_run'}, 'the dry run does not write the machine');
	is_deeply($saved->{'applied'}{'command'},
		[$^X, "$root/scripts/jawnos_power.pl", 'settings', 10, 15, 'hibernate', 'hibernate', 1, 'suspend_lock', 'shallow'],
		'the fixed settings command carries the four values and ownership');
	my $stored = decode_json(read_file("$scratch/config.json"));
	is($stored->{'sleep'}{'screen_timeout'}, 10, 'the screen timeout is persisted');
	is($stored->{'sleep'}{'sleep_timeout'}, 15, 'the sleep timeout is persisted');
	is($stored->{'sleep'}{'lid_action'}, 'hibernate', 'the lid action is persisted');
	is($stored->{'sleep'}{'power_action'}, 'suspend_lock', 'the power-button action is persisted');
	is($stored->{'sleep'}{'sleep_type'}, 'hibernate', 'the sleep type is persisted');
	is($stored->{'battery'}{'plan'}, 'saver', 'the old plan config is still there');

	write_file("$sys/power/state", "freeze mem\n");
	my $refused = subs::power_sleep_set({ sleep_type => 'hibernate' });
	is($refused->{'ok'}, 0, 'a hibernate the machine cannot do is refused');
	is($refused->{'supported'}, 0, 'and is reported unsupported');
	my $bad_value = subs::power_sleep_set({ screen_timeout => 7 });
	is($bad_value->{'ok'}, 0, 'a value outside the whitelist is refused');
	write_file("$sys/power/state", "freeze mem disk\n");

	# No systemctl at all: the screen timer can still save, but the helper is
	# told not to wake logind for a sleep state this machine cannot enter.
	{
		local $ENV{'PATH'} = tempdir(CLEANUP => 1);
		my $no_states = subs::power_sleep_set({ screen_timeout => 5 });
		ok($no_states->{'ok'}, 'a screen-only save works with no sleep states');
		is($no_states->{'sleep_ignored'}, 1, 'the sleep timer is reported ignored');
		is($no_states->{'applied'}{'command'}[4], 0, 'the helper is told the sleep timer is off');
	}

	# A plan-scoped save writes only when that plan is the one the machine is
	# on; the other profile's block is stored for the day it applies.
	{
		my $not_live = subs::power_sleep_set({
			plan => 'performance',
			screen_timeout => 10,
			sleep_timeout => 15,
			lid_action => 'ignore',
			sleep_type => 'suspend',
		});
		ok($not_live->{'ok'}, 'a profile block is stored');
		is($not_live->{'applied'}, undef, 'a profile that is not in effect is not written');
		my $stored_profile = decode_json(read_file("$scratch/config.json"));
		is($stored_profile->{'profiles'}{'performance'}{'screen_timeout'}, 10, 'the profile block is persisted');
		is($stored_profile->{'profiles'}{'performance'}{'lid_action'}, 'ignore', 'with its lid action');

		my $live = subs::power_sleep_set({
			plan => 'saver',
			screen_timeout => 5,
			sleep_timeout => 0,
			lid_action => 'suspend',
			sleep_type => 'suspend',
		});
		ok($live->{'applied'}{'dry_run'}, 'the profile in effect is written at once');
		is_deeply($live->{'applied'}{'command'},
			[$^X, "$root/scripts/jawnos_power.pl", 'settings', 5, 0, 'suspend', 'suspend', 1, 'suspend_lock', 'shallow'],
			'the fixed settings command carries the profile block and ownership');
	}

	my $now = subs::power_sleep_now('suspend');
	ok($now->{'dry_run'}, 'Sleep now is a dry run here');
	is_deeply($now->{'command'}, [$^X, "$root/scripts/jawnos_power.pl", 'sleep', 'suspend'],
		'the fixed sleep command carries one word');
	write_file("$sys/power/state", "freeze mem\n");
	my $no_hibernate = subs::power_sleep_now('hibernate');
	is($no_hibernate->{'supported'}, 0, 'Sleep now refuses an unsupported state');
	write_file("$sys/power/state", "freeze mem disk\n");

	# A controller's idle timer is the dark panel, not a suspend: its Leave menu
	# does not offer Sleep, so logind must not be given one either, even when an
	# older row still holds a timeout. The screen timeout is kept.
	{
		no warnings 'redefine';
		local *subs::device_setter = sub { 'controller' };
		my $controller = subs::power_sleep_set({
			screen_timeout => 10,
			sleep_timeout => 15,
			lid_action => 'suspend',
			sleep_type => 'suspend',
		});
		ok($controller->{'ok'}, 'a controller saves its screen timeout');
		is($controller->{'sleep_ignored'}, 1, 'and reports the sleep timeout ignored');
		is_deeply($controller->{'applied'}{'command'},
			[$^X, "$root/scripts/jawnos_power.pl", 'settings', 10, 0, 'suspend', 'suspend', 0, 'suspend_lock', 'shallow'],
			'logind is told the controller has no idle sleep');
	}
}

# --- the controller's Power page has no Sleep row ---------------------------
# The same page serves a laptop and a controller. A controller is not offered
# Sleep in its Leave menu, so the Power page must not offer the timer either,
# and the chunk must not post a value it cannot see.
{
	my $template = read_file("$root/templates/apps/power.html.ep");
	like($template, qr/device_setter\(\) \|\| ''\) eq 'controller'/,
		'the Power page knows it is on a controller');
	like($template, qr/A controller does not suspend; the screen goes dark instead/,
		'and says so where the sleep row would be');
	my $js = read_file("$root/public/js/manager/power.js");
	like($js, qr/if \(sleep\.length\) \{ data\.sleep_timeout = sleep\.val\(\); \}/,
		'a sleep row that is not on the page is not posted');
}

# --- the fixed helper ------------------------------------------------------
# Run the real helper. The drop-in goes to a temp ETC; gsettings and systemctl
# are fake scripts that log the argument list, so nothing real is touched.
sub helper {
	my (%want) = @_;
	my @args = @{ $want{'args'} || [] };
	local $ENV{'JAWNOS_POWER_SYSFS'} = $sys;
	local $ENV{'JAWNOS_POWER_DRY_RUN'} = $want{'dry'} ? 1 : '';
	local $ENV{'JAWNOS_POWER_ETC'} = $want{'etc'} || "$scratch/etc";
	local $ENV{'PATH'} = $want{'path'} || $bin;
	local $ENV{'DISPLAY'} = $want{'display'} || '';
	local $ENV{'SUDO_USER'} = $want{'sudo_user'} || '';
	local $ENV{'FAKE_LOG'} = $log;
	local $ENV{'FAKE_STORE'} = $xfconf_store;
	local $ENV{'JAWNOS_POWER_LID_STATE'} = "$scratch/lid.json";
	local $ENV{'JAWNOS_POWER_DEPTH_STATE'} = "$scratch/depth.json";
	my $script = "$root/scripts/jawnos_power.pl";
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	my $answer = eval { decode_json($stdout) };
	return $answer || { ok => 0, error => 'unreadable helper answer', stdout => $stdout, stderr => $stderr };
}

{
	write_file($log, '');
	my $etc = "$scratch/etc";
	my $settings = helper(path => $bin_screen, etc => $etc,
		args => ['settings', 5, 10, 'hibernate', 'hibernate']);
	ok($settings->{'ok'}, 'the settings are applied');
	my $path = "$etc/systemd/logind.conf.d/jawnos-power.conf";
	ok(-e $path, 'the logind drop-in is created in the logind.conf.d directory');
	is_deeply($settings->{'logind'}{'changed'}, 1, 'the first write changes the drop-in');
	my $bytes = read_file($path);
	like($bytes, qr/^\[Login\]$/m, 'the drop-in has a Login section');
	like($bytes, qr/^HandleLidSwitch=hibernate$/m, 'the lid action is written');
	like($bytes, qr/^HandleLidSwitchExternalPower=hibernate$/m, 'so is the external-power lid action');
	like($bytes, qr/^HandleLidSwitchDocked=ignore$/m, 'a docked lid is ignored');
	like($bytes, qr/^IdleAction=hibernate$/m, 'the idle action follows the sleep type');
	like($bytes, qr/^IdleActionSec=10min$/m, 'the idle timeout is in minutes');
	like($bytes, qr/^LidSwitchIgnoreInhibited=yes$/m, 'a plain write leaves the lid to the desktop');
	is($settings->{'screen'}{'supported'}, 1, 'gsettings is reported supported');
	is($settings->{'screen'}{'method'}, 'gsettings', 'and is the method used');
	is_deeply($settings->{'screen'}{'command'},
		[$gsettings, 'set', 'org.gnome.desktop.session', 'idle-delay', 300],
		'the screen delay is five minutes in seconds');
	like(read_file($log), qr/^gsettings\|set org\.gnome\.desktop\.session idle-delay 300$/m,
		'gsettings was actually run');

	my $again = helper(path => $bin_screen, etc => $etc,
		args => ['settings', 5, 10, 'hibernate', 'hibernate']);
	is($again->{'logind'}{'changed'}, 0, 'unchanged values do not rewrite the drop-in');

	my $never = helper(path => $bin_screen, etc => "$scratch/etc_never",
		args => ['settings', 0, 0, 'ignore', 'suspend']);
	my $never_bytes = read_file("$scratch/etc_never/systemd/logind.conf.d/jawnos-power.conf");
	like($never_bytes, qr/^IdleAction=ignore$/m, 'Never writes IdleAction=ignore');
	like($never_bytes, qr/^IdleActionSec=infinity$/m, 'and an infinite idle span');
	like($never_bytes, qr/^HandleLidSwitch=ignore$/m, 'Do nothing is ignore');

	my $no_screen = helper(path => $bin, etc => "$scratch/etc_noscreen",
		args => ['settings', 5, 10, 'suspend', 'suspend']);
	is($no_screen->{'ok'}, 1, 'the drop-in still applies without a screen tool');
	is($no_screen->{'screen'}{'supported'}, 0, 'the screen timer is reported unsupported');

	my $sudo_retry = helper(path => $bin_screen, etc => "$scratch/etc_sudo", sudo_user => 'jawn',
		args => ['settings', 5, 10, 'suspend', 'suspend']);
	is($sudo_retry->{'screen'}{'skipped'}, 1, 'a sudo retry does not touch the user screen again');

	my $bad_screen = helper(etc => "$scratch/etc_bad", args => ['settings', 7, 10, 'suspend', 'suspend']);
	is($bad_screen->{'ok'}, 0, 'an unknown screen timeout is refused by the helper');
	my $bad_lid = helper(etc => "$scratch/etc_bad", args => ['settings', 5, 10, 'explode', 'suspend']);
	is($bad_lid->{'ok'}, 0, 'an unknown lid action is refused by the helper');
}

# --- owning the lid and the suspend depth -----------------------------------
# A plan JawnOS manages takes the lid from the desktop and asks the kernel for
# deep S3. The release puts the desktop's action and the kernel's word back.
{
	write_file($log, '');
	write_file("$sys/power/mem_sleep", "[s2idle] deep\n");
	unlink "$scratch/lid.json";
	unlink "$scratch/depth.json";
	my $own = helper(path => $bin_screen, etc => "$scratch/etc_own",
		args => ['settings', 0, 0, 'suspend', 'suspend', 1, 'poweroff', 'deep']);
	ok($own->{'ok'}, 'owning the lid succeeds');
	like($own->{'logind'}{'text'}, qr/^LidSwitchIgnoreInhibited=no$/m,
		'owning keeps logind as the fallback behind a high-level sleep inhibitor');
	is($own->{'suspend_depth'}{'word'}, 'deep', 'the suspend depth is deep');
	is(read_file("$sys/power/mem_sleep"), "deep\n", 'the kernel is told deep');
	is($own->{'desktop_lid'}{'prior'}{'ac'}, 1, 'the desktop lid action is recorded');
	is($own->{'desktop_lid'}{'prior'}{'power'}, 3, 'the desktop power-button action is recorded');
	is(read_file("$xfconf_store/ac"), "1\n",
		'the desktop lid action is set to the plan action, not to nothing');
	like(read_file($log), qr/^xfconf-query\|.* -s 1$/m, 'xfconf is asked for the plan action');

	my $release = helper(path => $bin_screen, etc => "$scratch/etc_own",
		args => ['settings', 0, 0, 'suspend', 'suspend', 0, 'poweroff', 'deep']);
	ok($release->{'ok'}, 'releasing the lid succeeds');
	like($release->{'logind'}{'text'}, qr/^LidSwitchIgnoreInhibited=yes$/m,
		'releasing lets the desktop keep the lid');
	is(read_file("$sys/power/mem_sleep"), "s2idle\n", 'the kernel depth is put back');
	is(read_file("$xfconf_store/ac"), "1\n",
		'the desktop lid action is put back');
	is(read_file("$xfconf_store/power"), "3\n",
		'the desktop power-button action is put back');
	ok(!-e "$scratch/lid.json", 'the lid record is cleared');
	ok(!-e "$scratch/depth.json", 'the depth record is cleared');
	write_file("$sys/power/mem_sleep", "s2idle [deep]\n");
	my $shallow = helper(path => $bin_screen, etc => "$scratch/etc_shallow",
		args => ['settings', 0, 0, 'suspend', 'suspend', 1, 'poweroff', 'shallow']);
	is($shallow->{'suspend_depth'}{'word'}, 's2idle', 'shallow asks the kernel for s2idle');
	is(read_file("$sys/power/mem_sleep"), "s2idle\n", 'and writes it');
}

# --- Suspend + Lock ---------------------------------------------------------
# The screensaver is the lock on this desktop; choosing Suspend + Lock asks it
# to lock on sleep and still writes the plain suspend action to logind.
{
	write_file($log, '');
	write_file("$xfconf_store/ac", "1\n");
	write_file("$xfconf_store/battery", "1\n");
	write_file("$xfconf_store/power", "3\n");
	write_file("$xfconf_store/saver", "false\n");
	write_file("$xfconf_store/lock_sleep", "false\n");
	write_file("$xfconf_store/power_lock", "false\n");
	unlink "$scratch/lid.json";
	unlink "$scratch/depth.json";
	my $lock = helper(path => $bin_screen, etc => "$scratch/etc_lock",
		args => ['settings', 0, 0, 'suspend_lock', 'suspend', 1, 'suspend_lock', 'shallow']);
	ok($lock->{'ok'}, 'Suspend + Lock is accepted');
	like($lock->{'logind'}{'text'}, qr/^HandleLidSwitch=suspend$/m, 'the lid still suspends');
	like($lock->{'logind'}{'text'}, qr/^HandlePowerKey=suspend$/m, 'the power button suspends');
	like($lock->{'logind'}{'text'}, qr/^PowerKeyIgnoreInhibited=no$/m, 'logind acts through the desktop power key');
	is(read_file("$xfconf_store/saver"), "true\n", 'the screensaver is enabled');
	is(read_file("$xfconf_store/lock_sleep"), "true\n", 'the screensaver locks on sleep');
	is(read_file("$xfconf_store/power_lock"), "true\n", 'the power manager locks on suspend');
	is(read_file("$xfconf_store/power"), "1\n", 'the desktop power button is set to the plan action');
	is($lock->{'desktop_lid'}{'prior'}{'power'}, 3, 'its previous action is recorded');
	is(scalar @{ $lock->{'lock'}{'set'} || [] }, 3, 'all three lock settings are set');
}

# --- the sleep command -----------------------------------------------------
{
	write_file($log, '');
	my $sleep = helper(path => $bin_screen, args => ['sleep', 'hibernate']);
	ok($sleep->{'ok'}, 'hibernate is sent to systemctl');
	is($sleep->{'word'}, 'hibernate', 'the fixed word is named in the answer');
	is_deeply($sleep->{'command'}, [$systemctl, 'hibernate'], 'the argument list is one fixed word');
	like(read_file($log), qr/^systemctl\|hibernate$/m, 'systemctl was actually run');

	write_file($log, '');
	my $dry = helper(path => $bin_screen, dry => 1, args => ['sleep', 'suspend']);
	ok($dry->{'dry_run'}, 'a dry run reports without sleeping');
	is_deeply($dry->{'command'}, [$systemctl, 'suspend'], 'and carries the command');
	is(read_file($log), '', 'a dry run does not touch systemctl');

	my $bad = helper(path => $bin_screen, args => ['sleep', 'explode']);
	is($bad->{'ok'}, 0, 'an unknown sleep word is refused');
}

# --- the route, controller and loader --------------------------------------
{
	my $routes = read_file("$root/lib/JawnOS/Routes/manager_power.pm");
	like($routes, qr/\[\s*53015\s*,\s*'post'\s*,\s*'\/manager\/power\/sleep'\s*,\s*'action_53015'\s*\]/,
		'the sleep settings route and action are a pair');
	like($routes, qr/\[\s*53016\s*,\s*'post'\s*,\s*'\/manager\/power\/sleep_now'\s*,\s*'action_53016'\s*\]/,
		'the Sleep now route and action are a pair');

	my $controller = read_file("$root/lib/JawnOS/Controller/manager_power.pm");
	like($controller, qr/^sub action_53015\b/m, 'the sleep settings action exists');
	like($controller, qr/^sub action_53016\b/m, 'the Sleep now action exists');
	like($controller, qr/&subs::power_sleep_set\(/, 'the sleep action calls the domain');
	like($controller, qr/&subs::power_sleep_now\(/, 'the Sleep now action calls the domain');

	my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
	like($loader, qr/JawnOS::Domain::Power' for qw\([^)]*\bpower_sleep_set\b/, 'the sleep save is loaded');
	like($loader, qr/JawnOS::Domain::Power' for qw\([^)]*\bpower_sleep_now\b/, 'the sleep now is loaded');
	like($loader, qr/JawnOS::Domain::Power' for qw\([^)]*\bpower_sleep_capabilities\b/, 'the capability read is loaded');
}

# --- the UI, the help topic and the translations ---------------------------
{
	my $template = read_file("$root/templates/apps/power.html.ep");
	like($template, qr/id="power_screen_timeout"/, 'the screen timeout has its select');
	like($template, qr/id="power_sleep_timeout"/, 'the sleep timeout has its select');
	like($template, qr/id="power_lid_row"/, 'the lid row exists');
	like($template, qr/id="power_lid_action"/, 'the lid action has its select');
	like($template, qr/id="power_adaptive_brightness_row"/, 'the adaptive brightness row exists');
	like($template, qr/id="power_adaptive_brightness"/, 'the adaptive brightness has its select');
	like($template, qr/\$sleep_caps->\{'adaptive_brightness'\}/, 'the adaptive brightness row is conditional on the phone bridge');
	like($template, qr/id="power_button_action"/, 'the power-button action has its select');
	like($template, qr/value="suspend_lock"/, 'Suspend + Lock is offered');
	like($template, qr/id="power_sleep_type"/, 'the sleep type has its select');
	like($template, qr/id="power_sleep_now"/, 'the Sleep now button exists');
	like($template, qr/\$sleep_caps->\{'lid'\}/, 'the lid row is conditional on a lid');

	my $js = read_file("$root/public/js/manager/power.js");
	like($js, qr{\$\.post\('/manager/power/sleep'}, 'saving posts to the fixed sleep route');
	like($js, qr{\$\.post\('/manager/power/sleep_now'}, 'Sleep now posts to the fixed route');
	like($js, qr/powerSleepTypes\(/, 'the sleep type list is rebuilt from what the machine supports');
	like($js, qr/sleepCaps\.lid/, 'the lid row follows the capability read');
	like($js, qr/sleepCaps\.adaptive_brightness/, 'the adaptive brightness row follows the capability read');
	like($js, qr/data\.adaptive_brightness/, 'the adaptive brightness choice is posted');
	like($js, qr/data\.power_action/, 'the power-button action is posted');
	like($js, qr/#power_screen_timeout, #power_sleep_timeout, #power_lid_action, #power_button_action, #power_sleep_type/,
		'editing any sleep control holds the card against the status poll');
	like($js, qr/removeClass\('power_dirty'\)/, 'a saved sleep block clears its dirty mark');
	like($js, qr/removeData\('picked'\)/, 'saving the active sleep profile releases the poll pin so a source change can follow the new plan');
	like($js, qr/screen\.supported === 0/, 'an unsupported screen timer is never claimed');

	require "$root/perl/help.pl";
	my $topic = $help::topic{'power'};
	ok($topic, 'the help registry still has a Power topic');
	like($topic->{'summary'}, qr/sleep/i, 'the summary names sleep');
	my $body = join(' ', @{ $topic->{'body'} });
	like($body, qr/screen/i, 'the help body explains the screen timer');
	like($body, qr/lid/i, 'the help body explains the lid action');
	like($body, qr/suspend/i, 'the help body names the sleep states');
	my $steps = join(' ', @{ $topic->{'steps'} });
	like($steps, qr/Sleep and display/i, 'the steps walk through the sleep card');

	require "$root/perl/language.pl";
	my %seen;
	for my $lang ( @language::languages ) {
		my $word = language::translate($lang->{'code'}, 'power');
		isnt($word, 'power', $lang->{'code'} . ' still translates the app name');
		$seen{$lang->{'code'}}++;
	}
	is(scalar(keys %seen), 16, 'all sixteen interface languages are present');
}

done_testing();
