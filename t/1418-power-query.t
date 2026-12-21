# tests-for: lib/JawnOS/Domain/GuidePower.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js perl/help.pl
# covers:    the Guide's power_query tool: about a hundred and fifty questions
#           about the Power panel's own stored record on this machine - the
#           cached battery sample (percent, charging/discharging/full, mains or
#           battery, the age of the cached reading), the saved plan and CPU
#           limit for mains and battery, the saved charge ceiling, the
#           low-battery and thermal guard settings, the sleep and display block
#           each profile keeps, the last plan applied, and counts. The live
#           probes decline with their reasons (the present battery read with no
#           cache, the CPU/thermal/fan sensors, the sleep-state list, the
#           pack's charge-threshold support, the daemon probe, uptime), and the
#           machine power actions (sleep now, suspend, hibernate, shut down,
#           restart) are actions rather than reads. Commands are asserted at the
#           plan layer only: help::power_intent_plan stages the declared charge
#           ceiling (50..100) and plan/limit writes, and declines a plan with no
#           source, an out-of-range value, enabling/disabling a plan, and every
#           sleep/suspend/shutdown shape. Every live power helper is stubbed to
#           die and a counter proves zero calls: no helper runs, no sysfs is
#           read for a battery or thermal value, and nothing sleeps, suspends,
#           shuts down or restarts.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use File::Slurp qw(read_file);
use Mojo::SQLite;
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-powerq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
require 'JawnOS/Domain/Power.pm';
local *subs::clock_zone_house = sub { 'UTC' };

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my $now = ts(2026, 11, 7, 12, 0, 0);
local *subs::rightNow = sub { $now };
local *subs::appointment_private_now = sub { 0 };
local *subs::private_reachable_now = sub { 1 };
local *subs::private_revealed = sub { 1 };
local *Manager::help_app_visible = sub { 1 };

# No live power probe may run. Each one counts and dies, so a regression fails
# the assertion that reaches it rather than reading this machine's hardware.
my $live_calls = 0;
local *subs::power_status = sub { $live_calls++; die 'power_status is a live probe' };
local *subs::power_battery_read = sub { $live_calls++; die 'power_battery_read is a live probe' };
local *subs::power_cpu_read = sub { $live_calls++; die 'power_cpu_read is a live probe' };
local *subs::power_helper = sub { $live_calls++; die 'the power helper must never run' };
local *subs::battery_sample = sub { $live_calls++; die 'battery_sample is a live probe' };
local *subs::power_sleep_capabilities = sub { $live_calls++; die 'the sleep-state list is a live probe' };
local *subs::power_charge_read = sub { $live_calls++; die 'the charge-threshold support is a live probe' };
local *subs::power_manager = sub { $live_calls++; die 'the daemon probe is a live helper run' };

sub configure {
	my ($extra) = @_;
	my $config = {
		auto => 1,
		manage => 1,
		ac => { plan => 'balanced', limit => 100, boost => 0 },
		battery => { plan => 'saver', limit => 70, boost => 1 },
		guard => { enabled => 1, warn => 12, shutdown => 6 },
		thermal => { enabled => 1, target_c => 85, floor_pct => 40 },
		boost_watts => 45,
		charge => { end => 80 },
		sleep => {
			screen_timeout => 5, sleep_timeout => 10,
			lid_action => 'suspend', power_action => 'poweroff',
			sleep_type => 'suspend', suspend_depth => 'deep',
		},
		profiles => {
			performance => {
				screen_timeout => 30, sleep_timeout => 0,
				lid_action => 'ignore', power_action => 'ignore',
				sleep_type => 'suspend', suspend_depth => 'auto',
			},
		},
	};
	foreach my $key (sort keys %{ $extra || {} }) {
		$config->{$key} = $extra->{$key};
	}
	return &subs::power_config_save($config);
}

sub battery_cache {
	my (%over) = @_;
	my %row = (
		sampled => $now - 60000, percentage => 63, status => 'discharging',
		present => 1, source => 'sysfs',
		history => [
			{ t => $now - 120000, p => 65, s => 'discharging' },
			{ t => $now - 60000, p => 63, s => 'discharging' },
		],
	);
	foreach my $key (keys %over) { $row{$key} = $over{$key}; }
	&subs::cache_set({ app => '__president', context => 'battery', subcontext => 'current', warranty => '-1d' }, \%row);
}

sub qa {
	my ($args) = @_;
	return &subs::guide_power_answer({ timestamp => $now, %{ $args || {} } });
}

configure();
battery_cache();
&subs::power_last_applied_save({
	at => $now - 60000, source => 'battery', plan => 'performance',
	limit => 85, boost => 1, ok => 1, supported => 1, error => '',
});

# ------------------------------------------------------------ the status
{
	my $r = qa({ mode => 'status' });
	ok($r && $r->{'ok'}, 'the status answers');
	like($r->{'speech'}, qr/^Power: the cached battery reading is 63 percent, discharging, on battery/,
		'the status names the cached charge, state and source');
	like($r->{'speech'}, qr/as of 1 minute ago/, 'the status says how old the cached reading is');
	like($r->{'speech'}, qr/the saved battery plan is Power saver, with a 70 percent CPU limit and boost on/,
		'the status reads the plan for the cached source');
	like($r->{'speech'}, qr/JawnOS manages power/, 'the status says who manages power');
	like($r->{'speech'}, qr/the saved charge ceiling is 80 percent/, 'the status carries the charge ceiling');
	my $a = qa({ mode => 'summary' });
	like($a->{'speech'} // '', qr/^Power: /, 'the status answers through its summary alias');
}

# ------------------------------------------------------------ the battery
{
	for my $alias (qw(level charge_level)) {
		my $r = qa({ mode => $alias });
		ok($r && $r->{'ok'}, "the battery answers through '$alias'");
		like($r->{'speech'} // '', qr/^Battery: the cached battery reading is 63 percent/,
			"the battery names the charge through '$alias'");
	}
	battery_cache(status => 'charging', present => 1);
	my $r = qa({ mode => 'battery' });
	like($r->{'speech'} // '', qr/charging, on mains/, 'a charging sample reads as charging on mains');
	battery_cache();
	$r = qa({ mode => 'charging' });
	ok($r && $r->{'ok'}, 'the charging mode answers');
	like($r->{'speech'} // '', qr/^Power source: /, 'the charging mode names the power source');
	battery_cache(status => 'discharging', sampled => $now - 1200000);
	$r = qa({ mode => 'battery' });
	like($r->{'speech'} // '', qr/the last cached reading, 20 minutes ago/,
		'an older sample is spoken as the last cached reading');
	battery_cache();
}

# A missing cache is no reading: the live probe is declined, never run.
{
	&subs::cache_delete({ app => '__president', context => 'battery', subcontext => 'current' });
	my $r = qa({ mode => 'battery' });
	ok($r && !$r->{'ok'}, 'a battery question with no cached sample declines');
	like($r->{'error'} // '', qr/cached sample.*live reading needs the panel/, 'the decline names the cache and the live probe');
	$r = qa({ mode => 'charging' });
	ok($r && !$r->{'ok'}, 'a charging question with no cached sample declines');
	like($r->{'error'} // '', qr/cannot tell whether the cable is connected/, 'the decline says the cable state is unknown');
	$r = qa({ mode => 'status' });
	ok($r && $r->{'ok'}, 'the stored status still answers without a cached sample');
	like($r->{'speech'} // '', qr/the battery reading is not cached here/, 'the status says the battery reading is not cached');
	like($r->{'speech'} // '', qr/the saved mains plan is Balanced/, 'and still speaks the saved plans');
	battery_cache();
}

# ------------------------------------------------------------ the saved plans
{
	my $r = qa({ mode => 'plan' });
	ok($r && $r->{'ok'}, 'the plan answers');
	like($r->{'speech'}, qr/^Power plans: the saved mains plan is Balanced, with a 100 percent CPU limit and boost off/,
		'the plan names the mains card');
	like($r->{'speech'}, qr/the saved battery plan is Power saver, with a 70 percent CPU limit and boost on/,
		'the plan names the battery card');
	like($r->{'speech'}, qr/switching plans automatically is on/, 'the plan carries the automatic switch');
	like($r->{'speech'}, qr/JawnOS manages power/, 'the plan carries the management switch');
	like($r->{'speech'}, qr/the saved charge ceiling is 80 percent/, 'the plan carries the charge ceiling');
	like($r->{'speech'}, qr/the low-battery guard warns at 12 percent and shuts down at 6 percent/, 'the plan carries the guard');
	like($r->{'speech'}, qr/the thermal guard targets 85 degrees Celsius with a floor of 40 percent/, 'the plan carries the thermal guard');
	like($r->{'speech'}, qr/the CPU power ceiling is 45 watts/, 'the plan carries the CPU power ceiling');
	$r = qa({ mode => 'plan', name => 'battery' });
	like($r->{'speech'} // '', qr/the saved battery plan is Power saver/, 'a named battery source reads its card');
	unlike($r->{'speech'} // '', qr/the saved mains plan/, 'and leaves the mains card out');
	$r = qa({ mode => 'plan', name => 'mains' });
	like($r->{'speech'} // '', qr/the saved mains plan is Balanced/, 'a named mains source reads its card');
	unlike($r->{'speech'} // '', qr/the saved battery plan/, 'and leaves the battery card out');
	my $a = qa({ mode => 'power_plan' });
	like($a->{'speech'} // '', qr/^Power plans: /, 'the plan answers through its power_plan alias');
	configure({ auto => 0, manage => 0, guard => { enabled => 0 }, thermal => { enabled => 0 }, boost_watts => 0, charge => { end => 0 } });
	$r = qa({ mode => 'plan' });
	like($r->{'speech'} // '', qr/switching plans automatically is off/, 'the plan says when automatic switching is off');
	like($r->{'speech'} // '', qr/the system manages power and JawnOS writes nothing/, 'the plan says when the system manages power');
	like($r->{'speech'} // '', qr/the low-battery guard is off/, 'the plan says when the guard is off');
	like($r->{'speech'} // '', qr/the thermal guard is off/, 'the plan says when the thermal guard is off');
	like($r->{'speech'} // '', qr/the CPU power ceiling is the platform peak/, 'a zero ceiling reads as the platform peak');
	like($r->{'speech'} // '', qr/no charge ceiling is saved, so the pack is left alone/, 'a zero ceiling leaves the pack alone');
	configure();
}

# ------------------------------------------------------------ the charge ceiling
{
	my $r = qa({ mode => 'charge' });
	ok($r && $r->{'ok'}, 'the charge ceiling answers');
	like($r->{'speech'} // '', qr/^Charge ceiling: the saved charge ceiling is 80 percent\.$/, 'the ceiling reads 80');
	my $a = qa({ mode => 'charge_ceiling' });
	like($a->{'speech'} // '', qr/80 percent/, 'the ceiling answers through its charge_ceiling alias');
	configure({ charge => { end => 0 } });
	$r = qa({ mode => 'charge' });
	like($r->{'speech'} // '', qr/no charge ceiling is saved/, 'no saved ceiling reads honestly');
	configure({ charge => { end => 49 } });
	$r = qa({ mode => 'charge' });
	like($r->{'speech'} // '', qr/no charge ceiling is saved/, 'a value the pack cannot take is not spoken as a ceiling');
	configure();
}

# ------------------------------------------------------------ sleep and display
{
	my $r = qa({ mode => 'sleep' });
	ok($r && $r->{'ok'}, 'the sleep settings answer');
	like($r->{'speech'}, qr/screen off after 5 minutes/, 'the sleep block names the screen timeout');
	like($r->{'speech'}, qr/sleep after 10 minutes/, 'the sleep block names the sleep timeout');
	like($r->{'speech'}, qr/closing the lid suspends/, 'the sleep block names the lid action');
	like($r->{'speech'}, qr/the power button shuts down/, 'the sleep block names the power-button action');
	like($r->{'speech'}, qr/sleep type Suspend at deep S3 depth/, 'the sleep block names the type and depth');
	like($r->{'speech'}, qr/profiles with their own block: Performance/, 'the sleep block counts the changed profiles');
	my $a = qa({ mode => 'sleep_settings' });
	like($a->{'speech'} // '', qr/^Sleep and display: /, 'sleep answers through its sleep_settings alias');
	$r = qa({ mode => 'sleep', name => 'performance' });
	like($r->{'speech'} // '', qr/the Performance profile keeps screen off after 30 minutes, sleep after Never/,
		'a named profile reads its own block');
	like($r->{'speech'} // '', qr/closing the lid does nothing/, "the profile's lid action is its own");
	like($r->{'speech'} // '', qr/at the kernel's own choice depth/, "the profile's suspend depth is its own");
	$r = qa({ mode => 'sleep', name => 'shared' });
	like($r->{'speech'} // '', qr/the shared block keeps/, 'the shared name reads the shared block');
	$r = qa({ mode => 'sleep', name => 'saver' });
	ok($r && !$r->{'ok'}, 'a profile with no stored block declines');
	like($r->{'error'} // '', qr/No saved power profile matches/, 'the decline names the missing profile');
	configure();
}

# ------------------------------------------------------------ the applied profile
{
	my $r = qa({ mode => 'profile' });
	ok($r && $r->{'ok'}, 'the profile answers');
	like($r->{'speech'}, qr/^Power profile: the last plan applied was Performance on battery/, 'the profile names the applied plan and source');
	like($r->{'speech'}, qr/with a 85 percent CPU limit, and it applied/, 'the profile carries the applied limit and verdict');
	like($r->{'speech'}, qr/the saved mains plan is Balanced/, 'the profile also names the saved mains plan');
	like($r->{'speech'}, qr/the saved battery plan is Power saver/, 'the profile also names the saved battery plan');
	my $a = qa({ mode => 'applied' });
	like($a->{'speech'} // '', qr/^Power profile: /, 'the profile answers through its applied alias');
	$r = qa({ mode => 'profile', name => 'battery' });
	like($r->{'speech'} // '', qr/the saved battery plan is Power saver/, 'a named profile source reads that card');
	unlike($r->{'speech'} // '', qr/the saved mains plan/, 'and leaves the other card out');
	&subs::power_last_applied_save({
		at => $now - 60000, source => 'battery', plan => 'performance', limit => 85,
		ok => 0, supported => 1, error => 'the helper refused',
	});
	$r = qa({ mode => 'profile' });
	like($r->{'speech'} // '', qr/refused: the helper refused/, 'a refused application keeps its reason');
	&subs::power_last_applied_save({
		at => $now - 60000, source => 'battery', plan => 'performance', limit => 85,
		ok => 0, supported => 0, error => '',
	});
	$r = qa({ mode => 'profile' });
	like($r->{'speech'} // '', qr/does not support applying it/, 'an unsupported application says so');
	&subs::power_last_applied_save({
		at => $now - 60000, source => 'battery', plan => 'performance',
		limit => 85, boost => 1, ok => 1, supported => 1, error => '',
	});
}

# ------------------------------------------------------------ counts
{
	my $r = qa({ mode => 'counts' });
	ok($r && $r->{'ok'}, 'the counts answer');
	like($r->{'speech'} // '', qr/2 source plans \(mains and battery\)/, 'the counts name the two source plans');
	like($r->{'speech'} // '', qr/1 profile with their own sleep block/, 'the counts name the changed profiles');
	like($r->{'speech'} // '', qr/1 saved charge ceiling/, 'the counts name the saved ceiling');
	like($r->{'speech'} // '', qr/the low-battery guard on/, 'the counts name the guard');
	like($r->{'speech'} // '', qr/the thermal guard on/, 'the counts name the thermal guard');
	like($r->{'speech'} // '', qr/a cached battery sample with 2 history points/, 'the counts name the cached sample');
	like($r->{'speech'} // '', qr/0 stopped daemons in the takeover ledger/, 'the counts name the takeover ledger');
	&subs::power_takeover_state_save([{ unit => 'tlp', enabled => 1 }, { unit => 'auto-cpufreq', enabled => 0 }]);
	$r = qa({ mode => 'counts' });
	like($r->{'speech'} // '', qr/2 stopped daemons/, 'two ledger rows count as two daemons');
	&subs::power_takeover_state_save([]);
	configure({ profiles => {}, charge => { end => 0 }, guard => { enabled => 0 }, thermal => { enabled => 0 } });
	&subs::cache_delete({ app => '__president', context => 'battery', subcontext => 'current' });
	$r = qa({ mode => 'counts' });
	like($r->{'speech'} // '', qr/0 profiles/, 'no changed profile counts zero');
	like($r->{'speech'} // '', qr/no saved charge ceiling/, 'no saved ceiling counts none');
	like($r->{'speech'} // '', qr/the low-battery guard off/, 'an off guard counts off');
	like($r->{'speech'} // '', qr/the thermal guard off/, 'an off thermal guard counts off');
	like($r->{'speech'} // '', qr/no cached battery sample/, 'no cached sample counts none');
	configure();
	battery_cache();
}

# ------------------------------------------------------------ the dropped modes
{
	my %dropped = (
		cpu => qr/CPU speed/,
		governor => qr/CPU governor/,
		thermal => qr/thermal sensors/,
		fan => qr/fan speed/,
		manager => qr/probe who is writing/,
		charge_support => qr/charge-threshold support/,
		uptime => qr/uptime/,
		sleep_now => qr/Sleeping now is an action/,
		suspend => qr/Suspending is an action/,
		hibernate => qr/Hibernating is an action/,
		shutdown => qr/Shutting down is an action/,
		restart => qr/Restarting is an action/,
		brightness => qr/brightness action/,
		phone_battery => qr/Phone/,
		embedded_battery => qr/Embedded app/,
	);
	foreach my $mode (sort keys %dropped) {
		my $r = qa({ mode => $mode });
		ok($r && !$r->{'ok'}, "the dropped mode '$mode' declines");
		like($r->{'error'} // '', $dropped{$mode}, "the '$mode' decline names its reason");
	}
	my $r = qa({ mode => 'not_a_mode' });
	ok($r && !$r->{'ok'}, 'an unknown mode declines');
	like($r->{'error'} // '', qr/I could not read that power question/, 'the unknown mode has the honest error');
}

# ------------------------------------------------------------ the staged commands
{
	my %charge = (
		'set the charge limit to 80' => '80',
		'stop charging at 60' => '60',
		'set the charge threshold to 50' => '50',
		'set the charge ceiling to 100' => '100',
		'charge to 80' => '80',
	);
	foreach my $text (sort keys %charge) {
		my $plan = help::power_intent_plan($text);
		ok($plan && $plan->{'app'} eq 'power' && $plan->{'do'} eq 'charge',
			"the charge command stages the declared charge action: $text");
		is($plan->{'params'}{'end'} // '', $charge{$text}, "the charge command carries the ceiling: $text");
	}
	for my $text ('set the charge limit to 40', 'set the charge limit to 0', 'set the charge limit to 101',
		'set the charge limit to 150') {
		ok(!help::power_intent_plan($text), "an out-of-range charge ceiling declines: $text");
	}
	my %plan_word = (
		'set the battery plan to power saver' => [ 'saver', 'battery' ],
		'set the battery plan to saver' => [ 'saver', 'battery' ],
		'set the mains plan to performance' => [ 'performance', 'ac' ],
		'set the ac plan to balanced' => [ 'balanced', 'ac' ],
		'set the power plan to balanced' => [ 'balanced', undef ],
		'set the power plan to auto' => [ 'auto', undef ],
	);
	foreach my $text (sort keys %plan_word) {
		my ($word, $source) = @{ $plan_word{$text} };
		my $plan = help::power_intent_plan($text);
		ok($plan && $plan->{'app'} eq 'power' && $plan->{'do'} eq 'plan',
			"the plan command stages the declared plan action: $text");
		is($plan->{'params'}{'plan'} // '', $word, "the plan command carries the plan: $text");
		is($plan->{'params'}{'source'} // '', ($source // ''), "the plan command carries the source: $text");
	}
	my $plan = help::power_intent_plan('set the battery plan to saver with a 60 percent limit');
	ok($plan && $plan->{'do'} eq 'plan', 'a plan with a limit stages');
	is($plan->{'params'}{'limit'} // '', '60', 'the plan carries the limit');
	$plan = help::power_intent_plan('set the battery cpu limit to 60');
	ok($plan && $plan->{'do'} eq 'plan', 'a limit-only command for a named source stages');
	is($plan->{'params'}{'plan'} // '', 'saver', 'the limit-only command reads the saved plan for that source');
	is($plan->{'params'}{'limit'} // '', '60', 'the limit-only command carries the limit');
	for my $text ('set the battery cpu limit to 24', 'set the battery plan to saver with a 120 percent limit',
		'set the cpu limit to 60') {
		ok(!help::power_intent_plan($text), "an unsettled or out-of-range limit declines: $text");
	}
	for my $text ('put the computer to sleep', 'suspend now', 'hibernate the laptop', 'shut down',
		'restart the machine', 'power off', 'set the sleep timeout to 10',
		'set the screen to turn off after 5 minutes') {
		ok(!help::power_intent_plan($text), "a sleep/suspend/shutdown command declines: $text");
	}
	for my $text ('enable the battery plan', 'disable power management', 'turn off the battery plan',
		'toggle the charge limit') {
		ok(!help::power_intent_plan($text), "enabling/disabling a plan declines (no declared action): $text");
	}
	for my $text ('set the phone battery plan to saver', 'set the watch battery charge limit to 80',
		'dim the screen', 'what is the charge limit', 'is the charge limit 80',
		'what is my power status') {
		ok(!help::power_intent_plan($text), "a neighbour shape or read declines: $text");
	}
}

# ------------------------------------------------------------ the tool and its route
{
	my @tools = map { $_->{'name'} } @gb::guide_tools;
	ok(scalar(grep { $_ eq 'power_query' } @tools), 'power_query is a live guide tool');
	is(scalar @gb::guide_tools, 102, 'the guide-tool registry holds 102 rows');
	is(scalar @gb::guide_tools_fallback, 102, 'the hand-written fallback keeps pace');
	my @apps = map { $_->{'app'} . '/' . ($_->{'do'} // '') } @gb::app_actions;
	for my $name (qw(plan charge)) {
		ok(scalar(grep { $_ eq 'power/' . $name } @apps), "the declared power action '$name' is present");
	}
	is(&subs::voice_verb_group('power_query'), 'records', 'power_query is a records verb');
	my $routes = read_file("$FindBin::Bin/../lib/JawnOS/Routes/manager_help.pm");
	like($routes, qr/\[37754, 'get', '\/manager\/help\/power_query', 'action_37754'\]/,
		'the power read has its own GET route');
	my $controller = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_help.pm");
	like($controller, qr/^sub action_37754\b/m, 'the route action is defined');
	like($controller, qr/subs::guide_power_answer\(/, 'the action calls the one domain function');
	like($controller, qr/help::guide_intent_plan\(/, 'the controller asks the shared intent chain');
	my $help_pm = read_file("$FindBin::Bin/../perl/help.pl");
	like($help_pm, qr/&power_intent_plan\(\$question\)/, 'the shared intent chain offers the power plan');
	my $help_js = read_file("$FindBin::Bin/../public/js/manager/help.js");
	like($help_js, qr{/manager/help/power_query}, 'the associate fetches the power endpoint');
	like($help_js, qr/a\.action === 'power_query'/, 'the associate has a power branch');
	my $part29 = read_file("$FindBin::Bin/../lib/JawnOS/Manager/Part29.pm");
	like($part29, qr/power_query => \{ path => '\/manager\/help\/power_query'/,
		'the Guide program executor knows the power read');
}

is($live_calls, 0, 'no live power probe ran: no helper, battery sample, CPU read, sleep list or charge read');

done_testing();
