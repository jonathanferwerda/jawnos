#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/PhoneSettings.pm lib/JawnOS/Domain/Loader.pm
# covers:    The phone WRITE_SECURE_SETTINGS bridge wrappers (refresh rate,
#            brightness, dark mode, battery saver, private DNS) and the phone
#            power profiles (performance, balanced, power saver) that write
#            them, against the app's device.settings method.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
# The app fork sits beside this checkout. A task that edits the app keeps its
# worktree under ~/jawnos-app/worktrees/<task>; prefer it while it exists, so
# an unlanded app change is checked here, and fall back to the primary fork.
my $app_dir = "$ENV{'HOME'}/jawnos-app/worktrees/power-phone-profiles";
$app_dir = "$ENV{'HOME'}/jawnos-app/termux-app" unless -d $app_dir;
require "$root/lib/JawnOS/Domain/PhoneSettings.pm";

no warnings 'redefine';
my @calls;
my %settings = (
	refresh_rate => 'auto',
	brightness => 60,
	adaptive_brightness => 'no',
	dark_mode => 0,
	battery_saver => 0,
	private_dns_mode => 'opportunistic',
	private_dns_hostname => '',
);
my $bridge_mode = 'ok';
my $saver_state = 0;
*subs::device_call = sub {
	my ($method, $args) = @_;
	push @calls, [ $method, { %{ $args || {} } } ];
	if ($method eq 'power.battery_saver' && $args && exists $args->{'enabled'}) {
		my $want = $args->{'enabled'} ? 1 : 0;
		my $changed = $want != $saver_state ? 1 : 0;
		$saver_state = $want;
		return { ok => 1, supported => 1, battery_saver => $saver_state, changed => $changed };
	}
	return undef if $method eq 'power.battery_saver';
	if ($method eq 'device.settings') {
		return undef if $bridge_mode eq 'silent';
		return { ok => 0, supported => 0, error => 'unsupported' } if $bridge_mode eq 'unsupported';
		my $name = $args && defined $args->{'name'} ? $args->{'name'} : '';
		if (!$name) {
			return { ok => 1, supported => 1, granted => 1, settings => { %settings } };
		}
		if (!exists $settings{$name}) {
			return { ok => 0, supported => 1, granted => 1, error => 'unsupported' };
		}
		if ($args && exists $args->{'value'}) {
			my $bad = 0;
			if ($name eq 'brightness' && ($args->{'value'} !~ /^\d{1,3}$/ || $args->{'value'} > 100)) { $bad = 1; }
			if ($name eq 'adaptive_brightness' && $args->{'value'} !~ /^(?:yes|no)$/) { $bad = 1; }
			if ($name eq 'refresh_rate' && $args->{'value'} !~ /^(?:auto|standard|high)$/) { $bad = 1; }
			if ($name eq 'private_dns_mode' && $args->{'value'} !~ /^(?:off|opportunistic|hostname)$/) { $bad = 1; }
			if ($name eq 'private_dns_hostname' && $args->{'value'} !~ /\.[A-Za-z]/) { $bad = 1; }
			return { ok => 0, supported => 1, granted => 1, name => $name, error => 'bad_value' } if $bad;
			$settings{$name} = $args->{'value'};
			return { ok => 1, supported => 1, granted => 1, name => $name, value => $settings{$name} };
		}
		return { ok => 1, supported => 1, granted => 1, name => $name, value => $settings{$name} };
	}
	return undef;
};

# ### The whitelist matches the app's table [1]
{
	my $java = read_file("$app_dir/app/src/main/java/com/jawnos/app/JawnSecureSettings.java")
		if -f "$app_dir/app/src/main/java/com/jawnos/app/JawnSecureSettings.java";
	my $source = read_file("$root/lib/JawnOS/Domain/PhoneSettings.pm");
	like($source, qr/phone_profile_settings/, 'the phone profile table lives in PhoneSettings');
	like($source, qr/refresh_rate_phone_set/, 'the refresh rate wrapper is named to the ask');
	like($source, qr/private_dns_phone_set/, 'and the private DNS wrapper');
	SKIP: {
		skip 'app source not beside this checkout', 5 unless defined $java && length $java;
		like($java, qr/\"refresh_rate\", NAMESPACE_SECURE, \"peak_refresh_rate\"/, 'the app whitelists refresh_rate -> peak_refresh_rate');
		like($java, qr/\"brightness\", NAMESPACE_SYSTEM, \"screen_brightness\"/, 'and brightness -> screen_brightness');
		like($java, qr/\"adaptive_brightness\", NAMESPACE_SYSTEM, \"screen_brightness_mode\"/, 'and adaptive_brightness -> screen_brightness_mode');
		like($java, qr/\"dark_mode\", NAMESPACE_SECURE, \"ui_night_mode\"/, 'and dark_mode -> ui_night_mode');
		like($java, qr/\"private_dns_mode\", NAMESPACE_GLOBAL/, 'and private_dns_mode');
	}
}

# ### Reads and writes one setting [2]
{
	@calls = ();
	is(subs::refresh_rate_phone_read(), 'auto', 'auto is the default refresh mode');
	my $r = subs::refresh_rate_phone_set('high');
	ok($r->{'ok'}, 'high is written');
	is($r->{'value'}, 'high', 'and reads back high');
	is($settings{'refresh_rate'}, 'high', 'the setting took high');
	my $bad = subs::refresh_rate_phone_set('120');
	is($bad->{'ok'}, 0, 'a raw rate is refused');
	is($bad->{'error'}, 'unknown refresh rate mode', 'with a clear error');
	$r = subs::refresh_rate_phone_set('Standard');
	ok($r->{'ok'} && $r->{'value'} eq 'standard', 'case is folded to the standard mode');

	my $b = subs::brightness_phone_set(55);
	ok($b->{'ok'}, 'brightness writes a percentage');
	is($b->{'value'}, 55, 'and reads back');
	is(subs::brightness_phone_set(140)->{'ok'}, 0, 'out of range brightness is refused');
	is(subs::brightness_phone_set('x')->{'ok'}, 0, 'non-numeric brightness is refused');

	my $a = subs::adaptive_brightness_phone_set(1);
	ok($a->{'ok'}, 'adaptive brightness turns on');
	is($settings{'adaptive_brightness'}, 'yes', 'as yes');
	subs::adaptive_brightness_phone_set(0);
	is($settings{'adaptive_brightness'}, 'no', 'and off as no');
	is(subs::adaptive_brightness_phone_read(), 'no', 'reading back is the stored word');
	{
		local *subs::device_setter = sub { 'mobile' };
		is(subs::adaptive_brightness_phone_supported(), 1, 'a phone with the bridge supports adaptive brightness');
	}

	my $d = subs::dark_mode_phone_set(1);
	ok($d->{'ok'}, 'dark mode turns on');
	is($settings{'dark_mode'}, 'yes', 'as yes');
	subs::dark_mode_phone_set(0);
	is($settings{'dark_mode'}, 'no', 'and off as no');
	is(subs::dark_mode_phone_read(), 'no', 'reading back is the stored word');
	subs::dark_mode_phone_set(1);

	my $p = subs::private_dns_phone_set('hostname', 'dns.quad9.net');
	ok($p->{'ok'}, 'private DNS hostname mode saves');
	is($settings{'private_dns_mode'}, 'hostname', 'the mode is hostname');
	is($settings{'private_dns_hostname'}, 'dns.quad9.net', 'and the hostname is stored');
	my $read = subs::private_dns_phone_read();
	is($read->{'mode'}, 'hostname', 'the read returns the mode');
	is($read->{'hostname'}, 'dns.quad9.net', 'and the hostname');
	is(subs::private_dns_phone_set('automatic')->{'ok'}, 0, 'an unknown private DNS mode is refused');
	my $badhost = subs::private_dns_phone_set('hostname', 'not a host');
	ok(!$badhost->{'ok'}, 'a bad hostname fails');
	is($badhost->{'error'}, 'bad_value', 'as bad_value');
	is(subs::private_dns_phone_set('off')->{'ok'}, 1, 'off is accepted');
	is($settings{'private_dns_mode'}, 'off', 'and stored');
}

# ### The phone profiles [3]
{
	my $perf = subs::phone_profile_settings('performance');
	is($perf->{'refresh_rate'}, 'high', 'performance raises the refresh rate');
	is($perf->{'brightness'}, 100, 'and the brightness');
	is($perf->{'battery_saver'}, 'no', 'and leaves battery saver off');
	is($perf->{'adaptive_brightness'}, 'no', 'performance keeps manual brightness');
	my $bal = subs::phone_profile_settings('balanced');
	is($bal->{'refresh_rate'}, 'standard', 'balanced keeps the standard rate');
	is($bal->{'brightness'}, 70, 'at moderate brightness');
	ok(!exists $bal->{'dark_mode'}, 'balanced does not touch the night filter');
	my $saver = subs::phone_profile_settings('saver');
	is($saver->{'refresh_rate'}, 'standard', 'saver drops the rate to standard');
	is($saver->{'brightness'}, 40, 'and dims the screen');
	is($saver->{'dark_mode'}, 'yes', 'turns the night filter on');
	is($saver->{'battery_saver'}, 'yes', 'and Android Battery saver on');
	is_deeply(subs::phone_profile_settings('auto'), {}, 'auto writes no phone settings');
	is_deeply(subs::phone_profile_settings('turbo'), {}, 'an unknown plan writes nothing');

	@calls = ();
	my $applied = subs::phone_profile_apply('performance');
	ok($applied->{'ok'}, 'applying performance succeeds');
	is($applied->{'plan'}, 'performance', 'and names the plan');
	is($applied->{'applied'}{'refresh_rate'}, 'high', 'the refresh rate was written');
	is($settings{'refresh_rate'}, 'high', 'and took');
	is($settings{'brightness'}, '100', 'brightness took');
	is($applied->{'applied'}{'battery_saver'}, 0, 'battery saver is off');
	ok((grep { $_->[0] eq 'power.battery_saver' } @calls), 'through the battery saver bridge');

	@calls = ();
	my $adaptive = subs::phone_profile_apply('balanced', 'yes');
	ok($adaptive->{'ok'}, 'applying balanced with adaptive brightness succeeds');
	is($settings{'adaptive_brightness'}, 'yes', 'the profile block adaptive selection is applied');
	my @writes = grep { $_->[0] eq 'device.settings' && exists $_->[1]{'value'} } @calls;
	my @write_names = map { $_->[1]{'name'} } @writes;
	is_deeply(\@write_names, [qw(refresh_rate adaptive_brightness)],
		'adaptive On skips the fixed brightness level and writes refresh then adaptive last');
	ok(!(grep { $_ eq 'brightness' } @write_names),
		'no manual brightness percentage is sent while Android adaptive brightness owns the screen');
	is($write_names[-1], 'adaptive_brightness', 'adaptive brightness is still the final display write');

	$saver_state = 0;
	my $saved = subs::phone_profile_apply('saver');
	ok($saved->{'ok'}, 'applying the saver succeeds');
	is($settings{'refresh_rate'}, 'standard', 'saver set standard rate');
	is($settings{'brightness'}, '40', 'saver dimmed');
	is($settings{'dark_mode'}, 'yes', 'saver turned dark mode on');
	is($saver_state, 1, 'saver turned Android battery saver on');

	my $auto = subs::phone_profile_apply('auto');
	ok($auto->{'ok'}, 'auto answers ok');
	is($auto->{'skipped'}, 'no phone settings for this plan', 'auto writes nothing');
}

# ### Degrading without the bridge or the grant [4]
{
	@calls = ();
	$bridge_mode = 'unsupported';
	my $u = subs::phone_profile_apply('balanced');
	ok(!$u->{'ok'}, 'an unsupported bridge fails the writes');
	is($u->{'supported'}, 0, 'as unsupported');
	is(subs::refresh_rate_phone_set('high')->{'supported'}, 0, 'and each wrapper says unsupported');
	is(subs::refresh_rate_phone_read(), undef, 'reads answer undef');
	$bridge_mode = 'silent';
	is(subs::brightness_phone_set(50)->{'supported'}, 0, 'a silent bridge is unsupported');
	is(subs::brightness_phone_set(50)->{'ok'}, 0, 'and not ok');
	is_deeply(subs::phone_settings_read(), {}, 'the bulk read returns an empty hash');
	$bridge_mode = 'ok';
}

# ### The app carries the method and its doc [5]
{
	my $ds = read_file("$app_dir/app/src/main/java/com/jawnos/app/DeviceService.java")
		if -f "$app_dir/app/src/main/java/com/jawnos/app/DeviceService.java";
	SKIP: {
		skip 'app source not beside this checkout', 3 unless defined $ds && length $ds;
		like($ds, qr/\"device\.settings\"\.equals\(method\)/, 'the app routes device.settings');
		like($ds, qr/private JSONObject deviceSettings\(/, 'to deviceSettings()');
		like($ds, qr/permission_denied/, 'which refuses writes without WRITE_SECURE_SETTINGS');
	}
}

done_testing();
