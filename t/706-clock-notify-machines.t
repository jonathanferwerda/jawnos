# tests-for: lib/JawnOS/Domain/Clock.pm lib/JawnOS/Domain/Clock3.pm lib/JawnOS/Domain/Pay2.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_clock.pm
# covers:    A Clock notification is house-shared and machine-targeted like an
#            alarm, while a timer stays on the machine that started it. The
#            normalizer keeps and defaults machines, targets_me answers for one
#            machine, state merges both stores, the tick fires a notification
#            only where it is targeted and writes the house store, the next wake
#            ignores another machine's notification, and the route writes a
#            notification to the house store and a timer to the per-machine one
#            (finding either on stop, delete and restore).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require(root() . '/lib/JawnOS/Controller/manager_clock.pm');

# Load every domain module whose subs this test replaces before a localised
# scope defines a stub; a module loaded later would overwrite it.
subs::preload($_) for qw(
	rightNow signatorial_designer clock_machines clock_device clock_alarm_store_device
	clock_normalize_timer clock_timer_targets_me clock_timers_read clock_timers_write
	clock_notifications_read clock_notifications_write clock_state clock_next_wake
	clock_tick clock_alarms_read clock_alarms_write clock_alarm_acks_read
	clock_nfc_start_apps clock_apps clock_sounds clock_alarm_sounds clock_rings_read
	clock_rings_write clock_write_device_alarm clock_timer_finish clock_send_console
	clock_alarm_ring clock_alarm_sound clock_alarm_stop_sound clock_device_dismissed
	clock_lock_take clock_lock_drop clock_poke clock_valid_timer_sound clock_sound_file
	random_string_creator open_session_uuid lang ui unformat_name db_select
);

my $NOW = 1_700_000_000_000;   # epoch milliseconds (13 digits)
my $SELF = 'sig-self';
my $OTHER = 'sig-other';

# --- the normalizer keeps machines --------------------------------------------
{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::signatorial_designer = sub { $SELF };

	my $n = subs::clock_normalize_timer({ kind => 'notification', machines => 'me' });
	is_deeply($n->{'machines'}, [$SELF], '"me" becomes this machine\'s signatorial');

	$n = subs::clock_normalize_timer({ kind => 'notification', machines => 'all' });
	is_deeply($n->{'machines'}, ['all'], '"all" is kept');

	$n = subs::clock_normalize_timer({ kind => 'notification', machines => "sig-a, sig-b; me, sig-a" });
	is_deeply($n->{'machines'}, ['sig-a', 'sig-b', $SELF], 'a comma/semicolon list is trimmed and deduped');

	$n = subs::clock_normalize_timer({ kind => 'notification', machines => 'bad name!' });
	is_deeply($n->{'machines'}, [$SELF], 'an invalid machine falls back to this machine');

	$n = subs::clock_normalize_timer({ kind => 'notification' });
	is_deeply($n->{'machines'}, [$SELF], 'a notification with no machines defaults to this machine');

	$n = subs::clock_normalize_timer({ kind => 'timer', machines => 'all' });
	is_deeply($n->{'machines'}, [], 'a timer keeps no machines, even when one is sent');

	$n = subs::clock_normalize_timer({ seconds => 60 });
	is_deeply($n->{'machines'}, [], 'a plain timer has no machines');
}

# --- targets_me ----------------------------------------------------------------
{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::signatorial_designer = sub { $SELF };

	ok(subs::clock_timer_targets_me({ kind => 'timer', machines => [$OTHER] }),
		'a plain timer always runs here');
	ok(subs::clock_timer_targets_me({ kind => 'notification', machines => [$SELF] }),
		'a notification naming this machine runs here');
	ok(subs::clock_timer_targets_me({ kind => 'notification', machines => ['all'] }),
		'"all" runs everywhere');
	ok(!subs::clock_timer_targets_me({ kind => 'notification', machines => [$OTHER] }),
		'a notification naming another machine does not run here');
	ok(subs::clock_timer_targets_me({ kind => 'notification', machines => [] }),
		'an empty list is a legacy row and runs everywhere');
	ok(subs::clock_timer_targets_me({ kind => 'notification' }),
		'a missing list is the same legacy row');
}

# --- state merges both stores --------------------------------------------------
{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::rightNow = sub { $NOW };
	local *subs::signatorial_designer = sub { $SELF };
	local *subs::clock_alarms_read = sub { [] };
	local *subs::clock_alarm_acks_read = sub { {} };
	local *subs::clock_nfc_start_apps = sub { {} };
	local *subs::clock_timers_read = sub { [ { uuid => 't1', kind => 'timer', state => 'running' } ] };
	local *subs::clock_notifications_read = sub { [ { uuid => 'n1', kind => 'notification', state => 'running', machines => [$SELF] } ] };
	local *subs::clock_apps = sub { [] };
	local *subs::clock_sounds = sub { [] };
	local *subs::clock_alarm_sounds = sub { [] };
	local *subs::clock_machines = sub { [] };

	my $state = subs::clock_state();
	is_deeply([ map { $_->{'uuid'} } @{ $state->{'timers'} } ], ['t1', 'n1'],
		'state shows a local timer and a house notification together');
	is($state->{'max'}, 10, 'the running cap is still ten');
}

# --- the tick fires only a targeted notification and writes the house store ---
{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::rightNow = sub { $NOW };
	local *subs::signatorial_designer = sub { $SELF };
	local *subs::clock_lock_take = sub { 1 };
	local *subs::clock_lock_drop = sub { 1 };
	local *subs::clock_alarms_read = sub { [] };
	local *subs::clock_rings_read = sub { {} };
	local *subs::clock_alarms_write = sub { 1 };
	local *subs::clock_rings_write = sub { 1 };
	local *subs::clock_write_device_alarm = sub { 1 };
	local *subs::clock_send_console = sub { 1 };
	local *subs::clock_device_dismissed = sub { 1 };
	local *subs::clock_alarm_ring = sub { 1 };
	local *subs::clock_alarm_sound = sub { 1 };
	local *subs::clock_alarm_stop_sound = sub { 1 };

	my $t_local = { uuid => 't-local', kind => 'timer', state => 'running', ends_at => $NOW, machines => [] };
	my @timers_in = ($t_local);
	my (@fired, @timers_written, @notifications_written);
	my ($timers_wrote, $notifications_wrote) = (0, 0);

	local *subs::clock_timers_read = sub { \@timers_in };
	local *subs::clock_timers_write = sub {
		$timers_wrote = 1;
		@timers_written = @{ $_[0] || [] };
		return $_[0];
	};
	local *subs::clock_notifications_read = sub {
		return [
			{ uuid => 'n-self', kind => 'notification', state => 'running', ends_at => $NOW, machines => [$SELF] },
			{ uuid => 'n-all', kind => 'notification', state => 'running', ends_at => $NOW, machines => ['all'] },
			{ uuid => 'n-other', kind => 'notification', state => 'running', ends_at => $NOW, machines => [$OTHER] },
		];
	};
	local *subs::clock_notifications_write = sub {
		$notifications_wrote = 1;
		@notifications_written = @{ $_[0] || [] };
		return $_[0];
	};
	local *subs::clock_timer_finish = sub { push @fired, $_[0]->{'uuid'}; 1 };

	subs::clock_tick();

	is_deeply([ sort @fired ], [ 'n-all', 'n-self', 't-local' ],
		'a local timer and the two notifications targeting this machine fire');
	is($timers_wrote, 1, 'the local timer store is written');
	is_deeply([ map { $_->{'uuid'} } @timers_written ], ['t-local'], 'with the finished local timer');

	my %by = map { $_->{'uuid'} => $_ } @notifications_written;
	is($notifications_wrote, 1, 'the house notification store is written');
	is(scalar @notifications_written, 3, 'every notification is written back');
	is($by{'n-self'}{'state'}, 'done', 'the notification for this machine is done');
	is($by{'n-all'}{'state'}, 'done', 'the "all" notification is done');
	is($by{'n-other'}{'state'}, 'running', 'the other machine\'s notification is untouched here');
}

# --- the next wake ignores another machine's notification --------------------
{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::signatorial_designer = sub { $SELF };
	local *subs::rightNow = sub { $NOW };

	my $wake = subs::clock_next_wake([], [
		{ uuid => 'n-other', kind => 'notification', state => 'running', ends_at => $NOW + 60_000, machines => [$OTHER] },
	], $NOW, {});
	is($wake, undef, 'a notification for another machine does not wake this one');

	$wake = subs::clock_next_wake([], [
		{ uuid => 'n-self', kind => 'notification', state => 'running', ends_at => $NOW + 60_000, machines => [$SELF] },
	], $NOW, {});
	is($wake, $NOW + 60_000, 'a notification for this machine does wake it');

	$wake = subs::clock_next_wake([], [
		{ uuid => 't1', kind => 'timer', state => 'running', ends_at => $NOW + 30_000, machines => [] },
	], $NOW, {});
	is($wake, $NOW + 30_000, 'a local timer still wakes its machine');
}

# --- the route writes each kind to its own store ------------------------------
{
	package ClockRouteTestController;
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

{
	package ClockRouteFakeRow;
	sub hash { return $_[0]->{'row'} || {}; }
}

my (@timers_written, @notifications_written, $timers_wrote, $notifications_wrote, @console, $console_sent);

sub run_route {
	my ($params, $timers_in, $notifs_in, %opt) = @_;
	@timers_written = ();
	@notifications_written = ();
	@console = ();
	$timers_wrote = 0;
	$notifications_wrote = 0;
	$console_sent = 0;
	my $c = ClockRouteTestController->new(param => { action => 'start', label => 'Note', %{ $params || {} } });
	{
		no warnings 'redefine';
		no warnings 'once';
		local *subs::rightNow = sub { $NOW };
		local *subs::guide_resolve_when = sub {
			return $_[0] eq 'in 10 minutes' ? $NOW + 600_000 : $NOW;
		};
		local *subs::clock_lock_take = sub { 1 };
		local *subs::clock_lock_drop = sub { 1 };
		local *subs::clock_poke = sub { 1 };
		local *Websocket::console_command = sub { return { cmd => $_[0] }; };
		local *subs::clock_send_console = sub { $console_sent++; push @console, $_[0]; return 1 };
		local *subs::clock_state = sub { {} };
		local *subs::clock_timers_read = sub { $timers_in || [] };
		local *subs::clock_timers_write = sub {
			$timers_wrote = 1;
			@timers_written = @{ $_[0] || [] };
			return 1;
		};
		local *subs::clock_notifications_read = sub { $notifs_in || [] };
		local *subs::clock_notifications_write = sub {
			$notifications_wrote = 1;
			@notifications_written = @{ $_[0] || [] };
			return 1;
		};
		local *subs::clock_valid_timer_sound = sub { $_[0] || '' };
		local *subs::clock_sound_file = sub { $_[0] || '' };
		local *subs::random_string_creator = sub { 'new-uuid' };
		local *subs::open_session_uuid = sub { '' };
		local *subs::signatorial_designer = sub { $SELF };
		local *subs::clock_machines = sub { $opt{'machines'} || [] };
		local *subs::lang = sub { 'Timer' };
		local *subs::unformat_name = sub { $_[0] };
		local *Manager::remote_machine_by_words = sub {
			return $opt{'by_words'} ? $opt{'by_words'}->($_[0]) : '';
		};
		local *subs::db_select = sub {
			return bless { row => ($opt{'rm_row'} || {}) }, 'ClockRouteFakeRow';
		};
		Manager::action_23058($c);
	}
	return ($c->{'rendered'} || {});
}

# A notification goes to the house store, with the machines it names.
my $state = run_route({ action => 'start', seconds => 60, kind => 'notification', machines => 'all' }, [], []);
is($state->{'ok'}, 1, 'a notification is accepted');
is($notifications_wrote, 1, 'the notification is written to the house store');
is($timers_wrote, 0, 'and not to the per-machine timer store');
is($notifications_written[0]{'kind'}, 'notification', 'the row is a notification');
is_deeply($notifications_written[0]{'machines'}, ['all'], 'and carries "all"');
is($console_sent, 1, 'a notification change pushes a Clock refresh');
is(($console[0] || {})->{'cmd'}, 'jawnosClockRefresh', 'as the Clock refresh command');

# A refused change pushes nothing.
($state) = run_route({ action => 'start', at => $NOW + 999, kind => 'notification' }, [], []);
is($state->{'error'}, 'time', 'an impossible moment is refused');
is($console_sent, 0, 'and pushes no refresh');

# A plain timer stays per-machine and ignores a machines list.
($state) = run_route({ action => 'start', seconds => 60, kind => 'timer', machines => 'all' }, [], []);
is($timers_wrote, 1, 'a timer is written to the per-machine store');
is($notifications_wrote, 0, 'and not to the house store');
is_deeply($timers_written[0]{'machines'}, [], 'a timer keeps no machines');

# A `when` is resolved on the server and wins over an epoch the caller sent.
($state) = run_route(
	{ action => 'start', when => 'in 10 minutes', at => $NOW + 4 * 3600 * 1000, kind => 'notification' },
	[], [],
);
is($state->{'ok'}, 1, 'a when is accepted');
is($notifications_written[0]{'ends_at'}, $NOW + 600_000, 'and resolved on the server');
is($notifications_written[0]{'seconds'}, 600, 'into a countdown from now');

# An unreadable `when` is refused rather than allowed to fall through to minutes.
($state) = run_route(
	{ action => 'start', when => 'not a time', minutes => 10, kind => 'notification' },
	[], [],
);
is($state->{'error'}, 'time', 'an unreadable when is refused');

# A notification with no machines defaults to this machine.
($state) = run_route({ action => 'start', seconds => 60, kind => 'notification' }, [], []);
is_deeply($notifications_written[0]{'machines'}, [$SELF], 'a notification defaults to this machine');

# A name resolves through the clock's machine list (label, case, article).
($state) = run_route(
	{ action => 'start', seconds => 60, kind => 'notification', machines => 'the PHONE' },
	[], [],
	machines => [ { value => 'sig-phone', label => 'Phone', me => 0 } ],
);
is_deeply($notifications_written[0]{'machines'}, ['sig-phone'], 'a machine label resolves to its signatorial');

# Any other name falls through to the peer resolver and its roster row.
($state) = run_route(
	{ action => 'start', seconds => 60, kind => 'notification', machines => 'attic' },
	[], [],
	by_words => sub { return 'u-attic' },
	rm_row => { signatorial => 'sig-attic' },
);
is_deeply($notifications_written[0]{'machines'}, ['sig-attic'], 'the peer resolver names the machine too');

# Stop finds a notification in the house store.
($state) = run_route(
	{ action => 'stop', uuid => 'n-stop' },
	[],
	[ { uuid => 'n-stop', kind => 'notification', state => 'running', machines => [$SELF], seconds => 60 } ],
);
is($state->{'ok'}, 1, 'a notification can be stopped');
is($notifications_wrote, 1, 'the stop writes the house store');
is($notifications_written[0]{'state'}, 'cancelled', 'the notification is cancelled');
is($timers_wrote, 0, 'and the timer store is not touched');

# Delete finds a timer in the per-machine store.
($state) = run_route(
	{ action => 'delete', uuid => 't-del' },
	[ { uuid => 't-del', kind => 'timer', state => 'running', machines => [], seconds => 60 } ],
	[],
);
is($state->{'ok'}, 1, 'a timer can be deleted');
is($timers_wrote, 1, 'the delete writes the per-machine store');
is(scalar @timers_written, 0, 'and the timer is gone');
is($notifications_wrote, 0, 'the house store is not touched');

# Restore finds a notification in the house store.
($state) = run_route(
	{ action => 'restore', uuid => 'n-restore' },
	[],
	[ { uuid => 'n-restore', kind => 'notification', state => 'done', machines => [$SELF], seconds => 120 } ],
);
is($state->{'ok'}, 1, 'a finished notification can be restored');
is($notifications_wrote, 1, 'restore writes the house store');
is($notifications_written[0]{'state'}, 'running', 'it is running again');
is($notifications_written[0]{'ends_at'}, $NOW + 120_000, 'from its own length');
is($timers_wrote, 0, 'the timer store is not touched');

# Restore finds a timer in the per-machine store.
($state) = run_route(
	{ action => 'restore', uuid => 't-restore' },
	[ { uuid => 't-restore', kind => 'timer', state => 'done', machines => [], seconds => 30 } ],
	[],
);
is($state->{'ok'}, 1, 'a finished timer can be restored');
is($timers_wrote, 1, 'restore writes the per-machine store');
is($timers_written[0]{'state'}, 'running', 'it is running again');
is($notifications_wrote, 0, 'the house store is not touched');

done_testing();
