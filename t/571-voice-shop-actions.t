# tests-for: perl/gb/09_voice_actions_house.pl lib/JawnOS/Routes/manager_market.pm lib/JawnOS/Controller/manager_market.pm lib/JawnOS/Routes/manager_store.pm lib/JawnOS/Controller/manager_store.pm lib/JawnOS/Controller/manager_clock.pm perl/help/topics_business.pl perl/help/topics_apps.pl
# covers:    The shop-side actions voice was missing: the shopping list read, a
#           removal from that list (a write, so it asks first), the till's sales
#           total for today and who is working a till today. Every entry names a
#           route the server dispatches, a kind and method that agree, an
#           app-scoped help topic and a speech sub; the two writes and reads
#           speak their JSON answer, and the bridge refuses an unknown action and
#           a write missing its required parameter rather than guessing. Also
#           pins the clock route's bare snooze: with no uuid it snoozes the
#           alarm that is ringing, leaves an armed future alarm alone, and
#           refuses cleanly with missing when nothing rings.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

use JawnOSTest;
use Mojolicious;
use Mojo::Transaction::HTTP;

require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';

# ------------------------------------------------------------ the registry
my %by;
foreach my $a ( @gb::app_actions ) {
	$by{ ($a->{'app'} // '') . '/' . ($a->{'do'} // '') } = $a;
}

my @mine = qw(market/list market/remove_item store/sales_today store/shifts_today);
my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
my %topic_app = map { (help::get($_->{'id'})->{'app'} // '') => 1 } help::catalogue();

foreach my $key ( @mine ) {
	my $a = $by{$key};
	ok($a, "$key is declared") or next;
	ok(defined $a->{'desc'} && length $a->{'desc'}, "$key has a description");
	like($a->{'kind'} // '', qr/^(?:read|write)$/, "$key has a known kind");
	is(lc($a->{'method'} // ''), ($a->{'kind'} // '') eq 'read' ? 'get' : 'post',
		"$key uses the method its kind requires");
	ok($route{ lc($a->{'method'} // '') . ' ' . ($a->{'route'} // '') },
		"$key names a real route");
	ok($topic_app{ $a->{'app'} }, "$key names an app with a help topic");
	ok(ref $a->{'speech'} eq 'CODE', "$key can speak its result");
	is(ref $a->{'params'}, 'HASH', "$key declares a parameter map");
	my $said = eval { $a->{'speech'}->({}, {}) };
	ok(defined $said && length $said, "$key speaks a sentence from an empty answer");
}

# The reads are GETs; sales today takes an optional period, the removal is a POST that names
# the item and carries a confirmation because it changes the list.
is_deeply([ sort keys %{ $by{'market/list'}->{'params'} } ], [], 'market list takes no parameters');
is_deeply([ sort keys %{ $by{'store/sales_today'}->{'params'} } ], ['period'], 'sales today takes an optional period');
is_deeply([ sort keys %{ $by{'store/shifts_today'}->{'params'} } ], [], 'shifts today takes no parameters');

my $remove = $by{'market/remove_item'} or BAIL_OUT('no market removal entry');
is($remove->{'kind'}, 'write', 'removing a shopping item is a write');
ok($remove->{'required'}->{'text'}, 'removing a shopping item requires the item text');
ok(defined $remove->{'confirm'} && length $remove->{'confirm'}, 'removing a shopping item asks before acting');

# The routes resolve to the actions this change added.
is($route{'get /manager/market/list'}, 'action_4363', 'the shopping list route answers its action');
is($route{'post /manager/market/item_delete'}, 'action_3463', 'the delete route answers its action');
is($route{'get /manager/store/sales/today'}, 'action_50206', 'the sales route answers its action');
is($route{'get /manager/store/shift/today'}, 'action_6983', 'the shift route answers its action');

# ------------------------------------------------------------ speech shapes
my $list = $by{'market/list'};
like($list->{'speech'}->({ count => 2, items => [
	{ text => 'Milk' }, { text => 'Eggs' },
] }), qr/2 items on the shopping list.*Milk.*Eggs/, 'the list speaks its count and names items');
like($list->{'speech'}->({ items => [ { text => 'Milk' } ] }),
	qr/1 item on the shopping list.*Milk/, 'one item is singular');
like($list->{'speech'}->({ count => 0, items => [] }), qr/shopping list is empty/,
	'an empty list says so');
like($list->{'speech'}->({ count => 6, items => [
	{ text => 'A' }, { text => 'B' }, { text => 'C' }, { text => 'D' },
] }), qr/6 items.*and 2 more/, 'the list caps the names it reads');
ok(defined $list->{'speech'}->(), 'the list survives a missing answer');

like($remove->{'speech'}->({ deleted => 1 }, { text => 'milk' }),
	qr/I removed milk from the shopping list/, 'the removal names what it removed');
like($remove->{'speech'}->({ deleted => 0 }, { text => 'milk' }),
	qr/could not find milk/, 'a removal that matched nothing says so');
ok(defined $remove->{'speech'}->(), 'the removal survives a missing answer');

my $sales = $by{'store/sales_today'};
like($sales->{'speech'}->({ count => 2, total => 15.5, items => 3 }),
	qr/2 sales today for 15\.50.*3 items/, 'sales today speaks the count, total and items');
like($sales->{'speech'}->({ count => 1, total => 4, items => 1 }),
	qr/1 sale today for 4\.00.*1 item\b/, 'one sale reads as a single sale');
like($sales->{'speech'}->({ count => 0, total => 0 }), qr/not sold anything today/,
	'no sales says nothing was sold');
ok(defined $sales->{'speech'}->(), 'sales today survives a missing answer');

my $shifts = $by{'store/shifts_today'};
like($shifts->{'speech'}->({ count => 2, people => [
	{ name => 'Jordan' }, { name => 'Sam' },
] }), qr/2 people are working today.*Jordan.*Sam/, 'shifts today names who is working');
like($shifts->{'speech'}->({ count => 1, people => [ { name => 'Jordan' } ] }),
	qr/One person is working today.*Jordan/, 'one person reads as singular');
like($shifts->{'speech'}->({ count => 0, people => [] }), qr/No one has opened a till today/,
	'an empty day says no till was opened');
ok(defined $shifts->{'speech'}->(), 'shifts today survives a missing answer');

# ------------------------------------------------------------ the clock snooze
# Row 10's evidence: the clock alarm entry already carries the snooze action and
# speaks it. The route still matches the alarm by uuid, so this pins the wording
# the row claims rather than the uuid lookup itself.
my $alarm = $by{'clock/alarm'} or BAIL_OUT('no clock alarm entry');
like($alarm->{'speech'}->({}, { action => 'snooze' }), qr/I snoozed the alarm/,
	'the clock alarm action speaks a snooze');

# ------------------------------------------------------------ the bridge errors
# The executor refuses an action the registry does not declare, and a write whose
# required parameter is absent, before it ever reaches a route. The stubs keep
# this a unit test: no database and no real request.
require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Domain/VoiceFunnel.pm';
&subs::preload('voice_brain');

{
	no warnings 'redefine';
	local *Manager::help_app_visible = sub { 1 };
	local *Manager::media_unlock_device = sub { 'device123' };

	my $fake_app = Mojolicious->new(quiet => 1);
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path('/manager/help/app');
	my $c = $fake_app->build_controller($tx);

	my $unknown = Manager::app_action_execute($c,
		{ action => 'app', app => 'market', do => 'nonsense' }, { voice => 1, scope_app => 'market' });
	ok(!$unknown->{'ok'}, 'an undeclared action does not run');
	like($unknown->{'error'}, qr/do not know that action/, 'and says it does not know the action');

	my $noparam = Manager::app_action_execute($c,
		{ action => 'app', app => 'market', do => 'remove_item', params => {} }, { voice => 1, scope_app => 'market' });
	ok(!$noparam->{'ok'}, 'a removal with no item does not run');
	like($noparam->{'error'}, qr/I need the item to remove/, 'and names the missing parameter');
}

ok(!JawnOS::Routes->lookup('get', '/manager/market/not_a_route'), 'a route the server does not have is absent');

# ------------------------------------------------------------ the clock's bare snooze
# A spoken "snooze the alarm" carries no uuid. The route must find the alarm that
# is ringing, never an armed future one, and answer missing when nothing rings.
require 'JawnOS/Controller/manager_clock.pm';

{
	no warnings 'once';
	package ClockAlarmProbe;
	sub new {
		my ($class, %p) = @_;
		return bless {
			params => $p{'params'} || {},
			session => $p{'session'} || { authentication => 'approved', privilege => 'citizen', source => '' },
			answer => undef,
		}, $class;
	}
	sub param {
		my ($s, $k, $v) = @_;
		if (@_ >= 3) { $s->{'params'}->{$k} = $v; return $v; }
		return $s->{'params'}->{$k};
	}
	sub session { my ($s, $k) = @_; return $s->{'session'}->{$k} }
	sub render { my ($s, %o) = @_; $s->{'answer'} = $o{'json'}; return $s }
	sub rendered { my ($s, $code) = @_; $s->{'status'} = $code; return $s }
	package main;
}

my $clock_now = 1_700_000_000_000;
my ($written, @stopped, @dismissed, @relayed);
my $run_alarm = sub {
	my ($alarms, $params) = @_;
	($written, @stopped, @dismissed, @relayed) = (undef);
	no warnings 'redefine';
	no warnings 'once';
	local *subs::rightNow = sub { $clock_now };
	local *subs::guest_browser_session = sub { 0 };
	local *subs::clock_lock_take = sub { {} };
	local *subs::clock_lock_drop = sub { 1 };
	local *subs::clock_alarms_read = sub { $alarms };
	local *subs::clock_alarms_write = sub { 1 };
	local *subs::clock_write_device_alarm = sub { my ($a) = @_; $written = $a; 1 };
	local *subs::clock_alarm_stop_sound = sub { push @stopped, $_[0]; 1 };
	local *subs::clock_poke = sub { 1 };
	local *subs::clock_send_console = sub { 1 };
	local *subs::clock_device_dismissed = sub { push @dismissed, $_[0]; 1 };
	local *subs::clock_relay = sub { push @relayed, [ @_ ]; 1 };
	local *subs::clock_state = sub { { ok => 1, alarms => $alarms } };
	local *subs::clock_machines = sub { [] };
	local *subs::subprocessor = sub { 1 };
	my $probe = ClockAlarmProbe->new(params => $params);
	Manager::action_22744($probe);
	return $probe->{'answer'};
};

# One ringing alarm beside an armed future one: the bare snooze picks the ringing
# one, applies its own default Snooze length, and never touches the future row.
my $alarms = [
	{
		uuid => 'ring-uuid', ringing => 1, ring_started => $clock_now - 30000,
		snooze_until => 0, snooze => 5, enabled => 1, machines => [ 'machine-a' ],
	},
	{
		uuid => 'future-uuid', ringing => 0, ring_started => 0,
		snooze_until => 0, snooze => 5, enabled => 1,
		hour => 7, minute => 0, days => [], machines => [ 'machine-b' ],
	},
];
my $snoozed = $run_alarm->($alarms, { action => 'snooze' });
ok($snoozed->{'ok'}, 'a bare snooze with a ringing alarm runs');
is($snoozed->{'error'}, '', 'and answers no error');
is($alarms->[0]->{'ringing'}, 0, 'the ringing alarm stops ringing');
is($alarms->[0]->{'snooze_until'}, $clock_now + 5 * 60000, 'and sleeps for its own Snooze length');
ok(!$alarms->[1]->{'snooze_until'}, 'the armed future alarm is never snoozed');
is($alarms->[1]->{'ringing'}, 0, 'and is left exactly as it was');
is_deeply(\@stopped, [ 'ring-uuid' ], 'the sound stop names the ringing alarm');
is_deeply(\@dismissed, [ 'ring-uuid' ], 'the device dismiss names the ringing alarm');
is($relayed[0]->[1], 'ring-uuid', 'the relay names the ringing alarm');
is($written, $alarms, 'the change is written back');

# Two ringing at once: the one whose snooze window is nearest now is chosen.
my $two = [
	{
		uuid => 'ring-far', ringing => 1, ring_started => $clock_now - 1000,
		snooze_until => $clock_now + 600000, snooze => 5, enabled => 1, machines => [ 'machine-a' ],
	},
	{
		uuid => 'ring-near', ringing => 1, ring_started => $clock_now - 2000,
		snooze_until => $clock_now + 120000, snooze => 5, enabled => 1, machines => [ 'machine-a' ],
	},
];
my $picked = $run_alarm->($two, { action => 'snooze' });
ok($picked->{'ok'}, 'a bare snooze with two ringing alarms runs');
is($two->[1]->{'uuid'}, 'ring-near', 'and applies to the nearer ring');
is($two->[1]->{'snooze_until'}, $clock_now + 5 * 60000, 'which is rescheduled');
ok(!$two->[0]->{'snooze_until'} || $two->[0]->{'snooze_until'} == $clock_now + 600000, 'while the farther ring keeps its own snooze');

# Nothing ringing: a clean refusal, and nothing is written.
my $quiet = [ { uuid => 'armed-uuid', ringing => 0, snooze_until => 0, snooze => 5, enabled => 1 } ];
my $refused = $run_alarm->($quiet, { action => 'snooze' });
ok(!$refused->{'ok'}, 'a bare snooze with nothing ringing does not run');
is($refused->{'error'}, 'missing', 'and answers missing cleanly');
ok(!$quiet->[0]->{'snooze_until'}, 'the armed alarm is not snoozed');
is($written, undef, 'nothing is written when nothing is ringing');

# A uuid still works exactly as before, and the bare fallback does not run for it.
my $explicit = [
	{ uuid => 'a-uuid', ringing => 1, ring_started => $clock_now - 1000, snooze_until => 0, snooze => 5, enabled => 1 },
	{ uuid => 'b-uuid', ringing => 1, ring_started => $clock_now - 2000, snooze_until => 0, snooze => 5, enabled => 1 },
];
my $by_uuid = $run_alarm->($explicit, { action => 'snooze', uuid => 'b-uuid' });
ok($by_uuid->{'ok'}, 'an explicit uuid still snoozes');
is($explicit->[1]->{'snooze_until'}, $clock_now + 5 * 60000, 'the named alarm is the one rescheduled');
ok(!$explicit->[0]->{'snooze_until'}, 'the other ringing alarm is left alone');

done_testing();
