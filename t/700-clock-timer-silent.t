# tests-for: lib/JawnOS/Domain/Clock.pm lib/JawnOS/Domain/Clock2.pm lib/JawnOS/Controller/manager_clock.pm
# covers:    A Clock timer can be silent, can fire at an absolute moment, and can
#            arrive as a reminder-style notification. The normalizer keeps those
#            fields plus independent chime/speak, the start route turns an `at`
#            into seconds/ends_at and rejects an impossible one, restore keeps
#            them, and a finished silent or notification timer still sends one
#            quiet notice.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require(root() . '/lib/JawnOS/Controller/manager_clock.pm');

# --- the normalizer keeps silent and kind -------------------------------------
my $timer = subs::clock_normalize_timer({ seconds => 60 });
is($timer->{'silent'}, 0, 'a timer is not silent by default');
is($timer->{'kind'}, 'timer', 'a timer is a timer by default');

$timer = subs::clock_normalize_timer({ seconds => 60, silent => '1', kind => 'notification' });
is($timer->{'silent'}, 1, 'silent "1" is kept as 1');
is($timer->{'kind'}, 'notification', 'a notification kind is kept');

$timer = subs::clock_normalize_timer({ silent => 5, kind => 'bogus' });
is($timer->{'silent'}, 1, 'any truthy silent becomes 1');
is($timer->{'kind'}, 'timer', 'an unknown kind falls back to timer');

$timer = subs::clock_normalize_timer({ silent => 0, kind => 'timer' });
is($timer->{'silent'}, 0, 'an explicit 0 silent stays 0');
is($timer->{'kind'}, 'timer', 'an explicit timer kind stays timer');

# --- chime and speak are independent -----------------------------------------
$timer = subs::clock_normalize_timer({ seconds => 60 });
is($timer->{'chime'}, 1, 'a timer chimes by default');
is($timer->{'speak'}, 1, 'and speaks by default');

$timer = subs::clock_normalize_timer({ seconds => 60, chime => '0' });
is($timer->{'chime'}, 0, 'chime 0 is kept');
is($timer->{'speak'}, 1, 'and leaves speak on');

$timer = subs::clock_normalize_timer({ seconds => 60, speak => '0' });
is($timer->{'chime'}, 1, 'speak 0 leaves chime on');
is($timer->{'speak'}, 0, 'speak 0 is kept');

$timer = subs::clock_normalize_timer({ seconds => 60, silent => 1, chime => 1, speak => 1 });
is($timer->{'chime'}, 0, 'silent zeroes chime even when chime was sent');
is($timer->{'speak'}, 0, 'silent zeroes speak even when speak was sent');

# --- the start route: `at`, `silent` and `kind` ------------------------------
my $NOW = 1_700_000_000_000;   # epoch milliseconds (13 digits)

{
	package ClockTimerTestController;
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

my (@written, @written_notifications, $wrote, $wrote_notifications);

sub run_route {
	my ($params, $timers_in, $notifications_in) = @_;
	@written = ();
	@written_notifications = ();
	$wrote = 0;
	$wrote_notifications = 0;
	my $c = ClockTimerTestController->new(param => { action => 'start', label => 'Tea', %{ $params || {} } });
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
		local *subs::lang = sub { 'Timer' };
		Manager::action_23058($c);
	}
	return ($c->{'rendered'} || {}, \@written, \@written_notifications);
}

my ($state, $out, $notes_out) = run_route({ at => $NOW + 90_000 });
is($state->{'ok'}, 1, 'a future at is accepted');
is(scalar @{$out}, 1, 'one timer is written');
is($out->[0]{'seconds'}, 90, 'seconds is the ceiling of the delta');
is($out->[0]{'ends_at'}, $NOW + 90_000, 'ends_at is the exact at moment');

($state, $out) = run_route({ at => $NOW + 60_000, hours => 2, minutes => 30, seconds => 15 });
is($out->[0]{'seconds'}, 60, 'at overrides hours/minutes/seconds');
is($out->[0]{'ends_at'}, $NOW + 60_000, 'and names the moment');

($state, $out) = run_route({ at => $NOW + 1500 });
is($out->[0]{'seconds'}, 2, 'a fractional second rounds up');

($state, $out) = run_route({ at => $NOW + 999 });
is($state->{'ok'}, 0, 'under one second is refused');
is($state->{'error'}, 'time', 'with the time error');
is(scalar @{$out}, 0, 'and nothing is written');

($state, $out) = run_route({ at => $NOW - 5_000 });
is($state->{'error'}, 'time', 'a past moment is refused');

($state, $out) = run_route({ at => $NOW + 359_999_001 });
is($state->{'error'}, 'time', 'past 359999 seconds is refused');

($state, $out) = run_route({ at => $NOW + 359_999_000 });
is($state->{'ok'}, 1, 'exactly 359999 seconds is allowed');
is($out->[0]{'seconds'}, 359999, 'at the cap');

($state, $out) = run_route({ seconds => 120 });
is($out->[0]{'seconds'}, 120, 'no at still counts hours/minutes/seconds');
is($out->[0]{'ends_at'}, $NOW + 120_000, 'from now');

($state, $out, $notes_out) = run_route({ seconds => 30, silent => '1', kind => 'notification' });
is($notes_out->[0]{'silent'}, 1, 'the start route keeps silent');
is($notes_out->[0]{'kind'}, 'notification', 'and keeps the notification kind');

# --- a twin start reuses the running row ---------------------------------------
# The Guide asked for the same shower reminder twice in one breath and both
# fired; the second start now finds the first row and writes nothing new.
{
	my $existing = subs::clock_normalize_timer({
		uuid => 'already-there', label => 'Tea', seconds => 30, silent => 1,
		kind => 'notification', state => 'running',
		started_at => $NOW, ends_at => $NOW + 30_000, machines => [],
	});
	my ($st, $timers_out, $notes2) = run_route(
		{ seconds => 30, silent => '1', kind => 'notification' }, [], [ $existing ]);
	is($st->{'ok'}, 1, 'a twin notification start still succeeds');
	is(scalar @{$notes2}, 0, '...but writes nothing new: the running row already there is the twin');

	($st, $timers_out, $notes2) = run_route(
		{ seconds => 30, silent => '1', kind => 'notification', label => 'Coffee' },
		[], [ $existing ]);
	is(scalar @{$notes2}, 2, 'a different label still starts its own notification');
}

# --- restore recomputes ends_at but keeps silent and kind --------------------
my $done = subs::clock_normalize_timer({
	uuid => 'restore-me', label => 'Stretch', seconds => 120, state => 'done',
	silent => 1, kind => 'notification',
});
($state, $out, $notes_out) = run_route({ action => 'restore', uuid => 'restore-me' }, [], [ $done ]);
is($state->{'ok'}, 1, 'a finished timer can be restored');
is($notes_out->[0]{'state'}, 'running', 'it is running again');
is($notes_out->[0]{'ends_at'}, $NOW + 120_000, 'ends_at is recomputed from seconds');
is($notes_out->[0]{'silent'}, 1, 'silent survives the restore');
is($notes_out->[0]{'kind'}, 'notification', 'kind survives the restore');

# --- a finished timer's notice ------------------------------------------------
my (@notes, @console, @device, @ui);

sub run_finish {
	my ($timer, %opt) = @_;
	@notes = ();
	@console = ();
	@device = ();
	@ui = ();
	{
		no warnings 'redefine';
		no warnings 'once';
		local *subs::silence_active = sub { $opt{'house_silenced'} ? 1 : 0 };
		local *subs::device_setter = sub { $opt{'device'} || 'computer' };
		local *subs::clock_send_console = sub { push @console, $_[0]; 1 };
		local *subs::clock_device_timer = sub { push @device, $_[0]; 1 };
		local *subs::notification_sender = sub { push @notes, $_[0]; 1 };
		local *subs::lang = sub { 'TIMER' };
		local *subs::ui = sub { push @ui, $_[0]; return 'REMINDER'; };
		subs::clock_timer_finish($timer, $NOW);
	}
}

my $base = {
	uuid => 't1', label => 'Tea', seconds => 60, ends_at => $NOW,
	sound => 'notifications/chime.mp3', volume => 70,
};

run_finish({ %$base, silent => 0, kind => 'timer' });
is(scalar @notes, 1, 'a sounding timer sends one notice');
ok(!$notes[0]{'silent'}, 'and is not silent');
ok(defined $notes[0]{'sound'}, 'it carries its sound');
is($notes[0]{'title'}, 'TIMER', 'the timer title comes from the timer label');
like($notes[0]{'message'}, qr/Tea finished/, 'the message says it finished');
is($notes[0]{'dedupe'}, "clocktimer|t1|$NOW", 'the dedupe uuid is unchanged');

run_finish({ %$base, silent => 1, kind => 'timer' });
is($notes[0]{'silent'}, 1, 'a silent timer still sends the notice, silent');
ok(!defined $notes[0]{'sound'}, 'with no sound');
ok(!defined $notes[0]{'synth'}, 'and no synth');
like($notes[0]{'message'}, qr/Tea finished/, 'the timer still says it finished');

run_finish({ %$base, silent => 1, kind => 'timer' }, device => 'mobile');
is(scalar @device, 0, 'a silent timer never rings the phone alarm channel');
is($notes[0]{'silent'}, 1, 'but its notice still arrives');

run_finish({ %$base, silent => 0, kind => 'timer' }, device => 'mobile');
is(scalar @device, 1, 'a sounding timer uses the phone alarm channel');

run_finish({ %$base, label => 'Stretch', silent => 0, kind => 'notification' });
is($notes[0]{'title'}, 'REMINDER', 'a notification uses the reminder title');
is($notes[0]{'message'}, 'Stretch', 'and the label as its message');
is_deeply(\@ui, ['Reminder'], 'through subs::ui("Reminder")');
is($notes[0]{'dedupe'}, "clocktimer|t1|$NOW", 'with the same dedupe uuid');

# A chime without a voice, and a voice without a chime, are each allowed.
run_finish({ %$base, silent => 0, chime => 0, speak => 1, kind => 'timer' });
is($notes[0]{'chime'}, 0, 'a speak-only timer does not chime');
is($notes[0]{'speak'}, 1, 'but it speaks');
is($notes[0]{'words'}, 'Tea', 'with its label as the spoken words');
ok(!defined $notes[0]{'sound'}, 'and carries no sound');

run_finish({ %$base, silent => 0, chime => 1, speak => 0, kind => 'timer' });
is($notes[0]{'chime'}, 1, 'a chime-only timer chimes');
is($notes[0]{'speak'}, 0, 'but does not speak');
is($notes[0]{'words'}, ' ', 'with whitespace for words');

run_finish({ %$base, silent => 1, chime => 1, speak => 1, kind => 'timer' });
is($notes[0]{'chime'}, 0, 'a silent timer forces chime off');
is($notes[0]{'speak'}, 0, 'and speak off');

done_testing();
