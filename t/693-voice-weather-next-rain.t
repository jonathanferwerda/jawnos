# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm
# covers:    The spoken rain answer is a time, not a daily percentage. The first
#           hourly slot above the threshold is said ("rain from about 3pm"), and
#           a dry window says so. Morning, afternoon and evening narrow the
#           scan; a missing or example place ("Demo City" from the tool schema)
#           falls back to the house's home plate rather than moving the forecast.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require 'JawnOS/Domain/VoiceFunnel.pm';

my $NOW = ts(2026, 6, 15, 12, 0, 0);
my ($fetch_at, $hourly);

# Load the modules that define these before the locals replace them; a lazy
# AUTOLOAD would otherwise redefine the stub on first use.
&subs::preload($_) for qw(
	rightNow signatorial_designer weather_locations weather_device_fix
	weather_home_place weather_fetch
);

local *subs::rightNow = sub { $NOW };
local *subs::signatorial_designer = sub { 'dev-1' };
local *subs::weather_locations = sub { [] };
local *subs::weather_device_fix = sub { { lat => 1.0, lon => 2.0 } };
local *subs::weather_home_place = sub { { lat => 42.97, lon => -82.40, name => 'Homeville' } };
local *subs::weather_fetch = sub {
	my ($lat, $lon, $opts) = @_;
	$fetch_at = [ $lat, $lon ];
	return {
		current => { temperature => 4, condition => 'Cloudy' },
		daily   => [],
		hourly  => $hourly || [],
	};
};

sub at_hour {
	my ($hour, $minute) = @_;
	return ts(2026, 6, 15, $hour, $minute || 0, 0);
}

# --- the first wet hour, not the largest percentage -------------------------
$hourly = [
	{ time => at_hour(13), precip_prob => 10 },
	{ time => at_hour(15), precip_prob => 55 },
	{ time => at_hour(17), precip_prob => 60 },
];
my $rain = &subs::voice_funnel_weather_answer('', 'precip',
	'when is the next time rain is expected?');
ok($rain && $rain->{'handled'}, 'the next-rain question is answered');
like($rain->{'speech'}, qr/\bRain from about 3pm\b/, 'it names the first wet hour');
unlike($rain->{'speech'}, qr/% chance/, 'and no longer answers with a percentage');

# --- a dry window says so ---------------------------------------------------
$hourly = [
	{ time => at_hour(13), precip_prob => 5 },
	{ time => at_hour(15), precip_prob => 20 },
];
my $dry = &subs::voice_funnel_weather_answer('', 'precip', 'will it rain?');
like($dry->{'speech'}, qr/^No rain in the next 12 hours/,
	'a dry window says there is no rain in the next twelve hours');

# --- the part of the day narrows the scan ----------------------------------
$hourly = [
	{ time => at_hour(13), precip_prob => 10 },
	{ time => at_hour(15), precip_prob => 55 },
	{ time => at_hour(19), precip_prob => 80 },
];
my $afternoon = &subs::voice_funnel_weather_answer('', 'precip',
	'will it rain this afternoon?');
like($afternoon->{'speech'}, qr/\bRain from about 3pm\b/, 'the afternoon reads its own hours');
unlike($afternoon->{'speech'}, qr/7pm/, 'and does not read the wet evening');

$hourly = [
	{ time => at_hour(13), precip_prob => 10 },
	{ time => at_hour(15), precip_prob => 55 },
];
my $morning = &subs::voice_funnel_weather_answer('', 'precip',
	'will it rain this morning?');
like($morning->{'speech'}, qr/No rain this morning/,
	'a dry morning says no rain this morning');

# --- no place named falls back to the home plate ---------------------------
$hourly = [];
$fetch_at = undef;
my $home = &subs::voice_funnel_weather_answer('', 'now', '');
like($home->{'speech'}, qr/in Homeville/, 'an empty place reads the home plate');
is_deeply($fetch_at, [ 42.97, -82.40 ], 'and the home coordinates are fetched');

$fetch_at = undef;
my $example = &subs::voice_funnel_weather_answer('', 'now', 'in Demo City');
like($example->{'speech'}, qr/in Homeville/,
	'the tool schema example place is ignored');
is_deeply($fetch_at, [ 42.97, -82.40 ], 'so the home coordinates are still used');

done_testing();
