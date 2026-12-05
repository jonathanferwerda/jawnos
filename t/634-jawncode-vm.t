# tests-for: lib/JawnOS/Domain/CapabilityLang.pm lib/JawnOS/Domain/JawncodeVm.pm lib/JawnOS/Domain/Loader.pm
# covers:    The closed term VM for conditions and schedules: `when`/`every`
#            compile to declarative IR; fixed-clock condition truth; every-day,
#            every-weekday, interval and one-off next instants; a due plan in
#            newest/most-specific order; malformed conditions and schedules are
#            refused at compile time.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib";
use Test::More;
use Time::Local qw(timegm);

require JawnOS::Domain::Loader;

# Monday 2026-12-07 09:30:00 UTC.
my $MON = timegm(0, 30, 9, 7, 11, 126) * 1000;
my $TUE = timegm(0, 30, 9, 8, 11, 126) * 1000;
my $FRI = timegm(0, 30, 9, 11, 11, 126) * 1000;
my $NEXT_MON = timegm(0, 0, 9, 14, 11, 126) * 1000;

my $ctx = {
	now      => $MON,
	weekday  => 1,
	minute   => 9 * 60 + 30,
	place    => 'home',
	app_state => { 'music/enabled' => 1, 'work/standup' => 'off' },
};

my $src = <<'LANG';
(define-capability (morning-light)
  (words "morning light")
  (surfaces :voice)
  (when (time "08:00" "10:00")
        (days :mon :tue :wed :thu :fri)
        (place :home))
  (every (day "09:00"))
  (does (say "Good morning.")))

(define-capability (weekday-standup)
  (words "standup")
  (surfaces :guide)
  (when (date "2026-12-07") (setting "music" "enabled" :on))
  (every (weekday "10:00"))
  (does (say "Stand up.")))

(define-capability (one-off)
  (words "one off")
  (surfaces :guide)
  (when (place :home) (days :mon))
  (every (at "2026-12-07T09:20:00Z"))
  (does (say "Once.")))

(define-capability (bare-daily)
  (words "bare daily")
  (surfaces :guide)
  (every (day "09:00"))
  (does (say "Bare.")))

(define-capability (weekday-only)
  (words "weekday only")
  (surfaces :guide)
  (every (weekday "10:00"))
  (does (say "Weekday.")))

(define-capability (interval-tick)
  (words "interval tick")
  (surfaces :guide)
  (every (hours 2))
  (does (say "Tick.")))

(define-capability (plain)
  (words "plain")
  (surfaces :voice)
  (does (say "Plain.")))

(program evening
  (when (place :home))
  (every (at "2026-12-07T21:00:00Z"))
  (call "morning-light"))
LANG

my $compiled = subs::capability_lang_compile($src);
ok($compiled->{ok}, 'the source with conditions and schedules compiles')
	or diag explain $compiled->{errors};
my %by = map { $_->{name} => $_ } @{ $compiled->{capabilities} };

# ---- the clauses compile to declarative IR ----------------------------------
my $morning = $by{morning_light};
is_deeply($morning->{when}, { all => [
	{ kind => 'time', from => 480, to => 600 },
	{ kind => 'days', days => [1, 2, 3, 4, 5] },
	{ kind => 'place', place => 'home' },
] }, 'when compiles to a small predicate list');
is_deeply($morning->{schedule}, { kind => 'daily', at => 540 }, 'every day compiles to a daily hash');
is_deeply($by{weekday_standup}{schedule}, { kind => 'weekday', at => 600 }, 'every weekday is a weekday hash');
is_deeply($by{one_off}{schedule}, { kind => 'once', at => timegm(0, 20, 9, 7, 11, 126) * 1000 },
	'a one-off instant compiles to epoch milliseconds');
is_deeply($by{interval_tick}{schedule}, { kind => 'interval', ms => 2 * 3600000 },
	'an interval compiles to milliseconds');
is_deeply($by{weekday_standup}{when}{all}[1],
	{ kind => 'setting', app => 'music', setting => 'enabled', on => 1 },
	'a named app setting compiles to on/off data');
ok(!exists $by{plain}{when} && !exists $by{plain}{schedule},
	'a capability without the clauses keeps the old IR shape');

my $program = $compiled->{programs}[0];
is_deeply($program->{when}, { all => [ { kind => 'place', place => 'home' } ] },
	'a program carries when');
is_deeply($program->{schedule}, { kind => 'once', at => timegm(0, 0, 21, 7, 11, 126) * 1000 },
	'a program carries a schedule');

# ---- conditions -------------------------------------------------------------
ok(subs::jawncode_vm_condition_ok($morning->{when}, $ctx), 'the morning window is true at 09:30 on Monday at home');
ok(!subs::jawncode_vm_condition_ok($morning->{when}, { %$ctx, place => 'away' }),
	'a place mismatch is false');
ok(!subs::jawncode_vm_condition_ok($morning->{when}, { %$ctx, minute => 10 * 60 + 30 }),
	'a time outside the half-open window is false');
ok(!subs::jawncode_vm_condition_ok($morning->{when}, { %$ctx, weekday => 0 }),
	'a Sunday is false for a weekday set');
ok(subs::jawncode_vm_condition_ok(undef, $ctx), 'an absent condition is unconditional');

my $overnight = subs::capability_lang_compile(
	'(define-capability (night) (words "night") (surfaces :guide)'
	. ' (when (time "22:00" "06:00")) (does (say "Night.")))');
ok($overnight->{ok}, 'an overnight window compiles') or diag explain $overnight->{errors};
my $night = $overnight->{capabilities}[0]{when};
ok(subs::jawncode_vm_condition_ok($night, { now => $MON, minute => 23 * 60 }), 'an overnight window wraps after midnight');
ok(subs::jawncode_vm_condition_ok($night, { now => $MON, minute => 5 * 60 }), 'an overnight window wraps before morning');
ok(!subs::jawncode_vm_condition_ok($night, { now => $MON, minute => 12 * 60 }), 'an overnight window is false at noon');

my $date = $by{weekday_standup}{when}{all}[0];
ok(subs::jawncode_vm_condition_ok({ all => [$date] }, $ctx), 'the date condition matches the fixed day');
ok(!subs::jawncode_vm_condition_ok({ all => [$date] }, { %$ctx, date => '2026-12-08' }),
	'the date condition does not match another day');

my $on = $by{weekday_standup}{when}{all}[1];
ok(subs::jawncode_vm_condition_ok({ all => [$on] }, $ctx), 'a setting that is on matches :on');
ok(!subs::jawncode_vm_condition_ok({ all => [$on] }, { %$ctx, app_state => { 'music/enabled' => 0 } }),
	'a setting that is off does not match :on');
ok(!subs::jawncode_vm_condition_ok({ all => [$on] }, { %$ctx, app_state => {} }),
	'a missing setting is false');
ok(subs::jawncode_vm_condition_ok({ all => [{ kind => 'setting', app => 'work', setting => 'standup', on => 0 }] }, $ctx),
	'a setting that is off matches :off');

# ---- next instants ----------------------------------------------------------
is(subs::jawncode_vm_schedule_next({ kind => 'daily', at => 540 }, $MON),
	timegm(0, 0, 9, 8, 11, 126) * 1000, 'a daily time already passed rolls to tomorrow');
is(subs::jawncode_vm_schedule_next({ kind => 'daily', at => 600 }, $MON),
	timegm(0, 0, 10, 7, 11, 126) * 1000, 'a daily time still ahead is today');
is(subs::jawncode_vm_schedule_next({ kind => 'weekday', at => 600 }, $MON),
	timegm(0, 0, 10, 7, 11, 126) * 1000, 'a weekday time still ahead is today');
is(subs::jawncode_vm_schedule_next({ kind => 'weekday', at => 540 }, $MON),
	timegm(0, 0, 9, 8, 11, 126) * 1000, 'a weekday time passed rolls to the next weekday');
is(subs::jawncode_vm_schedule_next({ kind => 'weekday', at => 540 }, $FRI), $NEXT_MON,
	'a Friday-after-time weekday rolls over the weekend to Monday');
is(subs::jawncode_vm_schedule_next({ kind => 'interval', ms => 1800000 }, $MON),
	timegm(0, 0, 10, 7, 11, 126) * 1000, 'an interval advances from an exact boundary');
is(subs::jawncode_vm_schedule_next({ kind => 'interval', ms => 1800000 }, $MON + 1),
	timegm(0, 0, 10, 7, 11, 126) * 1000, 'an interval is strictly after now');
is(subs::jawncode_vm_schedule_next({ kind => 'once', at => $TUE }, $MON), $TUE, 'a future one-off returns its instant');
is(subs::jawncode_vm_schedule_next({ kind => 'once', at => $MON - 1 }, $MON), undef, 'a past one-off is complete');
is(subs::jawncode_vm_schedule_next({ kind => 'bogus' }, $MON), undef, 'an unknown schedule is undef');

# ---- due and the plan -------------------------------------------------------
my $due_ctx = { %$ctx };
ok(subs::jawncode_vm_due($morning, $due_ctx), 'a daily capability is due after its time');
ok(!subs::jawncode_vm_due($morning, { %$ctx, now => timegm(0, 0, 8, 7, 11, 126) * 1000, minute => 8 * 60 }),
	'a daily capability is not due before its time');
ok(subs::jawncode_vm_due($by{weekday_only}, { %$ctx, now => timegm(0, 30, 10, 7, 11, 126) * 1000, minute => 10 * 60 + 30 }),
	'a weekday schedule is due on Monday');
ok(!subs::jawncode_vm_due($by{weekday_only}, { %$ctx, now => timegm(0, 30, 10, 6, 11, 126) * 1000, minute => 10 * 60 + 30, weekday => 0, date => '2026-12-06' }),
	'a weekday schedule is not due on Sunday');
ok(!subs::jawncode_vm_due($morning, { %$ctx, last_run => timegm(0, 5, 9, 7, 11, 126) * 1000 }),
	'a capability already run at this occurrence is not due');
ok(!subs::jawncode_vm_due($morning, { %$ctx, place => 'away' }), 'a false condition is not due');
ok(!subs::jawncode_vm_due($by{plain}, $due_ctx), 'a capability without a schedule is not due');
ok(!subs::jawncode_vm_due($by{one_off}, { %$ctx, now => timegm(0, 30, 9, 6, 11, 126) * 1000 }),
	'a one-off is not due before its instant');

is_deeply(
	subs::jawncode_vm_plan([ $morning, $by{one_off}, $by{bare_daily}, $by{interval_tick}, $by{plain} ], $due_ctx),
	[qw(one_off morning_light bare_daily interval_tick)],
	'the plan lists due names newest first, then most-specific first',
);
is_deeply(subs::jawncode_vm_plan([ $morning ], { %$ctx, place => 'away' }), [],
	'a false condition keeps the capability out of the plan');

# ---- malformed clauses are refused at compile time --------------------------
sub compile_clause {
	my ($clause) = @_;
	return subs::capability_lang_compile(
		"(define-capability (xx) (words \"xx\") (surfaces :guide) $clause (does (say \"xx\")))");
}
my @cases = (
	[ '(when)', 'empty_when' ],
	[ '(when (time "25:00" "10:00"))', 'bad_time' ],
	[ '(when (time "09:00" "09:00"))', 'empty_time_window' ],
	[ '(when (bogus))', 'unknown_condition:bogus' ],
	[ '(when (days :funday))', 'bad_weekday' ],
	[ '(when (place :work))', 'bad_place' ],
	[ '(when (date "2026-02-30"))', 'bad_date' ],
	[ '(when (setting "a" "b" :maybe))', 'bad_setting_state' ],
	[ '(every)', 'every_needs_schedule' ],
	[ '(every (fortnight 2))', 'unknown_schedule:fortnight' ],
	[ '(every (minutes 0))', 'bad_interval' ],
	[ '(every (day "24:00"))', 'bad_time' ],
	[ '(every (at "2026-02-30T09:00:00Z"))', 'bad_instant' ],
);
foreach my $case (@cases) {
	my ($clause, $want) = @$case;
	my $r = compile_clause($clause);
	ok(!$r->{ok}, "$clause is refused");
	ok(scalar(grep { $_ eq $want } @{ $r->{errors} || [] }), "$clause names $want")
		or diag explain $r->{errors};
}

my $bad_program = subs::capability_lang_compile(
	'(define-capability (aa) (words "aa") (does (say "aa")))'
	. ' (program pp (when (bogus)) (call "aa"))');
ok(!$bad_program->{ok}, 'a program with an unknown condition is refused');
ok(scalar(grep { /^unknown_condition:bogus$/ } @{ $bad_program->{errors} }),
	'the program refusal names the condition');

# ---- the validator re-checks a hand-built record ----------------------------
my %bad_ir = (%$morning, when => { all => [ { kind => 'bogus' } ] });
my $v = subs::capability_lang_validate(\%bad_ir);
ok(!$v->{ok}, 'the validator refuses a hand-built unknown condition');
ok(scalar(grep { /^bad_when$/ } @{ $v->{errors} }), 'the validator names bad_when');
my %bad_sched = (%$morning, schedule => { kind => 'interval', ms => 0 });
my $v2 = subs::capability_lang_validate(\%bad_sched);
ok(!$v2->{ok} && scalar(grep { /^bad_schedule$/ } @{ $v2->{errors} }),
	'the validator refuses a hand-built bad schedule');

# ---- loader registration ----------------------------------------------------
ok(subs::provides('jawncode_vm_condition_ok'), 'the condition function is registered');
ok(subs::provides('jawncode_vm_schedule_next'), 'the schedule function is registered');
ok(subs::provides('jawncode_vm_due'), 'the due function is registered');
ok(subs::provides('jawncode_vm_plan'), 'the plan function is registered');

done_testing();
