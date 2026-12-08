# tests-for: lib/JawnOS/Domain/Clock.pm lib/JawnOS/Domain/Clock2.pm lib/JawnOS/Controller/manager_clock.pm
# covers:    A Clock notification with an app stores the app but does not start
#            the appointment when the timer is created; the start happens when
#            the notice fires, with a deterministic uuid and the fire moment as
#            its timestamp. A regular timer still starts the app at creation and
#            stops it when it finishes, and restoring a notification does not
#            start the app early.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require(root() . '/lib/JawnOS/Controller/manager_clock.pm');

# Load every domain module whose subs this test replaces. A module loaded from
# inside the localised scope defines its real sub and would overwrite the stub,
# so the preload has to happen first (Loader::preload exists for just this).
subs::preload($_) for qw(
	rightNow clock_lock_take clock_timers_read clock_timers_write clock_lock_drop
	clock_poke clock_state clock_valid_timer_sound clock_sound_file
	random_string_creator open_session_uuid lang ui
	clock_normalize_timer clock_timer_finish clock_send_console clock_device_timer
	notification_sender silence_active device_setter
);

my $NOW = 1_700_000_000_000;   # epoch milliseconds (13 digits)

# --- the start route ----------------------------------------------------------
{
	package ClockNotifyTestController;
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

my (@written, @written_notifications, $wrote, $wrote_notifications, @appts, $open_uuid);

sub run_route {
	my ($params, $timers_in, $notifications_in) = @_;
	@written = ();
	@written_notifications = ();
	@appts = ();
	$wrote = 0;
	$wrote_notifications = 0;
	$open_uuid = '';
	my $c = ClockNotifyTestController->new(param => { action => 'start', label => 'Tea', %{ $params || {} } });
	{
		no warnings 'redefine';
		no warnings 'once';
		local *subs::rightNow = sub { $NOW };
		local *subs::clock_lock_take = sub { 1 };
		local *subs::clock_timers_read = sub { $timers_in || [] };
		local *subs::clock_timers_write = sub { $wrote = 1; @written = @{ $_[0] || [] }; 1 };
		local *subs::clock_notifications_read = sub { $notifications_in || [] };
		local *subs::clock_notifications_write = sub { $wrote_notifications = 1; @written_notifications = @{ $_[0] || [] }; 1 };
		local *subs::clock_lock_drop = sub { 1 };
		local *subs::clock_poke = sub { 1 };
		local *subs::clock_state = sub { {} };
		local *subs::clock_valid_timer_sound = sub { $_[0] || '' };
		local *subs::random_string_creator = sub { 'notif-uuid' };
		local *subs::open_session_uuid = sub { $open_uuid };
		local *subs::lang = sub { 'Timer' };
		local *Manager::appointment_writer = sub {
			my ($c_arg, $write) = @_;
			push @appts, { %{ $write || {} } };
			return { uuid => 'generated-uuid' };
		};
		Manager::action_23058($c);
	}
	return ($c->{'rendered'} || {}, \@written, \@written_notifications);
}

# A notification stores its app but leaves appt_uuid empty and starts nothing.
my ($state, $out, $notes_out) = run_route({ seconds => 60, app => 'notes', kind => 'notification' });
is($state->{'ok'}, 1, 'a notification timer is accepted');
is(scalar @{$notes_out}, 1, 'one timer is written');
is($notes_out->[0]{'kind'}, 'notification', 'it is kept as a notification');
is($notes_out->[0]{'app'}, 'notes', 'the linked app is stored on the row');
is($notes_out->[0]{'appt_uuid'}, '', 'and no appointment is started at creation');
is(scalar @appts, 0, 'no start is written for a notification');

# A regular timer still starts its app at creation.
($state, $out, $notes_out) = run_route({ seconds => 60, app => 'notes' });
is($out->[0]{'kind'}, 'timer', 'a plain timer stays a timer');
is(scalar @appts, 1, 'a regular timer starts its app at creation');
is($appts[0]{'type'}, 'start', 'as a start row');
is($appts[0]{'app'}, 'notes', 'for the linked app');
is($out->[0]{'appt_uuid'}, 'generated-uuid', 'and keeps the started uuid');

# Restoring a notification does not start the app early.
my $done = subs::clock_normalize_timer({
	uuid => 'restore-notify', label => 'Stretch', seconds => 120, state => 'done',
	app => 'notes', kind => 'notification',
});
($state, $out, $notes_out) = run_route({ action => 'restore', uuid => 'restore-notify' }, [], [ $done ]);
is($state->{'ok'}, 1, 'a finished notification can be restored');
is($notes_out->[0]{'state'}, 'running', 'it is running again');
is($notes_out->[0]{'app'}, 'notes', 'the app survives the restore');
is($notes_out->[0]{'appt_uuid'}, '', 'and restore starts no appointment');
is(scalar @appts, 0, 'no start is written on restore');

# --- firing a notification ----------------------------------------------------
my (@notes, @console, @device, @ui, @finish_appts, $open_at_finish);

sub run_finish {
	my ($timer, %opt) = @_;
	@notes = ();
	@console = ();
	@device = ();
	@ui = ();
	@finish_appts = ();
	$open_at_finish = $opt{'open'} || '';
	{
		no warnings 'redefine';
		no warnings 'once';
		local *subs::silence_active = sub { $opt{'house_silenced'} ? 1 : 0 };
		local *subs::device_setter = sub { $opt{'device'} || 'computer' };
		local *subs::clock_send_console = sub { push @console, $_[0]; 1 };
		local *subs::clock_device_timer = sub { push @device, $_[0]; 1 };
		local *subs::clock_valid_timer_sound = sub { $_[0] || '' };
		local *subs::notification_sender = sub { push @notes, $_[0]; 1 };
		local *subs::open_session_uuid = sub { $open_at_finish };
		local *subs::lang = sub { 'TIMER' };
		local *subs::ui = sub { push @ui, $_[0]; return 'REMINDER'; };
		local *Manager::appointment_writer = sub {
			my ($c_arg, $write) = @_;
			push @finish_appts, { %{ $write || {} } };
			return { uuid => $write->{'uuid'} };
		};
		subs::clock_timer_finish($timer, $NOW);
	}
}

my $base = {
	uuid => 'n1', label => 'Call Mom', seconds => 60, ends_at => $NOW,
	sound => 'notifications/chime.mp3', volume => 70,
};

# A notification with an app starts it at the fire, once, with a stable uuid.
run_finish({ %$base, app => 'contacts', kind => 'notification', silent => 1 });
is(scalar @finish_appts, 1, 'a notification starts its app when it fires');
is($finish_appts[0]{'type'}, 'start', 'as a start row');
is($finish_appts[0]{'app'}, 'contacts', 'for the linked app');
is($finish_appts[0]{'uuid'}, 'clocknotify' . 'n1' . int($NOW / 60000),
	'the uuid is derived from the timer and the end minute');
is($finish_appts[0]{'timestamp'}, $NOW, 'the timestamp is the fire moment');
is($finish_appts[0]{'server_time'}, $NOW, 'and the server time is now');
is(scalar @notes, 1, 'the notification still arrives');
is($notes[0]{'title'}, 'REMINDER', 'as a reminder notice');

# A session already open is left alone.
run_finish({ %$base, app => 'contacts', kind => 'notification' }, open => 'already-open');
is(scalar @finish_appts, 0, 'an app already in session is not started again');

# A regular timer stops the appointment it started, and starts nothing new.
run_finish({ %$base, app => 'contacts', kind => 'timer', appt_uuid => 'started-uuid' });
is(scalar @finish_appts, 1, 'a regular timer writes one appointment row at finish');
is($finish_appts[0]{'type'}, 'stop', 'and it is the stop of the appointment it started');
is($finish_appts[0]{'uuid'}, 'started-uuid', 'named by its appt_uuid');

# A notification without an app starts nothing.
run_finish({ %$base, kind => 'notification' });
is(scalar @finish_appts, 0, 'a notification with no app starts nothing');

done_testing();
