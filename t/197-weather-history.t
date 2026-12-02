# tests-for: lib/JawnOS/Domain/WeatherHistory.pm lib/JawnOS/Domain/WeatherRadar.pm lib/JawnOS/Domain/Weather.pm lib/JawnOS/Controller/manager_weather.pm lib/JawnOS/Routes/manager_weather.pm templates/apps/weather.html.ep templates/apps/weather/history.html.ep templates/apps/weather/radar.html.ep templates/apps/weather/accuracy.html.ep templates/apps/weather/style.html.ep templates/apps/weather/now.html.ep templates/configure/weather_setting_list.html.ep public/js/manager/weather.js public/js/manager/weather_history.js public/js/manager/weather_radar.js public/js/manager/configure/13_weather.js
# covers:    The weather history backfill (old measures -> one row per day), the
#            daily merge, the 1-7 day forecast/actual accuracy, and the app wiring.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Path qw(remove_tree);
use File::Temp qw(tempdir);
use RepoSource;
use Mojo::JSON qw(encode_json);

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Weather.pm";
require "$root/lib/JawnOS/Domain/WeatherHistory.pm";
require "$root/lib/JawnOS/Domain/WeatherRadar.pm";
require "$root/lib/JawnOS/Domain/Clock.pm";

# A query result is only ever asked for its rows here; the history reader wraps
# each query in eval, so a missing method would quietly look like "no rows".
{
	package FakeResult;
	sub hashes { return $_[0]->{'rows'} || [] }
}

# --- the old measures fold into one row per day -----------------------------
# The old app wrote one reading per entry, the measure name as the key.
my @rows = (
	{
		app => 'weather', device => 'hub', timestamp => '1700000000000',
		measures => [
			{ temperature => '5.4', ts => '1700000000000', uuid => 'a' },
			{ humidity => '85', ts => '1700000001000', uuid => 'b' },
			{ condition => 'cloudy', ts => '1700000002000', uuid => 'c' },
		],
	},
	{
		app => 'weather', device => 'hub', timestamp => '1700003600000',
		measures => [
			{ temperature => '7.8', ts => '1700003600000', uuid => 'd' },
			{ condition => 'a_few_clouds', ts => '1700003601000', uuid => 'e' },
			{ wind => 'calm', ts => '1700003602000', uuid => 'f' },
			{ visibility => '24', ts => '1700003603000', uuid => 'g' },
			{ wind_direction => 'SW', ts => '1700003604000', uuid => 'h' },
		],
	},
	{
		app => 'cambridge_weather', device => 'hub', timestamp => '1700000000000',
		measures => [
			{ temperature => '10', ts => '1700000000000', uuid => 'i' },
			{ temperature => '-.1', ts => '1700000005000', uuid => 'j' },
		],
	},
);
my $agg = subs::weather_history_aggregate(\@rows);
is(scalar @{$agg->{'days'}}, 2, 'one weather day and one Cambridge day');
my ($day) = grep { $_->{'source'} eq 'weather' } @{$agg->{'days'}};
ok($day, 'the weather day is kept');
is($day->{'high'}, 7.8, 'the day high is the warmest reading');
is($day->{'low'}, 5.4, 'the day low is the coldest reading');
is($day->{'count'}, 2, 'both temperature readings are counted');
is($day->{'condition'}, 'A few clouds', 'the most frequent condition wins the tie by name');
is($day->{'conditions'}[1]{'text'}, 'Cloudy', 'a machine-token condition reads as words');
is($day->{'humidity_forecast'}, 85, 'the forecast humidity is kept separately');
is($day->{'readings'}, 8, 'the reading count includes every measure');
is($day->{'wind'}, 0, 'a calm day reads as no wind');
is($day->{'wind_direction'}, 'SW', 'the wind direction is kept');
is($day->{'visibility'}, '24 km', 'a bare visibility number gains its unit');
is($agg->{'sources'}{'weather'}{'readings'}, 8, 'the source count is kept');
is($agg->{'sources'}{'weather'}{'day_count'}, 1, 'the source day count is kept');
is($agg->{'sources'}{'cambridge_weather'}{'day_count'}, 1, 'and the second source too');
my ($cambridge) = grep { $_->{'source'} eq 'cambridge_weather' } @{$agg->{'days'}};
is($cambridge->{'low'}, -0.1, 'a trimmed leading zero still reads as a number');

# --- day/night periods merge into one calendar day --------------------------
my $merged = subs::weather_daily_merge([
	{ date => '2026-11-06', label => 'Today', high => 10, low => 2, condition => 'cloudy', text => 'Cloudy' },
	{ date => '2026-11-06', label => 'Tonight', high => 8, low => 1, condition => 'rain', text => 'Rain' },
	{ date => '2026-11-07', label => 'Tomorrow', high => 12, low => 3, condition => 'sunny' },
]);
is(scalar @{$merged}, 2, 'two calendar days');
is($merged->[0]{'high'}, 10, 'the day keeps the higher high');
is($merged->[0]{'low'}, 1, 'and the lower low');
is($merged->[0]{'condition'}, 'cloudy', 'the first condition is kept');
is(scalar @{$merged->[0]{'periods'}}, 2, 'both periods ride along');

# --- forecast against what happened -----------------------------------------
my $actuals = [
	{ date => '2026-11-06', high => 10, low => 2, condition => 'cloudy' },
	{ date => '2026-11-07', high => 8, low => 1, condition => 'rain' },
];
my $snapshots = {
	'2026-11-06' => {
		1 => { high => 11, low => 3, condition => 'cloudy', fetched_at => 1 },
		2 => { high => 9, low => 0, condition => 'sunny', fetched_at => 1 },
	},
	'2026-11-07' => {
		1 => { high => 7, low => 2, condition => 'rain', fetched_at => 1 },
	},
};
my $accuracy = subs::weather_accuracy_summary($actuals, $snapshots);
is($accuracy->{'forecast_days'}, 2, 'two actual days have a forecast');
my ($lead1) = grep { $_->{'lead'} == 1 } @{$accuracy->{'summary'}};
is($lead1->{'count'}, 2, 'lead 1 has two samples');
is($lead1->{'mae_high'}, 1, 'lead 1 high MAE is one degree');
is($lead1->{'mae_low'}, 1, 'lead 1 low MAE is one degree');
is($lead1->{'condition_match'}, 100, 'lead 1 conditions match');
my ($lead2) = grep { $_->{'lead'} == 2 } @{$accuracy->{'summary'}};
is($lead2->{'count'}, 1, 'lead 2 has one sample');
is($lead2->{'mae_high'}, 1, 'lead 2 high MAE is one degree');
is($lead2->{'mae_low'}, 2, 'lead 2 low MAE is two degrees');
is($lead2->{'condition_match'}, 0, 'lead 2 condition does not match');
is($accuracy->{'detail'}[0]{'forecasts'}{1}{'high_error'}, 1, 'the detail carries the signed high error');

# --- small helpers -----------------------------------------------------------
is(subs::weather_condition_class('Light rain'), 'rain', 'rain words class as rain');
is(subs::weather_condition_class('Cloudy'), 'cloud', 'cloud words class as cloud');
is(subs::weather_condition_class('Thunderstorm'), 'thunder', 'storm words class as thunder');
is(subs::weather_days_between('2026-11-06', '2026-11-07'), 1, 'one day between dates');
ok(length subs::weather_day_key(1700000000000), 'a timestamp has a day key');

# --- a history source reads as its place -------------------------------------
{
	no warnings 'redefine';
	my $notice = 'Demo Town Weather';
	my @settings = (
		{ app => 'othercity_weather', value => 'https://api.weather.gc.ca/collections/citypageweather-realtime/items/demo-82?f=json' },
		{ app => 'weather', value => 'https://api.weather.gc.ca/collections/citypageweather-realtime/items/demo-137?f=json' },
	);
	local *subs::db_query = sub {
		my ($query, @args) = @_;
		if (($query // '') =~ /setting = 'notification_text'/) {
			my $value = ($args[0] // '') eq 'weather' ? $notice : 'Other City Weather';
			return bless { rows => [ { value => $value } ] }, 'FakeResult';
		}
		return bless { rows => \@settings }, 'FakeResult' if ($query // '') =~ /from settings/;
		return bless { rows => [ { n => 1, from_ts => 1700000000000, to_ts => 1700003600000 } ] }, 'FakeResult'
			if ($query // '') =~ /app = 'weather_station'/;
		return bless { rows => [ { n => 5, from_ts => 1700000000000, to_ts => 1700003600000 } ] }, 'FakeResult';
	};
	local *subs::weather_history_place = sub {
		my ($id) = @_;
		return { name => ($id eq 'demo-137' ? 'Sample City' : 'Other City'), region => '' };
	};
	local *subs::cache_get = sub {
		my ($q) = @_;
		return { place => 'Demo Town', location => 'dev:phone' }
			if ($q->{'context'} // '') eq 'observe' && ($q->{'subcontext'} // '') eq 'last';
		return {};
	};
	local *subs::ui = sub { return defined $_[0] ? "$_[0]" : '' };
	local *subs::format_name = sub {
		my $n = shift // '';
		$n =~ s/_/ /g;
		return join ' ', map { ucfirst lc $_ } split /\s+/, $n;
	};
	my $sources = subs::weather_history_sources('dev:phone');
	my ($station) = grep { ($_->{'app'} // '') eq 'weather_station' } @{$sources};
	my ($weather) = grep { ($_->{'app'} // '') eq 'weather' } @{$sources};
	my ($othercity) = grep { ($_->{'app'} // '') eq 'othercity_weather' } @{$sources};
	is($station->{'label'}, 'Demo Town Weather', 'the station source is named for its place');
	is($weather->{'label'}, 'Demo Town Weather', 'a named old source keeps the person\'s name');
	is($othercity->{'label'}, 'Other City Weather', 'and the other old source keeps its city');
	is($weather->{'city'}, 'Sample City', 'the provider city still rides along for matching');
	is($station->{'show_city'}, 0, 'the station label already carries its place');
	is($weather->{'show_city'}, 0, 'and an old source does too');

	$notice = 'Weather';
	my $generic = subs::weather_history_sources('dev:phone');
	my ($plain) = grep { ($_->{'app'} // '') eq 'weather' } @{$generic};
	is($plain->{'label'}, 'Sample City Weather', 'a generic app name falls back to the provider city');

	local *subs::weather_location_find = sub { { name => 'Demo Beach', lat => 44.2, lon => -80.2 } };
	local *subs::weather_name_is_coordinate = sub { 0 };
	my $saved = subs::weather_history_sources('loc:demobeach');
	my ($demobeach) = grep { ($_->{'app'} // '') eq 'weather_station' } @{$saved};
	is($demobeach->{'label'}, 'Demo Beach Weather', 'a saved place names the station source');
	is(subs::weather_history_station_place('loc:demobeach', { location => 'loc:demobeach', place => 'Demo Shores' }), 'Demo Beach', 'the saved place name beats the provider name');

	local *subs::weather_device_fix = sub { { lat => 44.4, lon => -80.4 } };
	local *subs::weather_place_name = sub { 'Sample Town' };
	my $device = subs::weather_history_sources('dev:other');
	my ($sampletown) = grep { ($_->{'app'} // '') eq 'weather_station' } @{$device};
	is($sampletown->{'label'}, 'Sample Town Weather', 'a device at a known place uses that place');
}

# --- each place keeps its own history source ---------------------------------
{
	my $now = 1794010000000;
	my @reading_rows = (
		{ app => 'weather_station', timestamp => $now - 3600000, measures => Mojo::JSON::encode_json([{ ts => '' . ($now - 3600000), temperature => '10', place => 'loc:demotown' }]) },
		{ app => 'weather_station', timestamp => $now - 1800000, measures => Mojo::JSON::encode_json([{ ts => '' . ($now - 1800000), temperature => '20', place => 'loc:farcity' }]) },
	);
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::db_query = sub {
		my ($q, @args) = @_;
		return bless { rows => [] }, 'FakeResult' if ($q // '') =~ /from settings/;
		return bless { rows => [ { n => 2, from_ts => $now - 3600000, to_ts => $now - 1800000 } ] }, 'FakeResult'
			if ($q // '') =~ /count\(\*\)/;
		return bless { rows => \@reading_rows }, 'FakeResult'
			if ($q // '') =~ /app = 'weather_station'/
			|| (($q // '') =~ /where app = \?/ && ($args[0] // '') eq 'weather_station');
		return bless { rows => [] }, 'FakeResult';
	};
	local *subs::cache_get = sub {
		my ($q) = @_;
		return { place => 'Far City', place_key => 'loc:farcity', location => 'loc:farcity' }
			if ($q->{'context'} // '') eq 'observe' && ($q->{'subcontext'} // '') eq 'last';
		return {};
	};
	local *subs::cache_set = sub { 1 };
	local *subs::weather_history_station_place = sub {
		my ($loc) = @_;
		return $loc eq 'loc:demotown' ? 'Demo Town' : 'Far City';
	};
	local *subs::weather_location_find = sub { my $u = shift; return { uuid => $u, name => ($u eq 'demotown' ? 'Demo Town' : 'Far City'), lat => 44, lon => -80, anchor => 0 }; };
	local *subs::weather_place_name = sub { '' };
	local *subs::ui = sub { return defined $_[0] ? "$_[0]" : '' };
	local *subs::format_name = sub { my $n = shift // ''; return $n; };
	my $sources = subs::weather_history_sources('loc:farcity');
	my ($current) = grep { ($_->{'app'} // '') eq 'weather_station' } @{$sources};
	my ($old) = grep { ($_->{'app'} // '') eq 'weather_station:loc:demotown' } @{$sources};
	is($current->{'label'}, 'Far City Weather', 'the current home is the station source');
	is($old->{'label'}, 'Demo Town Weather', 'the old home keeps its own source');
	is($old->{'location'}, 'loc:demotown', 'and its own place key');
	my $built = subs::weather_history_build({ location => 'loc:farcity', force => 1 });
	my %days = map { ($_ // '') => 1 } keys %{ $built->{'days'} || {} };
	ok($days{'weather_station'}, 'the current place has history days');
	ok($days{'weather_station:loc:demotown'}, 'and the old place keeps its days');
	ok(!$days{'weather_station:loc:toronto'}, 'the current place is not a second key');

	# No observe cache and no location: this is a machine that only reads the
	# house's station. The empty-location row used to aggregate every place into
	# an unnamed second source beside the named ones; list places only.
	local *subs::cache_get = sub { {} };
	my $placeless = subs::weather_history_sources('');
	my @broad = grep { ($_->{'app'} // '') eq 'weather_station' } @{$placeless};
	is(scalar @broad, 0, 'an unresolved current place adds no broad station source');
	my @named = grep { ($_->{'app'} // '') =~ /^weather_station:loc:/ } @{$placeless};
	is(scalar @named, 2, 'the named place sources still list');
	is(subs::weather_history_pick_source($placeless, 'Demo Town', ''), 'weather_station:loc:demotown',
		'the place source is chosen by its city');

	# With no place tags at all the broad row is the only thing that can show the
	# readings, so it stays.
	local *subs::weather_history_station_places = sub { [] };
	my $untagged = subs::weather_history_sources('');
	my ($only) = grep { ($_->{'app'} // '') eq 'weather_station' } @{$untagged};
	ok($only, 'an untagged station keeps the broad source');
}

# --- a place's readings are the ones tagged with it -------------------------
{
	my $now = 1794010000000;
	my $rows = [
		{ app => 'weather_station', timestamp => $now - 3600000, measures => Mojo::JSON::encode_json([{ ts => '' . ($now - 3600000), temperature => '10', place => 'loc:demotown', location => 'dev:phone' }]) },
		{ app => 'weather_station', timestamp => $now - 3600000, measures => Mojo::JSON::encode_json([{ ts => '' . ($now - 3600000), temperature => '20', place => 'loc:democity', location => 'dev:phone' }]) },
		{ app => 'weather_station', timestamp => $now - 3600000, measures => Mojo::JSON::encode_json([{ ts => '' . ($now - 3600000), temperature => '5' }]) },
	];
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::db_query = sub { return bless { rows => $rows }, 'FakeResult' };
	my $demotown = subs::weather_history_hourly('weather_station', 24, 'loc:demotown');
	is(scalar @{$demotown}, 1, 'one hour for the place');
	is($demotown->[0]{'temperature'}, 7.5, 'the place keeps its reading and the place-less house reading');
	is($demotown->[0]{'readings'}, 2, 'and not another place at the same moment');
	my $democity = subs::weather_history_hourly('weather_station', 24, 'loc:democity');
	is($democity->[0]{'temperature'}, 12.5, 'Demo City keeps its own reading and the place-less one');
	my $agg = subs::weather_history_aggregate($rows, { location => 'loc:democity' });
	my ($day) = @{ $agg->{'days'} };
	is($day->{'high'}, 20, 'the daily view reads only the place it was asked for');
	is($day->{'count'}, 2, 'with the place-less house reading as the second temperature');
}

# --- recorded precipitation folds into the day -------------------------------
{
	my $agg = subs::weather_history_aggregate([
		{ app => 'weather_station', timestamp => '1700000000000', measures => [
			{ ts => '1700000000000', precip_total => '2.5', precip_rate => '1.2', precip_prob => '40', precipitation => 'rain', uuid => 'p1' },
			{ ts => '1700000005000', precip_total => '1.5', precip_rate => '2.4', precip_prob => '60', precipitation => 'rain', uuid => 'p2' },
		] },
	]);
	my $day = $agg->{'days'}[0];
	is($day->{'precipitation_mm'}, 4, 'the day adds its precipitation totals');
	is($day->{'precipitation_rate'}, 2.4, 'the rate is the day peak');
	is($day->{'precipitation_prob'}, 60, 'and the chance of rain is its peak');
	is($day->{'precipitation'}, 'rain', 'the derived state is kept');
}

# --- space weather days read the measure rows -------------------------------
{
	my $now = 1794010000000;
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::clock_zone_house = sub { return 'UTC' };
	local *subs::db_query = sub {
		my ($query, @args) = @_;
		return bless { rows => [] }, 'FakeResult' unless ($query // '') =~ /app = 'space_weather'/;
		return bless { rows => [
			{ timestamp => $now - 2 * 86400000, measures => Mojo::JSON::encode_json([
				{ ts => $now - 2 * 86400000, kp => '4', kp_max_24h => '5', dst => '-18', dst_min => '-40', f107 => '112', sunspot_number => '60', uuid => 's1' },
			]) },
			{ timestamp => $now - 86400000, measures => Mojo::JSON::encode_json([
				{ ts => $now - 86400000, kp => 2.5, dst => -8, f107 => 110, uuid => 's2' },
			]) },
		] }, 'FakeResult';
	};
	local *subs::weather_day_key = sub { my $ts = shift; my @t = gmtime(int($ts / 1000)); sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]); };
	my $days = subs::weather_history_space_days($now - 3 * 86400000, $now);
	is(scalar @{$days}, 2, 'one row a day is kept');
	is($days->[0]{'kp'}, 4, 'Kp is read');
	is($days->[0]{'kp_max'}, 5, 'the 24-hour peak is read');
	is($days->[0]{'dst'}, -18, 'Dst is read');
	is($days->[0]{'sunspots'}, 60, 'the sunspot number is read');
	is($days->[1]{'f107'}, 110, 'F10.7 is read');
}

# --- the space chart's day is the person's day -----------------------------
{
	# 2026-11-24 04:30 UTC is still the evening of the 23rd in Eastern time.
	my $now = 1795494600000;
	local *subs::rightNow = sub { $now };
	local *subs::clock_zone_house = sub { return 'America/New_York' };
	local *subs::db_query = sub {
		my ($query) = @_;
		return bless { rows => [] }, 'FakeResult' unless ($query // '') =~ /app = 'space_weather'/;
		return bless { rows => [
			{ timestamp => $now, measures => Mojo::JSON::encode_json([ { ts => $now, kp => 3, uuid => 'late' } ]) },
		] }, 'FakeResult';
	};
	my $days = subs::weather_history_space_days($now - 86400000, $now + 86400000);
	is(scalar @{$days}, 1, 'the late reading is still one day');
	is($days->[0]{'date'}, '2026-11-23', 'a late-evening Eastern reading stays on the Eastern day');
}

# --- rainfall comes from Open-Meteo and is cached ----------------------------
{
	my $now = 1794010000000;
	my $saved;
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::cache_get = sub { undef };
	local *subs::cache_set = sub { $saved = $_[0]; 1 };
	local *subs::ui = sub { return defined $_[0] ? "$_[0]" : '' };
	local *subs::weather_http_get = sub {
		my ($url) = @_;
		if ($url =~ /archive-api/) {
			return { daily => { time => [ '2026-08-01' ], precipitation_sum => [ 4.2 ] } };
		}
		return { daily => {
			time => [ '2026-11-20', '2026-11-21', '2026-11-22' ],
			precipitation_sum => [ 0, 1.5, 3 ],
			precipitation_probability_max => [ 0, 55, 80 ],
			snowfall_sum => [ 0, 0.4, 2.0 ],
		} };
	};
	my $rain = subs::weather_history_precipitation_days(43, -81.9, '2026-11-20', '2026-11-22');
	is(scalar @{ $rain->{'days'} }, 3, 'three daily rainfall rows');
	is($rain->{'days'}[1]{'mm'}, 1.5, 'the millimetres are read');
	is($rain->{'days'}[2]{'prob'}, 80, 'the chance of rain is read');
	is($rain->{'days'}[1]{'snow_cm'}, 0.4, 'the snowfall is read');
	is($rain->{'days'}[2]{'snow_cm'}, 2, 'in centimetres');
	like($rain->{'snow_note'}, qr/centimetres/, 'the snow note names the unit');
	like($rain->{'note'}, qr/Open-Meteo/, 'the note names the source');
	ok($saved && $saved->{'context'} eq 'precipitation', 'the answer is cached');
	my $long = subs::weather_history_precipitation_days(43, -81.9, '2026-08-01', '2026-11-22');
	is($long->{'days'}[0]{'mm'}, 4.2, 'a long range uses the archive');
}

# --- the radar and the new charts are wired --------------------------------
{
	my $page = read_file("$root/templates/apps/weather.html.ep");
	like($page, qr/data-tab="radar"/, 'the Weather app has a Radar tab');
	like($page, qr{apps/weather/radar}, 'the page includes the radar panel');
	like($page, qr/id="weather_radar_panel"/, 'the radar panel is its own tab panel');
	my $history_template = read_file("$root/templates/apps/weather/history.html.ep");
	like($history_template, qr/weather_history_precip_chart/, 'the history panel has a rainfall chart');
	like($history_template, qr/weather_history_snow_chart/, 'and a snowfall chart');
	like($history_template, qr/weather_history_space_chart/, 'and a space weather chart');
	my $history_js = read_file("$root/public/js/manager/weather_history.js");
	like($history_js, qr/function weatherHistorySnowChart/, 'the snowfall chart has its own draw function');
	unlike($history_template, qr{apps/weather/radar}, 'the radar left the history panel');
	my $radar_template = read_file("$root/templates/apps/weather/radar.html.ep");
	like($radar_template, qr/id="weather_radar_card"/, 'the radar card fills its tab');
	like($radar_template, qr/id="weather_radar_canvas"/, 'the radar panel has a map canvas');
	like($radar_template, qr/id="weather_radar_layers"/, 'and a row of layer switches');
	foreach my $layer (qw(precipitation clouds winds magnetic smoke temperature snow)) {
		like($radar_template, qr/data-layer="$layer"/, "the $layer layer can be switched");
	}
	like($radar_template, qr/id="weather_radar_basemap"/, 'the radar has a map dropdown');
	like($radar_template, qr/id="weather_radar_time"/, 'the radar has a time slider under the map');
	like($radar_template, qr/id="weather_radar_play"/, 'and a play control');
	my $style = read_file("$root/templates/apps/weather/style.html.ep");
	like($style, qr/#weather_radar_layers[^}]*overflow-x:\s*auto/s, 'the layer row scrolls sideways');
	like($style, qr/#weather_radar_timeline[^}]*display:\s*flex/s, 'the time slider shares a row');
	like($style, qr/#weather_radar_panel[^}]*display:\s*flex/s, 'the radar panel is a column');
	my $radar_js = read_file("$root/public/js/manager/weather_radar.js");
	like($radar_js, qr/jawnosMap\.create/, 'the radar uses the Travel canvas map');
	like($radar_js, qr/setProvider/, 'and its provider picker');
	like($radar_js, qr/RainViewer/, 'precipitation comes from RainViewer');
	like($radar_js, qr/gibs\.earthdata\.nasa\.gov/, 'the satellite layers come from NASA GIBS');
	like($radar_js, qr/ovation_aurora_latest/, 'the magnetic layer is the aurora grid');
	like($radar_js, qr/open-meteo/, 'the wind layer uses Open-Meteo');
	like($radar_js, qr/weatherRadarTimeline/, 'the radar keeps the published frames as a timeline');
	like($radar_js, qr/weatherRadarFrameSelect/, 'and can show any one of them');
	like($radar_js, qr/nowcast/, 'the forecast side is the nowcast the source publishes');
	like($radar_js, qr/weatherRadarStopPlay/, 'play can be stopped');
	like($radar_js, qr{/manager/weather/radar_frames}, 'the recorded archive is read from the house');
	like($radar_js, qr{/manager/weather/radar_forecast}, 'and the model forecast is its own request');
	like($radar_js, qr/weatherRadarDrawModel/, 'the model field has its own draw');
	like($radar_js, qr/weatherRadarFrames\.local/, 'recorded frames use the house tiles');
	like($radar_js, qr/provider === 'none'/, 'Travel set to no map falls back to a tile service');
	like($radar_js, qr/showing OpenStreetMap here/, 'and says so rather than leaving a white box');
	my $history_js = read_file("$root/public/js/manager/weather_history.js");
	like($history_js, qr/weatherHistoryPrecipChart/, 'the history draws rainfall');
	like($history_js, qr/weatherHistoryPrecipLoad/, 'and asks for it separately from the days');
	like($history_js, qr/weatherHistorySpaceChart/, 'and space weather');
	like($history_js, qr/lat:\s*lat,\s*lon:\s*lon/, 'the rainfall request carries the coordinate');
	my $configure_template = read_file("$root/templates/configure/weather_setting_list.html.ep");
	like($configure_template, qr/radar_record/, 'Plat has a radar recording switch');
	like($configure_template, qr/radar_hours/, 'a retention choice');
	like($configure_template, qr/radar_forecast/, 'a model forecast switch');
	like($configure_template, qr/radar_forecast_hours/, 'and a forecast length');
	my $configure_js = read_file("$root/public/js/manager/configure/13_weather.js");
	like($configure_js, qr/weather_setting/, 'the Weather pill saves its settings');
	like($configure_js, qr{/manager/weather/radar_frames}, 'and can refresh the archive status');
}

# --- the radar archive and model forecast -----------------------------------
{
	my ($tiles, $n) = subs::weather_radar_tile_window(43, -81.9, 7, 5);
	is($n, 128, 'a zoom-seven window has 128 tiles across');
	is(scalar @{$tiles}, 25, 'five across is twenty-five tiles');
	my $inside = grep { $_->[0] >= 0 && $_->[0] < $n && $_->[1] >= 0 && $_->[1] < $n } @{$tiles};
	is($inside, 25, 'every tile is inside the world');
}

{
	my $saved;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		my $s = $q->{'setting'} || '';
		return 'on' if $s eq 'radar_forecast' || $s eq 'radar_record';
		return '72' if $s eq 'radar_forecast_hours';
		return '24' if $s eq 'radar_hours';
		return '';
	};
	local *subs::cache_get = sub { undef };
	local *subs::cache_set = sub { $saved = $_[1]; 1 };
	local *subs::rightNow = sub { 1794010000000 };
	local *subs::weather_http_get = sub {
		my @locations;
		for my $p (0 .. 288) {
			my @values = (0) x 72;
			$values[0] = $p == 0 ? 1.5 : 0.5;
			push @locations, { hourly => {
				time => [ map { sprintf('2026-11-24T%02d:00', $_ % 24) } (0 .. 71) ],
				precipitation => \@values,
			} };
		}
		return \@locations;
	};
	my $grid = subs::weather_radar_forecast_grid({ lat => 43, lon => -81.9 });
	is($grid->{'cols'}, 17, 'the model grid is seventeen by seventeen');
	is($grid->{'rows'}, 17, 'and the same across');
	is(scalar @{ $grid->{'frames'} }, 72, 'the forecast carries seventy-two hourly frames');
	is($grid->{'max'}, 1.5, 'the highest model rate is kept');
	is($grid->{'frames'}[0]{'values'}[0], 1.5, 'the first grid point is the first value');
	is($grid->{'frames'}[0]{'values'}[1], 0.5, 'the next point keeps its own value');
	ok($saved && $saved->{'source'} eq 'Open-Meteo', 'the grid is cached');
}

{
	my $dir = tempdir(CLEANUP => 1);
	my $saved;
	my $now = 1794010000000;
	my $old = int($now / 1000) - 23 * 3600;
	my $new = int($now / 1000) - 22 * 3600;
	my $feed = {
		host => 'https://tilecache.rainviewer.com',
		radar => {
			past => [
				{ time => $old, path => '/v2/radar/old' },
				{ time => $new, path => '/v2/radar/new' },
			],
			nowcast => [],
		},
	};
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		my $s = $q->{'setting'} || '';
		return 'on' if $s eq 'radar_record';
		return '24' if $s eq 'radar_hours';
		return '';
	};
	local *subs::device_setter = sub { 'computer' };
	local *subs::weather_home_plate = sub { { lat => 43, lon => -81.9 } };
	local *subs::weather_http_get = sub { $feed };
	local *subs::weather_radar_image_bytes = sub { 'PNG' };
	local *subs::cache_get = sub { {} };
	local *subs::cache_set = sub { $saved = $_[1]; 1 };
	local *subs::rightNow = sub { $now };
	my $first = subs::weather_radar_record_tick({ dir => $dir });
	is($first->{'added'}, 2, 'both unseen frames are recorded');
	is($first->{'frames'}, 2, 'the manifest keeps both');
	ok(-d "$dir/$old/7", 'a frame is a directory of tiles');
	ok($saved && $saved->{'frames'} && scalar @{ $saved->{'frames'} } == 2, 'the manifest is cached');

	# A later tick sees the old frames and prunes the one past the retention.
	my $later = $now + 25 * 60 * 60 * 1000;
	$feed->{'radar'}{'past'} = [ { time => int($later / 1000), path => '/v2/radar/fresh' } ];
	local *subs::cache_get = sub { $saved };
	local *subs::rightNow = sub { $later };
	my $second = subs::weather_radar_record_tick({ dir => $dir });
	is($second->{'frames'}, 1, 'only the fresh frame survives the retention');
	ok(!-d "$dir/$old", 'an old frame directory is removed');

	local *subs::device_setter = sub { 'mobile' };
	my $handheld = subs::weather_radar_record_tick({ dir => $dir });
	like($handheld->{'skipped'}, qr/handheld/, 'a phone does not fill its storage with the archive');
}

{
	no warnings 'redefine';
	local *subs::cache_get = sub {
		return {
			frames => [ { time => 1794009000, local => 1, bytes => 100 } ],
			z => 7, bytes => 100, at => 1794010000000,
		};
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		my $s = $q->{'setting'} || '';
		return 'on' if $s eq 'radar_record' || $s eq 'radar_forecast';
		return '72' if $s eq 'radar_forecast_hours';
		return '24' if $s eq 'radar_hours';
		return '';
	};
	local *subs::device_setter = sub { 'computer' };
	my $state = subs::weather_radar_archive_state();
	is(scalar @{ $state->{'frames'} }, 1, 'the archive state lists the recorded frame');
	is($state->{'frames'}[0]{'local'}, 1, 'and marks it local');
	is($state->{'z'}, 7, 'at the recorded zoom');
	is($state->{'recorder'}, 1, 'and says this machine keeps the archive');
}

# --- wiring ------------------------------------------------------------------
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::WeatherHistory' for qw\([^)]*weather_history_build/, 'the history module is mapped');
like($loader, qr/weather_history_source_label/, 'the source naming is mapped');
like($loader, qr/JawnOS::Domain::Weather' for qw\([^)]*weather_daily_merge/, 'the daily merge is mapped');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_weather.pm");
	like($controller, qr/sub action_52322\b/, 'the history route action exists');
	like($controller, qr/sub action_52332\b/, 'the rainfall route action exists');
	like($controller, qr/sub action_52333\b/, 'the radar archive route action exists');
	like($controller, qr/sub action_52334\b/, 'the model forecast route action exists');
like($controller, qr/sub action_52013\b/, 'the backfill route action exists');
like($controller, qr/sub action_52014\b/, 'the accuracy route action exists');
my $routes = read_file("$root/lib/JawnOS/Routes/manager_weather.pm");
	like($routes, qr{/manager/weather/history}, 'the history route is registered');
	like($routes, qr{/manager/weather/precipitation}, 'the rainfall route is registered');
	like($routes, qr{/manager/weather/radar_frames}, 'the radar archive route is registered');
	like($routes, qr{/manager/weather/radar_forecast}, 'the model forecast route is registered');
like($routes, qr{/manager/weather/backfill}, 'the backfill route is registered');
like($routes, qr{/manager/weather/accuracy}, 'the accuracy route is registered');
my $template = read_file("$root/templates/apps/weather.html.ep");
like($template, qr{apps/weather/history}, 'the page includes the history panel');
like($template, qr{apps/weather/accuracy}, 'and the accuracy panel');
my $history_template = read_file("$root/templates/apps/weather/history.html.ep");
like($history_template, qr/weather_history_backfill/, 'the Backfill history button exists');
my $js = read_file("$root/public/js/manager/weather_history.js");
like($js, qr/function weatherHistoryLoad/, 'the history loads');
like($js, qr/function weatherAccuracyRender/, 'the accuracy renders');
like($js, qr/weatherHistoryChart/, 'the chart is drawn');
like($js, qr/show_city/, 'the source list can hide the separate city');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr{The History tab reads}, 'the help topic explains history');
like($help, qr{The Accuracy tab compares}, 'and the accuracy comparison');
like($help, qr{The Radar tab}, 'and the radar tab');
like($loader, qr/JawnOS::Domain::WeatherRadar' for qw\([^)]*weather_radar_record_tick/, 'the radar module is mapped');
my $defaults = read_file("$root/perl/gb/01_state_and_defaults.pl");
like($defaults, qr/'weather_radar'\s*=>/, 'the radar recorder has a scheduled slot');
my $jobs = read_file("$root/perl/utility_jobs.pl");
like($jobs, qr/weather_radar_record_tick/, 'and the utility attaches it');

done_testing();
