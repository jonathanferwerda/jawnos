# tests-for: lib/JawnOS/Domain/HealthInitiative.pm lib/JawnOS/Domain/Loader.pm
# covers:    The two guards that stop two speaker machines from both saying the
#            once-a-day Health rest hint. A non-blocking flock on
#            <runtime_dir>/health_initiative_speak.lock is held across the
#            check/hint/say/mark block, so a tick that finds it held returns 0
#            without speaking. A house-wide claim (health/initiative_speak_claim)
#            is staked before say_it and re-read after a stubbed settle: a claim
#            naming another machine for the day makes the tick yield, a claim
#            naming this machine proceeds, the day marker is written only after
#            say_it, and a failed speak clears the claim and does not burn the
#            day. The clock, settings, hint, speaker, lock directory and settle
#            are all stubbed, so this test reads no database and no live speaker.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use File::Spec;
use Fcntl qw(:flock);
use POSIX ();
use Time::Local qw(timegm);
use JawnOSTest;
use RepoSource;

require JawnOS::Domain::HealthInitiative;

my $root = repo_root();

# 2026-12-08 10:00 UTC; the house clock is stubbed to UTC below.
my $NOW = timegm(0, 0, 10, 8, 11, 126) * 1000;
my $DAY = '2026-12-08';
my $HERE = 'Laptop';

# The per-machine lock lives under runtime_dir; give it a throwaway directory so
# the test never touches the real run/ tree.
my $LOCK_DIR = tempdir(CLEANUP => 1);

# --- the world the tick runs in -----------------------------------------------
my %SETTINGS;
my @WRITES;      # { app, setting, device, value }
my @SAID;
my @EVENTS;      # 'hint', 'say', and "set:<setting>"
my $HINT = { ok => 1, app => 'health', day => $DAY, text => "You've sounded flat today - want to log it?" };
my $SAY_FAIL = 0;
my $CLAIM_SEEN;  # when defined, the claim read returns this instead of the store

sub key_for {
	my ($app, $setting, $device) = @_;
	return join("\x1f", $app, $setting, $device);
}

sub set_setting {
	my ($app, $setting, $device, $value) = @_;
	$SETTINGS{ key_for($app, $setting, $device) } = $value;
	return;
}

sub reset_world {
	%SETTINGS = ();
	@WRITES = ();
	@SAID = ();
	@EVENTS = ();
	$SAY_FAIL = 0;
	$CLAIM_SEEN = undef;
	$HINT = { ok => 1, app => 'health', day => $DAY, text => "You've sounded flat today - want to log it?" };
	set_setting('health', 'initiative_voice', 'all', 'on');
	return;
}

sub event_at {
	my ($name) = @_;
	for my $i (0 .. $#EVENTS) {
		return $i if $EVENTS[$i] eq $name;
	}
	return undef;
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
	local *subs::rightNow = sub { $NOW };
	local *subs::runtime_dir = sub { $LOCK_DIR };
	local *subs::_hint_claim_settle = sub { };
	local *subs::day_key = sub {
		return POSIX::strftime('%Y-%m-%d', localtime(int($_[0] / 1000)));
	};
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_adopt = sub { return house_utc(); };
	local *subs::device_setter = sub { 'server' };
	local *subs::sound_muted_for = sub { 0 };
	local *subs::health_initiative_speaks_here = sub { 1 };
	local *subs::machine_name = sub { $HERE };
	local *subs::ble_manager_file = sub { '' };
	local *Manager::padlock_global_locked = sub { 0 };
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		if (($opts->{'setting'} // '') eq 'initiative_speak_claim' && defined $CLAIM_SEEN) {
			return $CLAIM_SEEN;
		}
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		return $SETTINGS{ key_for($opts->{'app'}, $opts->{'setting'}, $device) };
	};
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		push @WRITES, { %{$opts}, device => $device };
		push @EVENTS, 'set:' . $opts->{'setting'};
		$SETTINGS{ key_for($opts->{'app'}, $opts->{'setting'}, $device) } = $opts->{'value'};
		return {};
	};
	local *subs::health_initiative_hint = sub {
		push @EVENTS, 'hint';
		return $HINT;
	};
	local *subs::say_it = sub {
		push @EVENTS, 'say';
		# say_it forks a subprocessor and returns undef on success; it only
		# fails by dying. Model that contract.
		die "the speaker refused\n" if $SAY_FAIL;
		push @SAID, $_[0];
		return;
	};

	my $tick = \&subs::health_initiative_speak_tick;

	# The lock path is the one the test must hold to prove the guard.
	my $lock_path = subs::_hint_lock_path();
	is($lock_path, File::Spec->catfile($LOCK_DIR, 'health_initiative_speak.lock'),
		'the lock lives in the runtime dir under a fixed name');

	# --- 1. a held lock makes the tick yield ---------------------------------
	reset_world();
	{
		open(my $guard, '>>', $lock_path) or die "cannot open the lock for the test: $!";
		flock($guard, LOCK_EX) or die "cannot hold the lock for the test: $!";
		is($tick->($NOW), 0, 'a held lock makes the tick yield');
		is(scalar @SAID, 0, 'and nothing is said');
		is(scalar @WRITES, 0, 'and nothing is written (not even a claim)');
		close($guard);
	}

	# --- 2. a claim naming another machine yields ----------------------------
	reset_world();
	$CLAIM_SEEN = join('|', $DAY, 'Kitchen', $NOW);
	is($tick->($NOW), 0, "another machine's claim for the day makes the tick yield");
	is(scalar @SAID, 0, 'and nothing is said');
	is(scalar(grep { $_->{'setting'} eq 'initiative_spoken_day' } @WRITES), 0,
		'and the day is not marked');

	# --- 3. a claim naming this machine proceeds -----------------------------
	reset_world();
	$CLAIM_SEEN = join('|', $DAY, $HERE, $NOW);
	is($tick->($NOW), 1, 'a claim naming this machine speaks');
	is(scalar @SAID, 1, 'and the hint is said once');
	is(scalar(grep { $_->{'setting'} eq 'initiative_spoken_day' } @WRITES), 1,
		'and the day is marked once');

	# --- 4. the day marker follows the speaker, the claim precedes it --------
	reset_world();
	is($tick->($NOW), 1, 'the ordinary turn speaks');
	my $say_at   = event_at('say');
	my $claim_at = event_at('set:initiative_speak_claim');
	my $mark_at  = event_at('set:initiative_spoken_day');
	ok(defined $claim_at && defined $say_at && $claim_at < $say_at,
		'the claim is staked before say_it');
	ok(defined $say_at && defined $mark_at && $say_at < $mark_at,
		'the day marker is written only after say_it');

	# --- 5. a failed speak does not burn the day -----------------------------
	reset_world();
	$SAY_FAIL = 1;
	is($tick->($NOW), 0, 'a speaker that dies returns 0');
	is(scalar @SAID, 0, 'and nothing is heard');
	is(scalar(grep { $_->{'setting'} eq 'initiative_spoken_day' } @WRITES), 0,
		'and does not mark the day');
	my @claim_writes = grep { $_->{'setting'} eq 'initiative_speak_claim' } @WRITES;
	is(scalar @claim_writes, 2, 'the claim is staked and then cleared');
	is($claim_writes[-1]{'value'}, '', 'the claim is cleared to empty so a retry can stake it');
	is($claim_writes[-1]{'device'}, 'all', 'the claim is house-wide');

	# The next slot with a working speaker gets the turn (the day was not burned).
	reset_world();
	is($tick->($NOW), 1, 'a later tick with a working speaker speaks');
	is(scalar(grep { $_->{'setting'} eq 'initiative_spoken_day' } @WRITES), 1,
		'and marks the day');
}

# --- the wiring, from the source ---------------------------------------------
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::HealthInitiative' for qw\([^)]*_hint_lock_take[^)]*\)/,
	'the per-machine lock helper is mapped');
like($loader, qr/JawnOS::Domain::HealthInitiative' for qw\([^)]*_hint_claim_settle[^)]*\)/,
	'the claim settle seam is mapped');

my $src = read_file("$root/lib/JawnOS/Domain/HealthInitiative.pm");
like($src, qr/initiative_speak_claim/, 'the source names the house-wide claim');
like($src, qr/Fcntl qw\(:flock O_CREAT O_RDWR\)/, 'the source uses the non-blocking flock primitives');

done_testing();
