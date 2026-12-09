# tests-for: lib/JawnOS/Domain/TheJawnMood.pm lib/JawnOS/Domain/HealthInitiative.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Loader.pm
# covers:    The persona's feeds and its one unprompted line. Part A pins the
#            hour bias the mood reads apply (each band, the clamps, and that a
#            read with no hour is unchanged). Part B asserts the voice greeting
#            turn feeds the greeting event. Part C pins the persona initiative:
#            off by default, one agenda line a day when its switch is on, and
#            every existing gate still holds. Settings, the clock, the padlock
#            and the speaker are stubbed, so no database and no live speaker.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP ();
use POSIX ();
use Time::Local qw(timegm);
use JawnOSTest;

my $root = root();

# ================================================== A. time-of-day mood bias

require "$root/lib/JawnOS/Domain/TheJawnMood.pm";

my $tolerance = 1e-9;

sub near {
	my ($got, $want, $label) = @_;
	ok(defined $got && abs($got - $want) < $tolerance,
		$label . ' (' . (defined $got ? $got : 'undef') . ')');
}

sub state {
	my ($valence, $arousal, $updated) = @_;
	return { valence => $valence, arousal => $arousal, updated => $updated };
}

my $bias = sub { subs::the_jawn_mood_hour_bias(state(0, 0.30, 1000), $_[0]) };

# Breakfast, 06..09: a lift.
for my $hour (6, 9) {
	my $b = $bias->($hour);
	near($b->{'valence'}, 0.02, "hour $hour lifts valence");
	near($b->{'arousal'}, 0.34, "hour $hour lifts arousal");
	is($b->{'updated'}, 1000, "hour $hour keeps the stamp");
}

# The neutral middle, 10..16: no change.
for my $hour (10, 16) {
	my $b = $bias->($hour);
	near($b->{'valence'}, 0, "hour $hour leaves valence alone");
	near($b->{'arousal'}, 0.30, "hour $hour leaves arousal alone");
}

# Evening, 17..21: a little warmer, a little lower.
for my $hour (17, 21) {
	my $b = $bias->($hour);
	near($b->{'valence'}, 0.01, "hour $hour lifts valence a touch");
	near($b->{'arousal'}, 0.28, "hour $hour lowers arousal a touch");
}

# Night, 22..05: quieter and dimmer.
for my $hour (22, 23, 0, 5) {
	my $b = $bias->($hour);
	near($b->{'valence'}, -0.03, "hour $hour dims valence");
	near($b->{'arousal'}, 0.24, "hour $hour lowers arousal");
}

# An hour outside the day is folded back into it.
near($bias->(25)->{'valence'}, -0.03, 'hour 25 folds to 1 (night)');
near($bias->(30)->{'valence'}, 0.02, 'hour 30 folds to 6 (breakfast)');

# Clamp first and after.
my $hot = subs::the_jawn_mood_hour_bias(state(1, 1, 1000), 6);
is($hot->{'valence'}, 1, 'the bias clamps a valence already at 1');
is($hot->{'arousal'}, 1, 'the bias clamps an arousal already at 1');
my $cold = subs::the_jawn_mood_hour_bias(state(-1, 0, 1000), 22);
is($cold->{'valence'}, -1, 'the bias clamps a valence already at -1');
is($cold->{'arousal'}, 0, 'the bias clamps an arousal already at 0');

# The read applies the bias only when an hour is supplied.
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return JSON::PP::encode_json(state(0.5, 0.7, 1000)) };

	my $plain = subs::the_jawn_mood_read(1000);
	near($plain->{'valence'}, 0.5, 'a read with no hour keeps the valence');
	near($plain->{'arousal'}, 0.7, 'a read with no hour keeps the arousal');

	my $noon = subs::the_jawn_mood_read(1000, 12);
	near($noon->{'valence'}, 0.5, 'the neutral middle leaves a read alone');
	near($noon->{'arousal'}, 0.7, 'the neutral middle leaves arousal alone');

	my $night = subs::the_jawn_mood_read(1000, 3);
	near($night->{'valence'}, 0.47, 'a night read is dimmer');
	near($night->{'arousal'}, 0.64, 'a night read is quieter');
	is($night->{'updated'}, 1000, 'a biased read keeps the stamp');
}

# ================================================== B. the greeting feed

my $ai_src = read_file("$root/lib/JawnOS/Domain/Ai.pm");
my ($brain_body) = $ai_src =~ /sub _voice_brain_turn\s*\{(.*?)^\}/ms;
ok(defined $brain_body, '_voice_brain_turn was found');
like($brain_body,
	qr/if \(&subs::_voice_health_greeting\(\$text\) && !&subs::_voice_health_interest\(\$text\)\) \{.*?eval \{ &subs::the_jawn_mood_event\('greeting'\) \};/s,
	'a greeting-only turn feeds the greeting event');

# ================================================== the loader

unless (defined &subs::provides) { require JawnOS::Domain::Loader }
ok(subs::provides('the_jawn_mood_hour_bias'), 'the hour bias is registered');
ok(subs::provides('health_initiative_speak_tick'), 'the tick is registered');
ok(subs::provides('health_initiative_budget'), 'the learned budget read is registered');
ok(subs::provides('health_initiative_ack'), 'the learned budget ack is registered');
ok(subs::provides('_initiative_budget_normalize'), 'the budget normalizer is registered');
ok(subs::provides('_initiative_spoken_count'), 'the day count is registered');
ok(subs::provides('_initiative_agenda_line'), 'the agenda picker is registered');

# ================================================== C. the persona initiative

require "$root/lib/JawnOS/Domain/HealthInitiative.pm";

my $LOCK_DIR = tempdir(CLEANUP => 1);

# 2026-12-08 at 10:00, 08:00, 21:00 and 03:00 UTC. The house clock is stubbed to
# UTC below, so these are the hours the tick sees.
my $NOW_TEN        = timegm(0, 0, 10, 8, 11, 126) * 1000;
my $NOW_EIGHT      = timegm(0, 0, 8, 8, 11, 126) * 1000;
my $NOW_TWENTY_ONE = timegm(0, 0, 21, 8, 11, 126) * 1000;
my $NOW_THREE      = timegm(0, 0, 3, 8, 11, 126) * 1000;
my $DAY = '2026-12-08';

my @AGENDA = (
	'Have you had some water?',
	'A short walk would do you good.',
	'Call someone you miss.',
);

my %SETTINGS;
my @WRITES;
my @HINT_CALLS;
my @SAID;
my $HINT = {};

sub settings_key {
	my ($app, $setting, $device) = @_;
	return join("\x1f", $app, $setting, $device);
}

sub set_setting {
	my ($app, $setting, $device, $value) = @_;
	$SETTINGS{ settings_key($app, $setting, $device) } = $value;
	return;
}

sub reset_world {
	%SETTINGS   = ();
	@WRITES     = ();
	@HINT_CALLS = ();
	@SAID       = ();
	$HINT       = {};
	return;
}

sub house_utc {
	my $had = exists $ENV{'TZ'};
	my $old = $ENV{'TZ'};
	$ENV{'TZ'} = 'UTC';
	POSIX::tzset();
	return sub {
		if ($had) { $ENV{'TZ'} = $old } else { delete $ENV{'TZ'} }
		POSIX::tzset();
	};
}

{
	no warnings 'redefine';
	local *subs::rightNow = sub { $NOW_TEN };
	local *subs::runtime_dir = sub { $LOCK_DIR };
	local *subs::_hint_claim_settle = sub { };
	local *subs::machine_name = sub { 'TestMachine' };
	local *subs::day_key = sub {
		return POSIX::strftime('%Y-%m-%d', localtime(int($_[0] / 1000)));
	};
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_adopt = sub { return house_utc(); };
	local *subs::device_setter = sub { 'server' };
	local *subs::sound_muted_for = sub { 0 };
	local *subs::health_initiative_speaks_here = sub { 1 };
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		return $SETTINGS{ settings_key($opts->{'app'}, $opts->{'setting'}, $device) };
	};
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		push @WRITES, { %{$opts}, device => $device };
		$SETTINGS{ settings_key($opts->{'app'}, $opts->{'setting'}, $device) } = $opts->{'value'};
		return {};
	};
	local *subs::health_initiative_hint = sub {
		my ($opts) = @_;
		push @HINT_CALLS, $opts;
		return $HINT;
	};
	local *subs::say_it = sub {
		my ($text) = @_;
		push @SAID, $text;
		return;
	};
	my $LOCKED = 0;
	local *Manager::padlock_global_locked = sub { $LOCKED };

	my $tick = \&subs::health_initiative_speak_tick;
	my $persona_on = sub { set_setting('__president', 'the_jawn_initiative', 'all', 'on') };
	my $agenda_set = sub { set_setting('__president', 'the_jawn_agenda', 'all', JSON::PP::encode_json(\@AGENDA)) };
	my $health_on = sub { set_setting('health', 'initiative_voice', 'all', 'on') };

	# --- off by default ------------------------------------------------------
	reset_world();
	is($tick->($NOW_TEN), 0, 'no switch -> no speech');
	is(scalar @SAID, 0, 'and nothing was said');
	is(scalar @WRITES, 0, 'and no day was recorded');

	set_setting('__president', 'the_jawn_initiative', 'all', 'off');
	is($tick->($NOW_TEN), 0, 'the persona switch off -> no speech');

	# --- persona on, agenda present: one line, one day ----------------------
	reset_world();
	$persona_on->();
	$agenda_set->();
	is($tick->($NOW_TEN), 1, 'persona on with an agenda speaks once');
	is(scalar @SAID, 1, 'the persona says one line');
	# 2026-12-08 folds to the number 20261208, which is 0 mod 3.
	is($SAID[0], $AGENDA[0], 'the day picks the agenda line deterministically');
	is(subs::_initiative_agenda_line($DAY), $AGENDA[0], 'the picker agrees with the spoken line');
	is(scalar @HINT_CALLS, 0, 'the rest hint is not asked for when its switch is off');

	my @day_writes = grep { $_->{'setting'} eq 'initiative_spoken_day' } @WRITES;
	is(scalar @day_writes, 1, 'the shared day marker is written once');
	is($day_writes[0]->{'app'}, 'health', 'the marker is a Health setting');
	is($day_writes[0]->{'value'}, $DAY, 'the marker carries the house day');
	is($day_writes[0]->{'device'}, 'all', 'the marker is house-wide');

	is($tick->($NOW_TEN), 0, 'a second tick the same day is silent');
	is(scalar @SAID, 1, 'and the person hears it only once');

	# --- the gates still hold ------------------------------------------------
	reset_world();
	$persona_on->();
	$agenda_set->();
	$LOCKED = 1;
	is($tick->($NOW_TEN), 0, 'a locked house says nothing unprompted');
	$LOCKED = 0;

	reset_world();
	$persona_on->();
	$agenda_set->();
	local *subs::sound_muted_for = sub { 1 };
	is($tick->($NOW_TEN), 0, 'a muted machine says nothing');
	is(scalar @SAID, 0, 'and nothing was said');
	local *subs::sound_muted_for = sub { 0 };

	reset_world();
	$persona_on->();
	set_setting('__president', 'the_jawn_agenda', 'all', '[]');
	is($tick->($NOW_TEN), 0, 'an empty agenda says nothing');
	is(scalar @SAID, 0, 'and invents no line');
	is(scalar @WRITES, 0, 'and the day stays unspent');

	reset_world();
	$persona_on->();
	$agenda_set->();
	is($tick->($NOW_THREE), 0, 'before eight in the morning is too early');
	is($tick->($NOW_TWENTY_ONE), 0, 'nine at night is the end of the waking day');
	is(scalar @SAID, 0, 'and nothing was said in either');

	# --- the rest hint wins when it has words -------------------------------
	reset_world();
	$health_on->();
	$persona_on->();
	$agenda_set->();
	$HINT = { ok => 1, app => 'health', day => $DAY, text => "You've sounded flat today - want to log it?" };
	is($tick->($NOW_TEN), 1, 'the rest hint still speaks');
	is(scalar @SAID, 1, 'one line only');
	is($SAID[0], $HINT->{'text'}, 'the rest hint wins over the persona');
	is(scalar @HINT_CALLS, 1, 'the rest hint is asked for once');
	isnt($SAID[0], $AGENDA[0], 'and the persona line is not spoken');

	# --- health on but nothing to say ---------------------------------------
	reset_world();
	$health_on->();
	is($tick->($NOW_TEN), 0, 'the health switch alone with no hint is silent');
	is(scalar @SAID, 0, 'and says nothing');

	# ================================== D. the learned acceptance/dismissal budget

	# A normalized read: absent is one a day, a stored row clamps, and an expired
	# row is the base again rather than a permanent silence or a permanent nag.
	my $none = subs::_initiative_budget_normalize(undef, $NOW_TEN);
	is($none->{'daily'}, 1, 'no budget reads as one a day');
	is($none->{'active'}, 0, 'no budget is not active');

	my $stored = JSON::PP::encode_json({ daily => 5, until => $NOW_TEN + 100000, accepts => 2, dismissals => 1 });
	my $busy = subs::_initiative_budget_normalize($stored, $NOW_TEN);
	is($busy->{'daily'}, 3, 'a stored daily is clamped to three');
	is($busy->{'active'}, 1, 'a future expiry is active');
	is($busy->{'accepts'}, 2, 'the accept count is read');
	is($busy->{'dismissals'}, 1, 'the dismissal count is read');

	my $expired = subs::_initiative_budget_normalize(JSON::PP::encode_json({ daily => 2, until => $NOW_TEN - 1 }), $NOW_TEN);
	is($expired->{'daily'}, 1, 'an expired budget reads as one a day');
	is($expired->{'active'}, 0, 'an expired budget is not active');

	# An acceptance raises the cap and sets an expiry; a dismissal lowers it.
	reset_world();
	my $acc = subs::health_initiative_ack('accept', $NOW_TEN);
	is($acc->{'ok'}, 1, 'an acceptance is recorded');
	is($acc->{'daily'}, 2, 'an acceptance raises the daily cap');
	my $saved = $SETTINGS{ settings_key('health', 'initiative_budget', 'all') };
	ok(defined $saved, 'the budget is saved house-wide');
	my $decoded = eval { JSON::PP::decode_json($saved) } || {};
	is($decoded->{'daily'}, 2, 'the saved row carries the new cap');
	ok(($decoded->{'until'} || 0) > $NOW_TEN, 'the saved row carries a future expiry');
	is($decoded->{'accepts'}, 1, 'the accept is counted');

	my $dis = subs::health_initiative_ack('dismiss', $NOW_TEN);
	is($dis->{'daily'}, 1, 'a dismissal lowers the cap');
	my $bad = subs::health_initiative_ack('maybe', $NOW_TEN);
	is($bad->{'ok'}, 0, 'an unknown verdict changes nothing');
	my $down = subs::health_initiative_ack('dismiss', $NOW_TEN);
	is($down->{'daily'}, 0, 'a second dismissal reaches zero');
	my $floor = subs::health_initiative_ack('dismiss', $NOW_TEN);
	is($floor->{'daily'}, 0, 'a dismissal cannot go below zero');

	# A learned zero silences the line even when its switch is on.
	reset_world();
	$persona_on->();
	$agenda_set->();
	set_setting('health', 'initiative_budget', 'all', JSON::PP::encode_json({ daily => 0, until => $NOW_TEN + 100000 }));
	is($tick->($NOW_TEN), 0, 'a learned zero says nothing');
	is(scalar @SAID, 0, 'and invents no line');

	# A learned two allows two lines in the day, then stops. The second line steps
	# to the next agenda entry rather than repeating the first.
	reset_world();
	$persona_on->();
	$agenda_set->();
	set_setting('health', 'initiative_budget', 'all', JSON::PP::encode_json({ daily => 2, until => $NOW_TEN + 100000 }));
	is($tick->($NOW_TEN), 1, 'the first line of a learned two speaks');
	is($tick->($NOW_TEN), 1, 'the second line of a learned two speaks');
	is($tick->($NOW_TEN), 0, 'the third line is over the budget');
	is(scalar @SAID, 2, 'exactly two lines were said');
	is($SAID[0], $AGENDA[0], 'the first line is the day\'s agenda entry');
	is($SAID[1], $AGENDA[1], 'the second line steps to the next entry');
	is(subs::_initiative_agenda_line($DAY, 1), $AGENDA[1], 'the picker reads the step');

	# The rest hint is a once-a-day nudge even under a learned two: the second
	# line is the persona's agenda, never the same hint again.
	reset_world();
	$health_on->();
	$persona_on->();
	$agenda_set->();
	$HINT = { ok => 1, app => 'health', day => $DAY, text => "You've sounded flat today - want to log it?" };
	set_setting('health', 'initiative_budget', 'all', JSON::PP::encode_json({ daily => 2, until => $NOW_TEN + 100000 }));
	is($tick->($NOW_TEN), 1, 'the rest hint speaks on the first line');
	is($tick->($NOW_TEN), 1, 'a second line speaks under a learned two');
	is($SAID[0], $HINT->{'text'}, 'the first line is the rest hint');
	is($SAID[1], $AGENDA[1], 'the second line is the next agenda entry, not the hint again');
	is(scalar @HINT_CALLS, 1, 'the rest hint is asked for only once a day');

	# An expired budget is the base of one a day again.
	reset_world();
	$persona_on->();
	$agenda_set->();
	set_setting('health', 'initiative_budget', 'all', JSON::PP::encode_json({ daily => 3, until => $NOW_TEN - 1 }));
	is($tick->($NOW_TEN), 1, 'an expired budget still speaks once');
	is($tick->($NOW_TEN), 0, 'and only once');

	# A plain day marker from an older house counts as one line.
	reset_world();
	$persona_on->();
	$agenda_set->();
	set_setting('health', 'initiative_spoken_day', 'all', $DAY);
	is($tick->($NOW_TEN), 0, 'a legacy day marker still suppresses the line');
}

done_testing();
