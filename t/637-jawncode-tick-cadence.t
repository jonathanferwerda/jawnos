# tests-for: lib/JawnOS/Domain/JawncodeTick.pm lib/JawnOS/Controller/manager_configure4.pm templates/configure/system_setting_list.html.ep public/js/manager/configure/08_where_audit.js perl/jobs.pl perl/help/topics_configure.pl
# covers:    The opt-in jawncode scheduler cadence: off by default, the
#            interval/due/next logic, the dispatcher and minion lock, the slow
#            loop hook, and the Configure switch/cadence controls.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

require JawnOS::Domain::Loader;

&subs::preload($_) for qw(
	jawncode_vm_tick jawncode_tick_enabled jawncode_tick_cadence
	jawncode_tick_interval jawncode_tick_last jawncode_tick_next
	jawncode_tick_due jawncode_tick_run jawncode_tick_tick
	_jawncode_tick_mark_last agent_tool_active_definitions
	clothesline_current_place
);

my %settings;
my $NOW = 1_800_000_000_000;
my $DISPATCHER = 'me';
my $LOCK_OK = 1;
my $locked = 0;
my @tick_calls;
my @DEFS;
my $PLACE_HOME = 0;

local *subs::setting_grabber = sub {
	my ($o) = @_;
	return $settings{ $o->{'setting'} };
};
local *subs::setting_setter = sub {
	my ($o) = @_;
	$settings{ $o->{'setting'} } = $o->{'value'};
	return { ok => 1, value => $o->{'value'} };
};
local *subs::rightNow = sub { $NOW };
local *subs::agent_tool_active_definitions = sub { return [ @DEFS ] };
local *subs::clothesline_current_place = sub {
	return { lat => 40, lon => -74, home => ($PLACE_HOME ? 1 : 0) };
};
local *subs::ai_house_me = sub { 'me' };
local *subs::ai_house_dispatcher = sub { $DISPATCHER };
local *subs::jawncode_vm_tick = sub {
	my (%o) = @_;
	push @tick_calls, \%o;
	return { ok => 1, now => $o{'now'}, fired => [], skipped => [], errors => [] };
};

package FakeMinion;
sub lock {
	$locked = 1;
	return $LOCK_OK;
}
sub unlock {
	$locked = 0;
	return 1;
}
package main;

my $minion = bless {}, 'FakeMinion';
local *subs::minion_grabber = sub { $minion };

ok(!subs::jawncode_tick_enabled(), 'off by default');
is(subs::jawncode_tick_cadence(), 'off', 'cadence off by default');
ok(!subs::jawncode_tick_due(), 'not due when off');
is(subs::jawncode_tick_next(), 0, 'no next when off');
is(subs::jawncode_tick_interval('5m'), 300_000, 'five minutes in ms');
is(subs::jawncode_tick_interval('off'), 0, 'off has no interval');

$settings{'jawncode_tick_enabled'} = 'on';
$settings{'jawncode_tick_cadence'} = '5m';
ok(subs::jawncode_tick_enabled(), 'enabled');
is(subs::jawncode_tick_cadence(), '5m', 'the cadence is read');
ok(subs::jawncode_tick_due(), 'due with no previous tick');

my $ran = subs::jawncode_tick_tick();
ok($ran, 'the tick runs when due');
is(scalar @tick_calls, 1, 'the VM tick is called once');
is($settings{'jawncode_tick_last'}, $NOW, 'the tick time is stored');
ok(!$locked, 'the lock is released');
ok(!subs::jawncode_tick_due(), 'not due right after a tick');
is(subs::jawncode_tick_next(), $NOW + 300_000, 'next run is last plus interval');

$NOW += 299_999;
ok(!subs::jawncode_tick_due(), 'not due before the interval');
$NOW += 1;
ok(subs::jawncode_tick_due(), 'due at the interval');

$DISPATCHER = 'other';
my $before = scalar @tick_calls;
ok(!subs::jawncode_tick_run(), 'only the dispatcher runs the tick');
is(scalar @tick_calls, $before, 'no VM tick off the dispatcher');
$DISPATCHER = 'me';

$LOCK_OK = 0;
$before = scalar @tick_calls;
ok(!subs::jawncode_tick_run(), 'a busy lock skips the tick');
is(scalar @tick_calls, $before, 'no VM tick while the lock is held');
$LOCK_OK = 1;

like(read_file('perl/jobs.pl'), qr/jawncode_tick_tick/, 'the slow loop calls the tick');
like(read_file('templates/configure/system_setting_list.html.ep'), qr/jawncode_tick_enabled/,
	'the panel has the switch');
like(read_file('templates/configure/system_setting_list.html.ep'), qr/jawncode_tick_cadence/,
	'the panel has the cadence');
like(read_file('public/js/manager/configure/08_where_audit.js'), qr/jawncode_tick_enabled/,
	'the JS saves the switch');
like(read_file('public/js/manager/configure/08_where_audit.js'), qr/jawncode_tick_cadence/,
	'the JS saves the cadence');
like(read_file('lib/JawnOS/Controller/manager_configure4.pm'), qr/jawncode_tick_next/,
	'the controller passes the next run');
like(read_file('perl/help/topics_configure.pl'), qr/jawncode scheduler/i,
	'the help topic names it');
ok(subs::provides('jawncode_tick_tick'), 'the loader registers the tick');

# ---- the cadence supplies place and the settings the definitions name ----
@DEFS = (
	{ name => 'place_item', compiled => { kind => 'capability', capability => {
		when => { all => [ { kind => 'place', place => 'home' } ] } } } },
	{ name => 'setting_item', compiled => { kind => 'capability', capability => {
		when => { all => [ { kind => 'setting', app => 'music', setting => 'play', on => 1 } ] } } } },
);
$settings{'play'} = 'on';
$PLACE_HOME = 1;
$NOW += 300_000;
my $before_context = scalar @tick_calls;
ok(subs::jawncode_tick_tick(), 'a tick with conditions still runs');
is(scalar @tick_calls, $before_context + 1, 'the VM tick receives a context');
my $context_call = $tick_calls[-1];
is($context_call->{'place'}, 'home', 'the cadence supplies the place');
is($context_call->{'app_state'}{'music/play'}, 'on',
	'and exactly the setting a condition names');

$PLACE_HOME = 0;
$NOW += 300_000;
subs::jawncode_tick_tick();
is($tick_calls[-1]{'place'}, 'away', 'and the place follows the reader');

done_testing();
