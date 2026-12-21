# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuidePower.pm perl/help.pl
# covers:    the fast path for power questions: spoken and typed status, the
#           cached battery reading and charging state, the saved charge
#           ceiling, the plan and CPU limit for mains and battery, the sleep
#           and display settings, the applied profile and counts settle without
#           the model in the watch funnel, the Guide's deterministic rule and
#           its learned fast path - while the parser declines embedded board,
#           watch and deck batteries, a phone's own battery, screen brightness,
#           sleep/rest and appointment shapes, the live CPU/thermal/fan and
#           daemon readings, uptime, and every command (a charge/plan write
#           stays with the staged power actions; sleep, suspend and shutdown
#           stay with the Power window). The power seam is pinned both ways:
#           Embedded, Network and Phone decline this machine's battery/power
#           words so the power lane claims them. Nothing runs a power helper:
#           every live source is stubbed, and the plans are asserted as hashes
#           only, with a helper counter proving zero calls.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-powerfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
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

my $live_calls = 0;
local *subs::power_status = sub { $live_calls++; die 'power_status is a live probe' };
local *subs::power_battery_read = sub { $live_calls++; die 'power_battery_read is a live probe' };
local *subs::power_cpu_read = sub { $live_calls++; die 'power_cpu_read is a live probe' };
local *subs::power_helper = sub { $live_calls++; die 'the power helper must never run' };
local *subs::battery_sample = sub { $live_calls++; die 'battery_sample is a live probe' };
local *subs::power_sleep_capabilities = sub { $live_calls++; die 'the sleep-state list is a live probe' };
local *subs::power_charge_read = sub { $live_calls++; die 'the charge-threshold support is a live probe' };
local *subs::power_manager = sub { $live_calls++; die 'the daemon probe is a live helper run' };

&subs::power_config_save({
	auto => 1, manage => 1,
	ac => { plan => 'balanced', limit => 100, boost => 0 },
	battery => { plan => 'saver', limit => 70, boost => 1 },
	guard => { enabled => 1, warn => 12, shutdown => 6 },
	thermal => { enabled => 1, target_c => 85, floor_pct => 40 },
	boost_watts => 45, charge => { end => 80 },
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
});
&subs::power_last_applied_save({
	at => $now - 60000, source => 'battery', plan => 'performance',
	limit => 85, boost => 1, ok => 1, supported => 1, error => '',
});
&subs::cache_set({ app => '__president', context => 'battery', subcontext => 'current', warranty => '-1d' }, {
	sampled => $now - 60000, percentage => 63, status => 'discharging',
	present => 1, source => 'sysfs',
	history => [
		{ t => $now - 120000, p => 65, s => 'discharging' },
		{ t => $now - 60000, p => 63, s => 'discharging' },
	],
});

sub fast { my ($t) = @_; return eval { &subs::voice_funnel_fast($t, {}) } }
sub params { my ($t) = @_; return eval { &subs::_voice_funnel_power_params($t, {}) } }
sub rule { my ($t) = @_; return eval { &subs::guide_turn_action_rule({ question => $t }) } }
sub learned { my ($t) = @_; return eval { &subs::_guide_fast_params('power_query', $t, {}) } }

# ------------------------------------------------------------ claimed reads
my @claimed = (
	["What's my battery?", 'battery'],
	["What's my battery level?", 'battery'],
	['How much battery do I have?', 'battery'],
	['Am I charging?', 'charging'],
	['Is the laptop plugged in?', 'charging'],
	['What is my power status?', 'status'],
	["What's my power summary?", 'status'],
	['What is my charge limit?', 'charge'],
	['What is the saved charge ceiling?', 'charge'],
	['What power plan is set for battery?', 'plan'],
	["What's the plan for mains?", 'plan'],
	['What is my power plan?', 'plan'],
	['What are my sleep settings?', 'sleep'],
	["What's my screen timeout?", 'sleep'],
	['What is the suspend depth?', 'sleep'],
	['Which power profile is applied?', 'profile'],
	['How many power plans are there?', 'counts'],
);

foreach my $case (@claimed) {
	my ($text, $mode) = @{$case};
	my $p = params($text);
	ok($p && ref $p eq 'HASH', "params settle: $text");
	is($p->{'mode'} // '', $mode, "params mode is $mode: $text");
	my $r = fast($text);
	ok($r && ($r->{'kind'} // '') eq 'power_query', "the funnel handles it as power_query: $text");
	like($r->{'speech'} // '', qr/^(?:Power|Battery|Power source|Power plans|Charge ceiling|Sleep and display|Power profile|Power keeps)\b/,
		"the funnel answers from the stored power record: $text");
	my $g = rule($text);
	ok($g && ($g->{'action'} // '') eq 'power_query', "the Guide rule settles it as power_query: $text");
	my $l = learned($text);
	ok($l && ref $l eq 'HASH', "the learned fast path settles it: $text");
}

# The plan source name settles through the parser.
{
	my $p = params('What power plan is set for battery?');
	is($p->{'name'} // '', 'battery', 'the plan parser carries the named battery source');
	$p = params("What's the plan for mains?");
	is($p->{'name'} // '', 'ac', 'the plan parser carries the named mains source');
	$p = params('What is the charge limit?');
	is($p->{'mode'} // '', 'charge', 'the charge ceiling has its own mode');
	$p = params('How many power plans are there?');
	is($p->{'mode'} // '', 'counts', 'the counts shape has its own mode');
}

# ------------------------------------------------------------ the seam, both ways
{
	for my $text ("What's my battery?", 'What is my power status?', 'Am I charging?') {
		my $embedded = eval { &subs::_voice_funnel_embedded_params($text, {}) };
		ok(!$embedded, "Embedded declines this machine's battery/power: $text");
		my $network = eval { &subs::_voice_funnel_network_params($text, {}) };
		ok(!$network, "Network declines this machine's battery/power: $text");
		my $r = fast($text);
		ok($r && ($r->{'kind'} // '') eq 'power_query', "the power lane still claims it: $text");
	}
	# Embedded keeps its own boards; the power lane declines them.
	my $embedded = eval { &subs::_voice_funnel_embedded_params("What's the watch battery?", {}) };
	ok($embedded && ($embedded->{'mode'} // '') eq 'battery', 'Embedded claims a board battery');
	ok(!params("What's the watch battery?"), 'the power lane declines a board battery');
}

# ------------------------------------------------------------ the declines
{
	my %declines = (
		'How is the spare board battery?' => 'a board battery',
		"How's the kitchen deck's battery?" => 'a deck battery',
		"How is the pico's battery?" => 'a pico battery',
		"What's my phone's battery?" => 'a phone battery',
		'How much battery does my handset have?' => 'a handset battery',
		"What's my screen brightness?" => 'screen brightness',
		'Dim the display.' => 'a brightness command',
		'How bright is the screen?' => 'a brightness question',
		'When did I sleep last night?' => 'a sleep/rest question',
		"What's my sleep schedule?" => 'a sleep schedule',
		'How many hours did I sleep?' => 'a sleep-hours question',
		'What appointment do I have?' => 'an appointment',
		"What's my sleep timer?" => 'a sleep timer',
		'Wake me at 7.' => 'an alarm',
		'Set the charge limit to 80.' => 'a charge command',
		'Set the power plan to saver.' => 'a plan command',
		'Enable the battery plan.' => 'an enable command',
		'Shut down the machine.' => 'a shutdown command',
		'Put the computer to sleep.' => 'a sleep command',
		'Suspend now.' => 'a suspend command',
		'Restart the machine.' => 'a restart command',
		"What's my CPU temperature?" => 'a thermal reading',
		"What's the fan speed?" => 'a fan reading',
		"What's my CPU speed?" => 'a CPU speed reading',
		'Who manages power?' => 'the daemon probe',
		"What's my uptime?" => 'uptime',
		"What's my wifi status?" => 'network',
		"What's the volume?" => 'sound',
		"What's the weather?" => 'weather',
		'Show my photos.' => 'gallery',
	);
	foreach my $text (sort keys %declines) {
		my $p = params($text);
		ok(!$p, 'the power parser declines ' . $declines{$text} . ": $text");
	}
}

# ------------------------------------------------------------ the plans own every change
{
	my $plan = help::power_intent_plan('set the charge limit to 80');
	ok($plan && $plan->{'app'} eq 'power' && $plan->{'do'} eq 'charge', 'the charge ceiling stages the declared charge action');
	is($plan->{'params'}{'end'} // '', '80', 'the charge plan carries the ceiling');
	$plan = help::power_intent_plan('stop charging at 60');
	ok($plan && $plan->{'do'} eq 'charge', 'the stop-charging shape stages the charge action');
	is($plan->{'params'}{'end'} // '', '60', 'the stop-charging shape carries the ceiling');
	$plan = help::power_intent_plan('set the battery plan to power saver');
	ok($plan && $plan->{'do'} eq 'plan', 'the battery plan stages the declared plan action');
	is($plan->{'params'}{'plan'} // '', 'saver', 'the battery plan carries the plan');
	is($plan->{'params'}{'source'} // '', 'battery', 'the battery plan carries the source');
	$plan = help::power_intent_plan('go to power saver power mode.');
	ok($plan && $plan->{'do'} eq 'plan', 'a power mode sentence stages the declared plan action');
	is($plan->{'params'}{'plan'} // '', 'saver', 'and carries the canonical saver plan');
	$plan = help::power_intent_plan('set the battery cpu limit to 60');
	ok($plan && $plan->{'do'} eq 'plan', 'the limit-only command stages the saved plan with the limit');
	is($plan->{'params'}{'plan'} // '', 'saver', 'the limit-only command reads the saved plan');
	is($plan->{'params'}{'limit'} // '', '60', 'the limit-only command carries the limit');
	for my $text ('set the charge limit to 40', 'set the battery cpu limit to 24',
		'set the power plan to saver with a 120 percent limit', 'put the computer to sleep',
		'suspend now', 'shut down', 'restart the machine', 'enable the battery plan',
		'disable power management', 'what is the charge limit') {
		ok(!help::power_intent_plan($text), "the power plan declines: $text");
	}
}

is($live_calls, 0, 'no live power probe ran by any fast path or plan');

done_testing();
