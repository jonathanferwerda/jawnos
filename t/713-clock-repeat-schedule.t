# tests-for: lib/JawnOS/Domain/Clock.pm lib/JawnOS/Domain/Clock2.pm lib/JawnOS/Domain/Clock3.pm lib/JawnOS/Controller/manager_misc.pm lib/JawnOS/Controller/manager_clock.pm
# covers:    A repeating reminder is one rule-driven Clock notification row. The
#            normalizer keeps chime/speak/repeat (and silent zeroes the first
#            two); the repeat route writes exactly one notification with its
#            dates, no appointments and no derived alarm; the tick re-arms the
#            row to the next date and stops at its horizon; and a weekly 19:00
#            recurrence stays 19:00 local across a spring-forward boundary.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

use POSIX ();
use Time::Local;

require(root() . '/lib/JawnOS/Controller/manager_misc.pm');

# Load every domain module whose subs this test replaces before a localised
# scope defines a stub; a module loaded later would overwrite it.
subs::preload($_) for qw(
	rightNow signatorial_designer clock_machines clock_normalize_timer
	clock_notifications_read clock_notifications_write clock_valid_timer_sound
	clock_lock_take clock_lock_drop clock_poke clock_send_console
	clock_alarms_read clock_alarms_write clock_timers_read clock_timers_write
	clock_rings_read clock_rings_write clock_timer_finish clock_timer_targets_me
	clock_tick clock_next_wake clock_write_device_alarm clock_device_dismissed
	clock_alarm_ring clock_alarm_sound clock_alarm_stop_sound
	random_string_creator unformat_name ui format_name schedule_from_text
	calendar_shift
);

my $NOW = 1_700_000_000_000;   # epoch milliseconds (13 digits)
my $D2  = $NOW + 60_000;
my $D3  = $NOW + 120_000;
my $SELF = 'sig-self';

# --- the normalizer keeps chime, speak and repeat ----------------------------
{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::signatorial_designer = sub { $SELF };
	local *subs::clock_valid_timer_sound = sub { $_[0] || 'notifications/chime.mp3' };

	my $n = subs::clock_normalize_timer({ kind => 'notification', seconds => 60 });
	is($n->{'chime'}, 1, 'a notification chimes by default');
	is($n->{'speak'}, 1, 'and speaks by default');
	ok(!exists $n->{'repeat'}, 'a notification without a repeat carries none');

	$n = subs::clock_normalize_timer({
		kind => 'notification', seconds => 60, chime => 0, speak => 1,
		repeat => {
			dates => [ $D2, 'bogus', $NOW, $D2, '1700000120000x', $D3 ],
			until => "$D2",
		},
	});
	is($n->{'chime'}, 0, 'an explicit chime 0 is kept');
	is($n->{'speak'}, 1, 'an explicit speak 1 is kept');
	is_deeply($n->{'repeat'}{'dates'}, [ $NOW, $D2, $D3 ],
		'repeat dates keep only numeric epochs, sorted and deduped');
	is($n->{'repeat'}{'until'}, $D2, 'repeat until is an integer');

	$n = subs::clock_normalize_timer({
		kind => 'notification', seconds => 60, silent => 1, chime => 1, speak => 1,
	});
	is($n->{'silent'}, 1, 'silent is kept');
	is($n->{'chime'}, 0, 'silent zeroes chime');
	is($n->{'speak'}, 0, 'silent zeroes speak');

	my @many = map { $NOW + ($_ * 1000) } 1 .. 1005;
	$n = subs::clock_normalize_timer({ kind => 'notification', repeat => { dates => \@many } });
	is(scalar @{ $n->{'repeat'}{'dates'} }, 1000, 'repeat dates cap at a thousand');
}

# --- the repeat route writes one notification, no appointments, no alarm -----
{
	package ClockRepeatTestController;
	sub new {
		my ($class, %args) = @_;
		return bless { param => $args{'param'} || {}, rendered => undef }, $class;
	}
	sub param {
		my ($self, $key) = @_;
		return $self->{'param'}->{$key};
	}
	sub render {
		my ($self, @args) = @_;
		my %args = @args;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

my (@written, @console, @appts, @alarm_writes, $wrote, $plan, $now_for_route);

sub run_repeat {
	my ($params, %opt) = @_;
	@written = ();
	@console = ();
	@appts = ();
	@alarm_writes = ();
	$wrote = 0;
	$now_for_route = defined $opt{'now'} ? $opt{'now'} : $NOW;
	$plan = defined $opt{'plan'} ? $opt{'plan'} : { dates => [ $D2, $D3 ], until => 0 };
	my $notifs_in = $opt{'notifications'} || [];
	my $c = ClockRepeatTestController->new(param => {
		text => 'Water the plants', schedule => 'every week', %{ $params || {} },
	});
	{
		no warnings 'redefine';
		no warnings 'once';
		local *subs::rightNow = sub { $now_for_route };
		local *subs::schedule_from_text = sub { $plan };
		local *subs::clock_notifications_read = sub { [ @{ $notifs_in } ] };
		local *subs::clock_notifications_write = sub {
			$wrote = 1;
			@written = @{ $_[0] || [] };
			return $_[0];
		};
		local *subs::clock_valid_timer_sound = sub { $_[0] || 'notifications/chime.mp3' };
		local *subs::clock_poke = sub { 1 };
		local *subs::clock_send_console = sub { push @console, $_[0]; return 1 };
		local *subs::random_string_creator = sub { 'new-uuid' };
		local *subs::unformat_name = sub { $_[0] };
		local *subs::ui = sub { $_[0] };
		local *subs::signatorial_designer = sub { $SELF };
		local *subs::clock_machines = sub { $opt{'machines'} || [] };
		local *subs::clock_alarms_read = sub { [] };
		local *subs::clock_alarms_write = sub { push @alarm_writes, 1; return 1 };
		local *Manager::appointment_writer = sub { push @appts, $_[1]; return {} };
		local *Websocket::console_command = sub { return { cmd => $_[0] } };
		Manager::action_58314($c);
	}
	return ($c->{'rendered'} || {});
}

my $state = run_repeat({});
is($state->{'ok'}, 1, 'a repeat reminder is accepted');
is($state->{'app'}, 'reminders', 'the default app is reminders');
is($state->{'count'}, 3, 'the first moment plus the two recurrence dates are counted');
is($state->{'first'}, $NOW, 'the first moment is returned');
is($state->{'until'}, 0, 'no horizon is reported as zero');
is($state->{'id'}, 'new-uuid', 'the new row id is returned');
is($wrote, 1, 'exactly one store write');
is(scalar @written, 1, 'exactly one notification row is written');
my $row = $written[0];
is($row->{'kind'}, 'notification', 'the row is a notification');
is_deeply($row->{'repeat'}{'dates'}, [ $NOW, $D2, $D3 ], 'the repeat dates are the rule');
is($row->{'ends_at'}, $NOW, 'the first fire is the start');
is($row->{'chime'}, 1, 'chime defaults on');
is($row->{'speak'}, 1, 'speak defaults on');
is_deeply($row->{'machines'}, [$SELF], 'a reminder with no machines defaults to this machine');
is(scalar @appts, 0, 'no appointment is written');
is(scalar @alarm_writes, 0, 'no alarm is written');
is(scalar @console, 1, 'one Clock refresh is pushed');

# chime and speak are honored, including speak-only.
($state) = run_repeat({ chime => '0', speak => '1' });
is($written[0]{'chime'}, 0, 'an explicit chime 0 is kept');
is($written[0]{'speak'}, 1, 'and speak stays on');

# silent zeroes both, and the normalizer is what stores that.
($state) = run_repeat({ silent => '1', chime => '1', speak => '1' });
is($written[0]{'silent'}, 1, 'silent is kept');
is($written[0]{'chime'}, 0, 'silent zeroes chime');
is($written[0]{'speak'}, 0, 'silent zeroes speak');

# The cap is the same ten running notifications the timer route enforces.
my @full = map { { uuid => "n$_", kind => 'notification', state => 'running' } } 1 .. 10;
($state) = run_repeat({}, notifications => \@full);
is($state->{'ok'}, 0, 'at ten running notifications the route refuses');
is($state->{'error'}, 'full', 'with the full error');
is($wrote, 0, 'and writes nothing');

# A schedule the parser cannot read is refused, not written.
($state) = run_repeat({}, plan => { ask => 'How often?' });
is($state->{'ok'}, 0, 'an unreadable schedule is refused');
is($state->{'error'}, 'How often?', 'with the parser question');
is($wrote, 0, 'and writes nothing');

# An hour and minute fall back to the next local occurrence when no start is sent.
{
	my $before = $NOW;
	my @lt = localtime(int($before / 1000));
	my $hour = ($lt[2] + 1) % 24;
	($state) = run_repeat({ hour => $hour, minute => 30 }, plan => { dates => [], until => 0 });
	my @got = localtime(int($state->{'first'} / 1000));
	is($got[2], $hour, 'an hour/minute reminder lands on that hour');
	is($got[1], 30, 'and that minute');
	ok($state->{'first'} > $before, 'in the future');
}

# --- the tick re-arms a repeat and stops after until -------------------------
{
	my $rig_now = $NOW;
	my (@fired, @written_notifications, @console2);
	my $wrote_notifications = 0;

	my $notify = subs::clock_normalize_timer({
		uuid => 'rep1', label => 'Water', kind => 'notification',
		machines => ['all'], state => 'running', seconds => 60,
		ends_at => $NOW, repeat => { dates => [ $NOW, $D2, $D3 ], until => $D2 },
	});
	my @notifs = ($notify);

	{
		no warnings 'redefine';
		no warnings 'once';
		local *subs::rightNow = sub { $rig_now };
		local *subs::signatorial_designer = sub { $SELF };
		local *subs::clock_valid_timer_sound = sub { $_[0] || 'notifications/chime.mp3' };
		local *subs::clock_lock_take = sub { 1 };
		local *subs::clock_lock_drop = sub { 1 };
		local *subs::clock_alarms_read = sub { [] };
		local *subs::clock_alarms_write = sub { 1 };
		local *subs::clock_timers_read = sub { [] };
		local *subs::clock_timers_write = sub { 1 };
		local *subs::clock_notifications_read = sub { \@notifs };
		local *subs::clock_notifications_write = sub {
			$wrote_notifications = 1;
			@written_notifications = @{ $_[0] || [] };
			return $_[0];
		};
		local *subs::clock_rings_read = sub { {} };
		local *subs::clock_rings_write = sub { 1 };
		local *subs::clock_write_device_alarm = sub { 1 };
		local *subs::clock_send_console = sub { push @console2, $_[0]; return 1 };
		local *subs::clock_device_dismissed = sub { 1 };
		local *subs::clock_alarm_ring = sub { 1 };
		local *subs::clock_alarm_sound = sub { 1 };
		local *subs::clock_alarm_stop_sound = sub { 1 };
		local *subs::clock_timer_finish = sub { push @fired, { %{ $_[0] } }; return 1 };

		my $wake = subs::clock_tick();
		is($wake, $D2, 'the tick wakes for the next date');
		is($notify->{'state'}, 'running', 'the repeating row stays running');
		is($notify->{'ends_at'}, $D2, 'ends_at moves to the next date');
		is($notify->{'seconds'}, 60, 'seconds is recomputed from the next date');
		is(scalar @fired, 1, 'one occurrence fires');
		is($fired[0]{'ends_at'}, $NOW, 'the fired copy carries the moment that passed');
		is($wrote_notifications, 1, 'the re-armed row is written back');
		is($written_notifications[0]{'ends_at'}, $D2, 'the store holds the next date');

		# The next occurrence is past the horizon, so it finishes.
		$rig_now = $D2;
		@fired = ();
		$wrote_notifications = 0;
		my $wake2 = subs::clock_tick();
		is($wake2, undef, 'after the horizon there is no wake');
		is($notify->{'state'}, 'done', 'the row is done');
		is($fired[0]{'ends_at'}, $D2, 'the last occurrence fired at its own moment');
		is($wrote_notifications, 1, 'the finished row is written back');
	}
}

# --- a weekly 19:00 recurrence stays 19:00 across spring-forward -------------
{
	local $ENV{'TZ'} = 'America/New_York';
	POSIX::tzset();
	# 2026-03-01 19:00 local, the week before the second Sunday in March.
	my $start = POSIX::mktime(0, 0, 19, 1, 2, 126);
	my $start_ms = $start * 1000;
	my $next = subs::calendar_shift($start_ms, 1, 'week');
	my @lt = localtime(int($next / 1000));
	is($lt[2], 19, 'still 19:00 after spring-forward');
	is($lt[1], 0, 'and still on the hour');
	is($lt[3], 8, 'on March 8');
	is($lt[4], 2, 'in March');
}
POSIX::tzset();

done_testing();
