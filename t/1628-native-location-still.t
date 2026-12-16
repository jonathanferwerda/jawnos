# tests-for: lib/JawnOS/Domain/Render.pm
# covers:    subs::native_location accepts the Android GPS service's still heartbeats (real, possibly old
#            GPS fix time plus still:true/fix_time/fix_age_ms) while keeping every provider, status,
#            coordinate and timestamp check, and the fresh max-age rule, unchanged.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP ();
use JawnOSTest;

subs::preload('native_location');

my $home = tempdir(CLEANUP => 1);
make_path("$home/.president");
local $subs::home_dir = $home;
my $file = "$home/.president/location.json";

my $NOW = 1_800_000_000_000;
local *subs::rightNow = sub { return $NOW };

my $minute = 60 * 1000;
my $hour = 60 * $minute;

sub loc {
	my ($fields) = @_;
	open(my $fh, '>', $file) or die "cannot write $file: $!";
	print $fh JSON::PP::encode_json($fields);
	close $fh;
	return &subs::native_location({ max_age_ms => 10 * $minute });
}

sub base {
	my (%extra) = @_;
	return {
		provider => 'gps',
		status => 'fix',
		latitude => 43.0024,
		longitude => -75.9419,
		accuracy => 12.5,
		%extra,
	};
}

# ------------------------------------------------- fresh fixes keep max-age
is(loc(base(time => $NOW - 20 * $minute)), undef,
	'a fresh record with an old GPS fix is rejected as before');

my $fresh = loc(base(time => $NOW - 2 * $minute));
ok(ref $fresh eq 'HASH', 'a fresh record with a recent GPS fix is accepted');
is($fresh->{'age_ms'}, 2 * $minute, 'fresh age_ms is now minus the fix time');
ok(!exists $fresh->{'still'}, 'a fresh record has no still flag');
ok(!exists $fresh->{'fix_age_ms'}, 'a fresh record is unchanged (no fix_age_ms)');

my $fresh_false = loc(base(time => $NOW - 20 * $minute, still => JSON::PP::false));
is($fresh_false, undef, 'an explicit still:false old fix is still rejected');

# ------------------------------------------------- still heartbeats are kept
my $old = $NOW - 2 * $hour;
my $still = loc(base(
	time => $old,
	sampled => $NOW,
	still => JSON::PP::true,
	fix_time => $old,
	fix_age_ms => 2 * $hour,
	elapsedMs => 2 * $hour,
));
ok(ref $still eq 'HASH', 'a still:true record with an old GPS fix is accepted');
is($still->{'still'}, 1, 'the returned hash keeps still => 1');
is($still->{'age_ms'}, 2 * $hour, 'age_ms is still computed from the original fix time');
is($still->{'fix_age_ms'}, 2 * $hour, 'fix_age_ms is now minus the original fix time');
is($still->{'time'}, $old, 'the original GPS fix time is not replaced by the heartbeat time');
is($still->{'provider'}, 'gps', 'the provider is preserved');
is($still->{'status'}, 'fix', 'the status is preserved');
is($still->{'latitude'}, 43.0024, 'the latitude is preserved');
is($still->{'longitude'}, -75.9419, 'the longitude is preserved');

# fix_time names the original fix explicitly when present.
my $fix_time = $NOW - 3 * $hour;
my $still_ft = loc(base(
	time => $old,
	sampled => $NOW,
	still => JSON::PP::true,
	fix_time => $fix_time,
));
is($still_ft->{'fix_age_ms'}, 3 * $hour, 'fix_age_ms is computed from fix_time');

# A still record with no original `time` computes both ages from elapsedMs+sampled.
my $still_elapsed = loc(base(
	sampled => $NOW - 5 * $minute,
	still => JSON::PP::true,
	elapsedMs => 2 * $hour,
));
ok(ref $still_elapsed eq 'HASH', 'a still record timed with elapsedMs+sampled is accepted');
is($still_elapsed->{'age_ms'}, 2 * $hour + 5 * $minute, 'elapsedMs plus sampled drives age_ms');
is($still_elapsed->{'fix_age_ms'}, 2 * $hour + 5 * $minute, 'fix_age_ms follows the same record');

# ------------------------------------------------- still still validates
is(loc(base(time => $old, still => JSON::PP::true, provider => 'network')), undef,
	'a still record from a network provider is rejected');
is(loc(base(time => $old, still => JSON::PP::true, provider => '')),
	undef, 'a still record with no provider is rejected');
is(loc(base(time => $old, still => JSON::PP::true, status => 'error')), undef,
	'a still record that is not a fix is rejected');
is(loc(base(time => $old, still => JSON::PP::true, latitude => 91)), undef,
	'a still record with latitude out of range is rejected');
is(loc(base(time => $old, still => JSON::PP::true, longitude => -181)), undef,
	'a still record with longitude out of range is rejected');
is(loc(base(time => $old, still => JSON::PP::true, latitude => 'nope')), undef,
	'a still record with a non-numeric latitude is rejected');
is(loc(base(time => $old, still => JSON::PP::true, longitude => undef)), undef,
	'a still record with no longitude is rejected');

# ------------------------------------------------- timestamp parsing
is(loc(base(time => $old)), undef, 'a non-still record timed by an old time is rejected');
is(loc(base()), undef, 'a record with no usable timestamp is rejected');
is(loc(base(still => JSON::PP::true)), undef,
	'a still record with no usable timestamp is rejected');
is(loc(base(time => 'not-a-time', elapsedMs => 'bad', still => JSON::PP::true)), undef,
	'a still record with no numeric time or elapsedMs is rejected');

my $elapsed = loc(base(sampled => $NOW - 4 * $minute, elapsedMs => 3 * $minute));
ok(ref $elapsed eq 'HASH', 'a fresh record timed by elapsedMs+sampled is accepted');
is($elapsed->{'age_ms'}, 7 * $minute, 'elapsedMs plus sampled is the age');

my $elapsed_alone = loc(base(elapsedMs => 3 * $minute));
ok(ref $elapsed_alone eq 'HASH', 'a fresh record timed by elapsedMs alone still reads as before');
is($elapsed_alone->{'age_ms'}, 3 * $minute, 'elapsedMs alone is the age');

my $string_stamp = loc(base(time => '' . ($NOW - 2 * $minute)));
ok(ref $string_stamp eq 'HASH', 'a numeric-string time is accepted');
is($string_stamp->{'age_ms'}, 2 * $minute, 'a numeric-string time is aged');

my $fallback = loc(base(time => 'not-a-time', elapsedMs => 2 * $minute));
ok(ref $fallback eq 'HASH', 'a non-numeric time falls through to elapsedMs as before');
is($fallback->{'age_ms'}, 2 * $minute, 'the elapsedMs age is used');

is(loc(base(time => $NOW - 20 * $minute, elapsedMs => 2 * $minute)), undef,
	'time still takes precedence over elapsedMs for the fresh max-age check');

my $future = loc(base(time => $NOW + 5 * $minute));
is($future->{'age_ms'}, 0, 'a future fresh time is clamped to zero');
my $still_future = loc(base(time => $NOW + 5 * $minute, still => JSON::PP::true,
	fix_time => $NOW + 5 * $minute));
is($still_future->{'age_ms'}, 0, 'a future still age is clamped to zero');
is($still_future->{'fix_age_ms'}, 0, 'a future still fix_age_ms is clamped to zero');

done_testing();
