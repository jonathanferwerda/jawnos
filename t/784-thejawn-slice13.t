# tests-for: lib/JawnOS/Domain/HealthInitiative.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm public/js/manager/thejawn_companion.js perl/help/topics_apps.pl
# covers:    Slice 13 of the personality roadmap (companion track): a live
#             conversation's screen owns the initiative voice. The companion
#             beats presence while talking; the tick stays silent under a
#             fresh presence and stamps the bubble voiced when it does
#             speak; the companion then speaks rest/agenda bubbles in the
#             gap only when unvoiced and settled, never doubling the tick.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP ();
use POSIX ();
use Time::Local qw(timegm);
use JawnOSTest;

my $root = JawnOSTest::root();
my $initiative = read_file("$root/lib/JawnOS/Domain/HealthInitiative.pm");
my $help_ctl   = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
my $routes     = read_file("$root/lib/JawnOS/Routes/manager_help.pm");
my $companion  = js_source('public/js/manager/thejawn_companion.js');
my $topic      = read_file("$root/perl/help/topics_apps.pl");

# ------------------------------------------------------------------- shape
like($initiative, qr/the_jawn_conversation/, 'the tick reads the presence row');
like($initiative, qr/presence_fresh/, 'the tick yield is gated on fresh presence');
like($initiative, qr/\$bubble_row->\{'voiced'\} = 1/, 'a spoken tick stamps the bubble voiced');
like($initiative, qr/character => \(eval \{ &subs::guide_active_character\(\) \}/,
	'the bubble row names the character whose voice wrote it');
like($help_ctl, qr/^sub action_37725\b/m, 'the presence action exists');
like($help_ctl, qr/the_jawn_conversation/, 'the presence action writes the row');
like($routes, qr/37725[^\n]*\/manager\/thejawn\/presence/, 'the presence route is registered');
like($help_ctl, qr/\$out\{'voiced'\} = 1/, 'the bubble reader passes voiced through');
like($help_ctl, qr/\$out\{'character'\} = \$character/,
	'and passes the writer character through');
like($companion, qr/function thejawnPresenceBeat/, 'the companion beats presence');
like($companion, qr{/manager/thejawn/presence}, 'the beat posts to the presence route');
like($topic, qr/screen you are on speaks it in a gap/, 'the topic explains the talking screen voice');

# ------------------------------------------------------------- tick behaviour
require "$root/lib/JawnOS/Domain/Loader.pm";
subs::preload($_) for qw(
	setting_grabber setting_setter rightNow runtime_dir machine_name day_key
	clock_zone_house clock_zone_adopt device_setter sound_muted_for
	health_initiative_speaks_here health_initiative_hint say_it _hint_claim_settle
);
ok(subs::provides('health_initiative_speak_tick'), 'the tick is registered');
require "$root/lib/JawnOS/Domain/HealthInitiative.pm";

my $LOCK_DIR = tempdir(CLEANUP => 1);
my $NOW = timegm(0, 0, 10, 8, 11, 126) * 1000;
my $DAY = '2026-12-08';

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
	my %settings;
	my @said;
	my $key = sub { join("\x1f", $_[0] // '', $_[1] // '', $_[2] // '') };
	local *subs::rightNow = sub { $NOW };
	local *subs::runtime_dir = sub { $LOCK_DIR };
	local *subs::_hint_claim_settle = sub { };
	local *subs::machine_name = sub { 'TestMachine' };
	local *subs::day_key = sub { return POSIX::strftime('%Y-%m-%d', localtime(int($_[0] / 1000))) };
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_adopt = sub { return house_utc() };
	local *subs::device_setter = sub { 'server' };
	local *subs::sound_muted_for = sub { 0 };
	local *subs::health_initiative_speaks_here = sub { 1 };
	local *subs::setting_grabber = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		return $settings{ $key->($opts->{'app'}, $opts->{'setting'}, $device) };
	};
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		my $device = defined $opts->{'device'} ? $opts->{'device'} : 'server';
		$settings{ $key->($opts->{'app'}, $opts->{'setting'}, $device) } = $opts->{'value'};
		return {};
	};
	local *subs::health_initiative_hint = sub { return {} };
	local *subs::say_it = sub { push @said, $_[0]; return };
	local *Manager::padlock_global_locked = sub { 0 };

	my $tick = \&subs::health_initiative_speak_tick;
	my $reset = sub {
		%settings = ();
		@said = ();
		$settings{ $key->('__president', 'the_jawn_initiative', 'all') } = 'on';
		$settings{ $key->('__president', 'the_jawn_agenda', 'all') } =
			JSON::PP::encode_json([ 'Have you had some water?' ]);
	};
	my $bubble = sub {
		my $raw = $settings{ $key->('__president', 'the_jawn_bubble', 'all') };
		return undef unless defined $raw && length $raw;
		return eval { JSON::PP::decode_json($raw) };
	};
	my $presence = sub {
		my ($on, $ts) = @_;
		$settings{ $key->('__president', 'the_jawn_conversation', 'all') } =
			JSON::PP::encode_json({ on => $on ? '1' : '0', ts => $ts });
	};

	# No presence: the tick speaks house-wide and stamps the bubble.
	$reset->();
	is($tick->($NOW), 1, 'with nobody talking, the tick delivers');
	is(scalar @said, 1, 'and the house voice speaks');
	is($bubble->()->{'voiced'}, 1, 'and the bubble is stamped voiced');
	like($bubble->()->{'character'} // '', qr/^[a-z0-9_]+$/,
		'and the row names the character whose voice wrote it');

	# Fresh presence: the tick yields; the screen owns the voice.
	$reset->();
	$presence->(1, $NOW);
	is($tick->($NOW), 1, 'with a live conversation, the tick still delivers');
	is(scalar @said, 0, 'but says nothing itself');
	ok(ref $bubble->() eq 'HASH', 'and the bubble row is written for the screen');
	ok(!($bubble->()->{'voiced'} // ''), 'and the bubble is not stamped voiced');

	# Stale presence is no presence: the tick speaks again.
	$reset->();
	$presence->(1, $NOW - 120_000);
	is($tick->($NOW), 1, 'a stale presence does not silence the tick');
	is(scalar @said, 1, 'and the house voice speaks');
}

done_testing();
