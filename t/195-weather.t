# tests-for: lib/JawnOS/Domain/Weather.pm lib/JawnOS/Domain/WeatherHistory.pm lib/JawnOS/Domain/WeatherAutomation.pm lib/JawnOS/Controller/manager_weather.pm lib/JawnOS/Routes/manager_weather.pm lib/JawnOS/Manager/Core1_tables_hooks.pm lib/JawnOS/Manager/Part15.pm templates/apps/weather.html.ep templates/apps/weather/style.html.ep templates/apps/weather/automations.html.ep templates/apps/weather/map.html.ep templates/apps/weather/radar.html.ep public/js/manager/weather.js public/js/manager/weather_history.js public/js/manager/weather_automation.js public/js/manager/weather_map.js public/js/manager/weather_radar.js public/js/manager/weather_sources.js public/js/manager/mapengine/01_engine.js perl/utility_jobs.pl
# suite: slots 2
# covers:    The Weather app's pure parsers for Environment Canada and Open-Meteo,
#            the country-to-provider choice, and the app's route/menu/help wiring.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use Mojo::JSON;
use DBI;
use Time::Piece;
use Time::Local qw(timegm);
use File::Temp qw(tempdir);
use IO::Socket::INET;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Weather.pm";
require "$root/lib/JawnOS/Domain/WeatherHistory.pm";
require "$root/lib/JawnOS/Domain/Format.pm";
require "$root/lib/JawnOS/Domain/WeatherAutomation.pm";
require "$root/lib/JawnOS/Domain/Crypt.pm";
require "$root/lib/JawnOS/Domain/Device2.pm";
require "$root/lib/JawnOS/Manager/Part15.pm";

# The domain layer reads its user-facing labels through subs::ui, which the real
# manager answers from language.pl. This test only needs the English it passes in.
no warnings 'redefine';
*subs::ui = sub { return defined $_[0] ? "$_[0]" : ''; };

# --- Environment Canada: the nested {value}{en} shape ------------------------
my $ec = {
	properties => {
		lastUpdated => '2026-11-06T16:02:03Z',
		name => { en => 'Sample City', fr => 'Sample City' },
		region => { en => 'Sample Region', fr => 'Sample Region' },
		currentConditions => {
			temperature => { value => { en => 7.9 } },
			relativeHumidity => { value => { en => 82 } },
			wind => {
				speed => { value => { en => 15 } },
				direction => { value => { en => 'WNW' } },
				gust => { value => { en => 30 } },
			},
			pressure => { units => { en => 'kPa' }, value => { en => 101.2 } },
			dewpoint => { value => { en => 5 } },
			windChill => { value => { en => 6 } },
			condition => { en => 'Cloudy' },
			timestamp => { en => '2026-11-06T16:00:00Z' },
			iconCode => { value => 4, url => 'https://weather.gc.ca/weathericons/04.gif' },
			station => { value => { en => 'YKF' } },
		},
		hourlyForecastGroup => {
			hourlyForecasts => [{
				timestamp => '2026-11-06T17:00:00Z',
				temperature => { value => { en => 8 } },
				condition => { en => 'Cloudy' },
				iconCode => { value => 4 },
				lop => { value => { en => 30 } },
				wind => { speed => { value => { en => 10 } }, direction => { value => { en => 'W' } } },
			}],
		},
		forecastGroup => {
			forecasts => [{
				period => { textForecastName => { en => 'Today' } },
				temperatures => { temperature => [
					{ class => { en => 'high' }, value => { en => 10 } },
					{ class => { en => 'low' }, value => { en => 2 } },
				] },
				abbreviatedForecast => {
					textSummary => { en => 'Cloudy with 40 percent chance of showers' },
					icon => { value => 6 },
				},
				cloudPrecip => { en => 'Cloudy with 40 percent chance of showers.' },
				winds => { periods => [{ speed => { value => { en => 20 } }, bearing => { value => { en => 270 } } }] },
			}],
		},
		warnings => [],
	},
};

my $out = subs::weather_ec_normalize($ec);
is($out->{'provider'}, 'ec', 'EC keeps its provider');
is($out->{'location_name'}, 'Sample City', 'EC names the nearest city');
is($out->{'current'}{'temperature'}, 7.9, 'EC reads the nested temperature');
is($out->{'current'}{'feels_like'}, 6, 'EC reads the wind chill as feels-like');
is($out->{'current'}{'wind_direction'}, 'WNW', 'EC keeps the wind direction word');
is($out->{'current'}{'high'}, 10, 'EC reads the high');
is($out->{'current'}{'low'}, 2, 'EC reads the low');
is(scalar @{$out->{'hourly'}}, 1, 'EC reads hourly periods');
is($out->{'hourly'}[0]{'precip_prob'}, 30, 'EC reads the hourly precipitation probability');
is(scalar @{$out->{'daily'}}, 1, 'EC reads daily periods');
is($out->{'daily'}[0]{'precip_prob'}, 40, 'EC reads the chance from the forecast text');
is($out->{'daily'}[0]{'wind_direction'}, 'W', 'EC turns the forecast bearing into a compass point');

# --- EC warnings: the headline is the description, the body is the link ------
{
	my $warn = {
		properties => {
			name => { en => 'Demo Shores' },
			region => { en => 'Demo Park - Sample County' },
			currentConditions => {},
			hourlyForecastGroup => { hourlyForecasts => [] },
			forecastGroup => { forecasts => [] },
			warnings => [{
				description => { en => 'SPECIAL WEATHER STATEMENT' },
				type => { en => 'statement' },
				url => { en => 'https://weather.gc.ca/warnings/report_e.html?onrm47' },
				eventIssue => { en => '2026-11-13T15:32:53Z' },
				expiryTime => { en => '2026-11-14T07:32:53Z' },
			}],
		},
	};
	my $got = subs::weather_ec_normalize($warn);
	is($got->{'alerts'}[0]{'title'}, 'Special Weather Statement', 'the headline is the alert title, formatted');
	is($got->{'alerts'}[0]{'text'}, '', 'the duplicate headline is not repeated as body text');
	is($got->{'alerts'}[0]{'url'}, 'https://weather.gc.ca/warnings/report_e.html?onrm47', 'the alert keeps the report link');
	is($got->{'alerts'}[0]{'region'}, 'Demo Park - Sample County', 'and names its region');
	is($got->{'alerts'}[0]{'issued_at'}, 1794583973000, 'the issue time is kept');
	is($got->{'alerts'}[0]{'expires_at'}, 1794641573000, 'the expiry time is kept');
}

# --- the report page carries the body and the areas ---------------------------
{
	my $html = '<div id="abc"><p><strong>Special Weather Statement</strong></p><p class="pre-wrap">Winter weather travel statement in effect.

What:
Localized snowfall.</p><p><strong>In effect for:</strong></p><ul><li>Demo Park - Sample County</li></ul></div>';
	my $report = subs::weather_alert_report_parse($html, 'https://weather.gc.ca/warnings/report_e.html?onrm47#abc');
	is($report->{'body'}, "Winter weather travel statement in effect.\n\nWhat:\nLocalized snowfall.", 'the report body is read from the linked page');
	is_deeply($report->{'areas'}, ['Demo Park - Sample County'], 'and the areas it is in effect for');
	my $no_frag = subs::weather_alert_report_parse($html, 'https://weather.gc.ca/warnings/report_e.html?onrm47');
	is($no_frag->{'body'}, $report->{'body'}, 'without a fragment the first report block is used');
	is(subs::weather_alert_report_parse('<div id="x"></div>', 'https://x/#x'), undef, 'a block with no body is not a report');
}

{
	no warnings 'redefine';
	local *subs::weather_alert_report = sub {
		return { body => "Line one\nLine two", areas => ['Demo Town'] };
	};
	my $w = { alerts => [ { title => 'Special Weather Statement', url => 'https://example.test/report' } ] };
	subs::weather_alert_enrich($w);
	is($w->{'alerts'}[0]{'text'}, "Line one\nLine two", 'the report body fills the alert');
	is_deeply($w->{'alerts'}[0]{'areas'}, ['Demo Town'], 'and the areas');
}

# --- Open-Meteo: plain numbers and parallel arrays ---------------------------
my $om = {
	timezone => 'America/Toronto',
	current => {
		time => '2026-11-06T11:45',
		temperature_2m => 8.7,
		relative_humidity_2m => 80,
		apparent_temperature => 7,
		weather_code => 3,
		wind_speed_10m => 11.2,
		wind_direction_10m => 270,
		wind_gusts_10m => 20,
		pressure_msl => 1012,
		dew_point_2m => 5,
		precipitation => 0,
		cloud_cover => 90,
	},
	hourly => {
		time => [ '2026-11-06T11:00', '2026-11-06T12:00' ],
		temperature_2m => [ 8, 9 ],
		weather_code => [ 3, 61 ],
		precipitation_probability => [ 10, 20 ],
		wind_speed_10m => [ 10, 11 ],
		wind_direction_10m => [ 270, 280 ],
	},
	daily => {
		time => [ '2026-11-06', '2026-11-07' ],
		weather_code => [ 3, 61 ],
		temperature_2m_max => [ 11, 7 ],
		temperature_2m_min => [ 4, 1 ],
		precipitation_probability_max => [ 30, 80 ],
		wind_speed_10m_max => [ 15, 20 ],
		uv_index_max => [ 2, 1 ],
		sunrise => [ '2026-11-06T07:00', '2026-11-07T07:01' ],
		sunset => [ '2026-11-06T17:00', '2026-11-07T16:59' ],
	},
};
my $mo = subs::weather_openmeteo_normalize($om);
is($mo->{'provider'}, 'openmeteo', 'Open-Meteo keeps its provider');
is($mo->{'current'}{'temperature'}, 8.7, 'Open-Meteo reads the current temperature');
is($mo->{'current'}{'wind_direction'}, 'W', 'Open-Meteo turns degrees into a compass point');
is($mo->{'current'}{'condition'}, 'Overcast', 'Open-Meteo maps the WMO code to words');
is($mo->{'current'}{'glyph'}, '☁️', 'Open-Meteo maps the WMO code to a glyph');
is(scalar @{$mo->{'hourly'}}, 2, 'Open-Meteo reads the hourly arrays');
is(scalar @{$mo->{'daily'}}, 2, 'Open-Meteo reads the daily arrays');
is($mo->{'daily'}[0]{'high'}, 11, 'Open-Meteo reads the high');

# --- a stamped hour is an instant, whichever clock wrote it ------------------
{
	my $utc = timegm(0, 0, 19, 16, 10, 2026) * 1000;
	is(subs::weather_iso_epoch('2026-11-16T19:00:00Z'), $utc, 'a Z stamp is UTC');
	is(subs::weather_iso_epoch('2026-11-16T14:00:00-05:00'), $utc, 'a negative offset is read back to the same instant');
	is(subs::weather_iso_epoch('2026-11-17T00:00:00+05:00'), $utc, 'and a positive one too');
	is(subs::weather_iso_epoch('2026-11-16T19:00:00.000Z'), $utc, 'fractional seconds do not hide the zone');
	is(subs::weather_iso_epoch('2026-11-16T19:00:00'), $utc, 'a stamp with no zone keeps the house clock');
}
{
	my $omos = {
		utc_offset_seconds => -18000,
		hourly => { time => [ '2026-11-06T11:00' ], temperature_2m => [8] },
		current => { time => '2026-11-06T11:45' },
	};
	my $m = subs::weather_openmeteo_normalize($omos);
	is($m->{'hourly'}[0]{'time'}, timegm(0, 0, 16, 6, 10, 2026) * 1000, 'Open-Meteo local hours get an epoch');
	is($m->{'current'}{'observed_at'}, timegm(0, 45, 16, 6, 10, 2026) * 1000, 'and the current reading too');
}

# --- a cached payload without hourly periods is not trusted -------------------
{
	my %store;
	my $now = Time::Piece::gmtime()->epoch * 1000;
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::cache_get = sub {
		my ($q) = @_;
		return $store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') };
	};
	local *subs::cache_set = sub {
		my ($q, $value) = @_;
		$store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') } = $value;
		return 1;
	};
	# The Weather app once cached an EC city page before it read the hourly
	# periods, so the strip stayed empty for the whole cache window.
	$store{'weather|forecast|44.10_-80.10_ec'} = {
		fetched_at => $now, provider => 'ec',
		current => {}, hourly => [], daily => [],
	};
	my $ec_live = Mojo::JSON::decode_json(Mojo::JSON::encode_json($ec));
	$ec_live->{'properties'}{'lastUpdated'} = Time::Piece::gmtime()->strftime('%Y-%m-%dT%H:%M:%SZ');
	push @{ $ec_live->{'properties'}{'forecastGroup'}{'forecasts'} }, {
		period => { textForecastName => { en => 'Tomorrow' } },
		temperatures => { temperature => [
			{ class => { en => 'high' }, value => { en => 6 } },
			{ class => { en => 'low' }, value => { en => 0 } },
		] },
		abbreviatedForecast => { textSummary => { en => 'Rain' }, icon => { value => 12 } },
		cloudPrecip => { en => 'Rain.' },
	};
	my %seen_url;
	local *subs::weather_http_get = sub {
		my ($url) = @_;
		$seen_url{$url}++;
		if ($url =~ m{/items\?}) {
			return ({ features => [ {
				geometry => { coordinates => [-80.10, 44.10] },
				properties => { identifier => 'on-82', name => 'Sample City', region => 'Sample Region' },
			} ] }, undef);
		}
		return ($ec_live, undef) if $url =~ m{/items/on-82\?};
		return (undef, 'unexpected URL');
	};
	my $fetched = subs::weather_fetch(44.10, -80.10, {});
	is($fetched->{'error'}, undef, 'the fetch answers');
	is(scalar @{ $fetched->{'hourly'} || [] }, 1, 'a cached payload with no hourly periods is fetched again');
	is(scalar @{ $fetched->{'daily'} || [] }, 2, 'day and night merge into one calendar day');
	my $tomorrow = &subs::weather_day_key($now + 86400000);
	my $snap = $store{'weather|forecast_history|44.10_-80.10'} || {};
	ok($snap->{$tomorrow}{1}, 'the forecast is kept for the day it is about');
	is($snap->{$tomorrow}{1}{'high'}, 6, 'the snapshot keeps the forecast high');
	ok($store{'weather|forecast|44.10_-80.10_ec'}{'fetched_at'}, 'the fresh answer is cached');
	ok(!$snap->{ &subs::weather_day_key($now) }, 'today has no lead time to score');
}

# --- the last kept reading is drawn at once, without a provider call ---------
{
	my %store;
	my $now = Time::Piece::gmtime()->epoch * 1000;
	my $calls = 0;
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::cache_get = sub {
		my ($q) = @_;
		return $store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') };
	};
	local *subs::cache_set = sub {
		my ($q, $value) = @_;
		$store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') } = $value;
		return 1;
	};
	local *subs::weather_http_get = sub { $calls++; return (undef, 'no network follows a peek'); };
	# Two hours past the ten-minute cache, the forecast the hourly pass kept
	# is still the last reading for the place.
	$store{'weather|forecast|51.50_-0.10_openmeteo'} = {
		fetched_at => $now - 2 * 3600000, provider => 'openmeteo',
		current => { temperature => 8 }, hourly => [], daily => [],
	};
	my $kept = subs::weather_cached_forecast(51.5, -0.1, {});
	ok($kept && $kept->{'stale'}, 'a forecast past the ten-minute cache is kept as the last reading');
	is($kept->{'current'}{'temperature'}, 8, 'and it carries the last temperature');
	is($kept->{'stale_at'}, $now - 2 * 3600000, 'and says when it was fetched');
	my $peek = subs::weather_fetch(51.5, -0.1, { cached_only => 1, source => { mode => 'openmeteo' } });
	ok($peek && $peek->{'stale'}, 'a cached-only fetch answers from the cache alone');
	is($calls, 0, 'and no provider is asked for either');
	$store{'weather|forecast|51.50_-0.10_openmeteo'}{'fetched_at'} = $now - 13 * 3600000;
	ok(!subs::weather_cached_forecast(51.5, -0.1, {}), 'a forecast older than twelve hours is not shown as the last reading');
	my $miss = subs::weather_fetch(51.5, -0.1, { cached_only => 1, source => { mode => 'openmeteo' } });
	ok($miss->{'error'}, 'a cached-only fetch with nothing kept says so');
	is($calls, 0, 'and still asks nobody');
	$store{'weather|forecast|44.10_-80.10_ec'} = {
		fetched_at => $now - 3600000, provider => 'ec',
		current => { temperature => 3 }, hourly => [], daily => [],
	};
	ok(!subs::weather_cached_forecast(44.10, -80.10, { provider => 'ec' }), 'an untrusted cached payload is not served as the last reading');

	ok(subs::weather_last_data_save('loc:demo', {
		fetched_at => $now, provider => 'ec', stale => 1,
		current => { temperature => 5 }, hourly => [ { temperature => 6 } ],
	}), 'the last answer for a place is kept');
	my $last = subs::weather_last_data_get('loc:demo');
	ok($last && $last->{'stale'}, 'and it is handed back marked stale');
	is($last->{'current'}{'temperature'}, 5, 'with the reading it kept');
	$last->{'stale_at'} = 0;
	is(subs::weather_last_data_get('loc:demo')->{'stale_at'}, $now, 'the kept copy is not the copy handed out');
	ok(!subs::weather_last_data_save('loc:demo', { fetched_at => $now, error => 'x', current => {} }), 'a failed answer is not kept as the last reading');
	ok(!subs::weather_last_data_save('loc:demo', { fetched_at => $now, current => undef }), 'an answer with no reading is not kept either');
	subs::weather_last_data_save('loc:old', { fetched_at => $now - 13 * 3600000, current => { temperature => 1 } });
	ok(!subs::weather_last_data_get('loc:old'), 'a last answer older than twelve hours is not drawn');
	ok(!subs::weather_last_data_get('loc:never-seen'), 'a place never read has no last reading to draw');
}

# --- provider choice ---------------------------------------------------------
is(subs::weather_provider_default(44.1, -80.1), 'ec', 'Canada uses Environment Canada');
is(subs::weather_provider_default(40.7, -74.0), 'nws', 'the US uses the National Weather Service');
is(subs::weather_provider_default(51.5, -0.1), 'openmeteo', 'elsewhere uses Open-Meteo');
is(subs::weather_provider_for(51.5, -0.1, 'ec'), 'ec', 'an explicit provider wins');

# --- small pure helpers ------------------------------------------------------
is(subs::weather_compass(0), 'N', '0 degrees is north');
is(subs::weather_compass(180), 'S', '180 degrees is south');
is(subs::weather_wmo_text(0), 'Clear sky', 'WMO 0 is clear');
is(subs::weather_wmo_text(95), 'Thunderstorm', 'WMO 95 is a thunderstorm');
cmp_ok(subs::weather_distance_km(44.10, -80.10, 45.20, -80.20), '>', 50, 'Sample City to Far City is a real distance');
cmp_ok(subs::weather_distance_km(44.10, -80.10, 45.20, -80.20), '<', 150, 'and not an absurd one');

# --- the fix list reads the real schema --------------------------------------
# weather_device_fixes joined remote_machines on a column the table does not
# have, so every caller's eval saw an empty list and the scheduled observer
# said "no fix" without a word. Run the query against schema.sql itself.
{
	my $sql = read_file("$root/database/schema.sql");
	my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '',
		{ RaiseError => 1, PrintError => 0 });
	$dbh->do($_) for grep { /\S/ } split /;[ \t]*\n/, $sql;
	$dbh->do("insert into continent (signatorial, type, latitude, longitude, accuracy, server_time) values ('sig-one', 'temporary', '44.10', '-80.10', '5', '1794000000000')");
	$dbh->do("insert into remote_machines (signatorial, hostname) values ('sig-one', 'table')");
	no warnings 'redefine';
	local *subs::db_query = sub {
		my ($query, @bind) = @_;
		my $sth = $dbh->prepare($query);
		$sth->execute(@bind);
		return bless { rows => $sth->fetchall_arrayref({}) }, 'FakeResult';
	};
	local *subs::signatorial_designer = sub { 'me' };
	local *subs::rightNow = sub { 1794000100000 };
	my $fixes = subs::weather_device_fixes(24 * 60 * 60 * 1000);
	is(scalar @{$fixes}, 1, 'a GPS fix joins the machine that sent it');
	is($fixes->[0]{'label'}, 'table', 'the machine name labels the fix');
}

{
	package FakeResult;
	sub hashes { return $_[0]->{'rows'} }
}

# --- the app is wired into the menu, routes and help ------------------------
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::Weather' for qw\([^)]*weather_fetch/, 'the domain loader maps weather_fetch');
like($loader, qr/JawnOS::Domain::Weather' for qw\([^)]*weather_device_fixes/, 'and the GPS helper');
like($loader, qr/weather_cached_forecast weather_last_data_get weather_last_data_save/, 'and the last-reading helpers the page peeks at');

my $route_index = read_file("$root/lib/JawnOS/Routes.pm");
like($route_index, qr/\bmanager_weather\b/, 'the route group is registered');
my $routes = read_file("$root/lib/JawnOS/Routes/manager_weather.pm");
like($routes, qr{/manager/weather\b}, 'the page route exists');
like($routes, qr{/manager/weather/data\b}, 'the data route exists');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_weather.pm");
like($controller, qr/sub action_52320\b/, 'the page action exists');
like($controller, qr/sub action_52321\b/, 'the data action exists');
like($controller, qr/weather_last_data_get/, 'the data route reads the last reading kept for a place');
like($controller, qr/weather_last_data_save/, 'and keeps each fresh answer as that reading');
like($controller, qr/cached_only/, 'the peek asks the cache alone, with no provider call');
my $weather_js = read_file("$root/public/js/manager/weather.js");
like($weather_js, qr/cached:\s*1/, 'opening the page peeks at the last reading before asking again');
like($weather_js, qr/Last reading/, 'the peeked card says it is the last reading');
like($weather_js, qr/weather_stale/, 'and is drawn dimmed until the fresh answer lands');
like(read_file("$root/templates/apps/weather/style.html.ep"), qr/#weather_now\.weather_stale/, 'the stale card has its dimmed style');
like(read_file("$root/perl/help/topics_apps.pl"), qr/Last reading with the time it was updated/, 'the help topic explains the last reading shown while the fresh one loads');

my $known = read_file("$root/perl/gb/02_labels_and_collectives.pl");
like($known, qr/weather\s*=>\s*\{\s*icon/, 'the app has an icon entry');
my $menu = read_file("$root/templates/start_menu/start_menu.html.ep");
like($menu, qr/id="weather_toggle"/, 'the start menu has a Weather tile');
my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like($core, qr{/js/manager/weather\.js}, 'the lazy app loads its JavaScript');
like($core, qr/weather_toggle\s*=>\s*'weather'/, 'the tile is bound to the app');
like($core, qr/weather\s*=>\s*\[qw\(weatherMaker\)\]/, 'the entry function is stubbed');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/\$topic\{'weather'\}\s*=\s*\{/, 'the help topic exists');
like($help, qr/app\s*=>\s*'weather'/, 'the topic names the app');
like($help, qr/automations\.html\.ep/, 'the help topic claims the Automations tab');
like($help, qr/map\.html\.ep/, 'the help topic claims the location map');
like($help, qr/Measurement automations/, 'the help topic explains measurement rules');
like($help, qr/1 day \(hourly\)/, 'the help topic explains the hourly day');

# --- weather automations -----------------------------------------------------
my $source_am = {
	condition => {
		type => 'text',
		value => 'cloudy',
		cm => [
			{ uuid => 'rule-rain', type => 'match', match => 'Rain', app => 'raining', action => 'start' },
			{ uuid => 'rule-fog', type => 'match', match => 'fog', app => 'foggy', action => 'start' },
			{ uuid => 'rule-snow', type => 'match', match => 'snow', app => 'snowing', action => 'start' },
			{ uuid => 'blank', type => '', match => '', app => '', action => '' },
		],
	},
};
my $source_json = Mojo::JSON::encode_json($source_am);

my $rules = subs::weather_automation_rules($source_am);
is(scalar @{$rules}, 3, 'the blank configure row is not a rule');
is($rules->[0]{'uuid'}, 'rule-rain', 'rules keep their uuid');

my $clean = subs::weather_automation_normalize({ uuid => 'rule-clean', match => ' Rain ', app => 'Raining', action => '' });
is($clean->{'match'}, 'rain', 'a match is trimmed and read as the stored state');
is($clean->{'app'}, 'raining', 'an app name is unformatted');
is($clean->{'action'}, 'start', 'an empty action starts the app');
ok(!subs::weather_automation_normalize({ match => 'rain', app => '' }), 'a rule without an app is refused');
is(subs::weather_automation_normalize({ uuid => 'rule-words', match => 'light rain', app => 'raining' })->{'match'}, 'light_rain', 'a two-word match reads as the stored state');
is(subs::weather_automation_normalize({ uuid => 'rule-place', match => 'rain', app => 'raining', location => 'loc:cottage' })->{'location'}, 'loc:cottage', 'a condition rule can name its place');
is(subs::weather_automation_normalize({ uuid => 'rule-place', match => 'rain', app => 'raining', location => 'browser' })->{'location'}, '', 'a place that is not a device or a saved point is dropped');

my $added = subs::weather_automation_apply($rules, { uuid => 'rule-thunder', match => 'thunder', app => 'thunderstorm', action => 'start' });
is(scalar @{$added}, 4, 'a new rule is appended');
my $edited = subs::weather_automation_apply($added, { uuid => 'rule-rain', match => 'shower', app => 'raining', action => 'start' });
is(scalar @{$edited}, 4, 'an edit by uuid replaces in place');
my ($rain) = grep { $_->{'uuid'} eq 'rule-rain' } @{$edited};
is($rain->{'match'}, 'shower', 'the edit replaced the match');
my $removed = subs::weather_automation_apply($edited, { uuid => 'rule-fog', remove => 1 });
is(scalar @{$removed}, 3, 'a remove drops its uuid');

my $matches = subs::weather_automation_matches($rules, 'Light Rain');
is(scalar @{$matches}, 1, 'a condition matches a substring rule');
is($matches->[0]{'app'}, 'raining', 'and names the app');
is(scalar @{ subs::weather_automation_matches($rules, 'Partly Cloudy') }, 0, 'a condition with no match wakes nothing');

# --- the rules' home and the observation -------------------------------------
{
	my %store;
	my $now = 1794000000000;
	my @written;
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::signatorial_designer = sub { 'sig-one' };
	local *subs::db_query = sub {
		my ($query, @bind) = @_;
		if (($query // '') =~ /from continent/) {
			return bless { rows => [ {
				signatorial => 'sig-one', latitude => '44.10', longitude => '-80.10',
				accuracy => '5', server_time => '' . $now,
			} ] }, 'FakeResult';
		}
		return bless { rows => [] }, 'FakeResult';
	};
	local *subs::random_string_creator = sub { 'newrule' . scalar(@written) . 'xx' };
	local *subs::cache_get = sub {
		my ($q) = @_;
		return $store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') };
	};
	local *subs::cache_set = sub {
		my ($q, $value) = @_;
		$store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') } = $value;
		return 1;
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $source_json if $q->{'app'} eq 'weather' && $q->{'setting'} eq 'app_measures';
		return '[\"rain\",\"snow\"]' if $q->{'app'} eq 'weather' && $q->{'setting'} eq 'seen_measures';
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		push @written, $q;
		return 1;
	};
	local *subs::controller_builder = sub { return bless {}, 'FakeController' };
	local *Manager::appt_measure_writer = sub {
		my ($c, $data) = @_;
		$store{'measure'} = $data;
		$store{ 'measure_' . ($data->{'measure'} // '') } = $data;
		return 'measure-uuid';
	};
	local $gb::known_appts = { raining => {}, snowing => {} };

	my $state = subs::weather_automation_state();
	is($state->{'app'}, 'weather_station', 'the rules live on the weather station app');
	is(scalar @{$state->{'rules'}}, 3, 'the old rules are carried over');
	is($state->{'rules'}[0]{'location_label'}, '', 'a rule with no place is not shown as anywhere in particular');
	is($state->{'condition_text'}, 'Cloudy', 'the last condition is shown as words');
	my ($raining_app) = grep { ($_->{'key'} || '') eq 'raining' } @{ $state->{'apps'} || [] };
	ok($raining_app, 'the app field suggests the known apps');
	is($raining_app->{'label'}, 'Raining', 'and shows a formatted name');
	my ($foggy_app) = grep { ($_->{'key'} || '') eq 'foggy' } @{ $state->{'apps'} || [] };
	ok($foggy_app, 'an app named by a rule is suggested even when it is not in the catalog');
	is($state->{'locations'}[0]{'key'}, '', 'the location picker starts with any location');
	is($state->{'locations'}[1]{'label'}, 'This device', 'and offers this device');
	ok($store{'setting|weather_station|app_measures'}, 'the station app gets the rules');
	my $old = Mojo::JSON::decode_json($store{'setting|weather|app_measures'});
	is(scalar @{$old->{'condition'}{'cm'}}, 0, 'the old Other City app no longer drives automations');

	my $first = subs::weather_observe_record({ current => { condition => 'Light Rain' } }, {});
	is($first->{'ok'}, 1, 'a condition is recorded');
	is($store{'measure_condition'}{'value'}, 'light_rain', 'the condition is handed to the measure writer in its stored key');
	is($first->{'matched'}[0]{'app'}, 'raining', 'the matching rule is reported');

	my $again = subs::weather_observe_record({ current => { condition => 'Light Rain' } }, {});
	is($again->{'skipped'}, 'waiting', 'the same condition is not written again inside the window');

	my $case = subs::weather_observe_record({ current => { condition => 'LIGHT RAIN' } }, {});
	is($case->{'skipped'}, 'waiting', 'a case change is not a new condition');

	$now += 31 * 60 * 1000;
	my $later = subs::weather_observe_record({ current => { condition => 'Light Rain' } }, {});
	is($later->{'ok'}, 1, 'the same condition is written again after the window');

	my $changed = subs::weather_observe_record({ current => { condition => 'Snow' } }, {});
	is($changed->{'ok'}, 1, 'a changed condition is written at once');
	is($changed->{'matched'}[0]{'app'}, 'snowing', 'the snow rule answers');

	local *subs::weather_observe_now = sub { return { ok => 1, condition => 'Snow' } };
	local *subs::weather_locations = sub { [ { uuid => 'demotown', name => 'Demo Town', lat => 44.0000, lon => -80.0000, anchor => 1 } ] };
	$store{'weather|observe|lock'} = { at => $now - 5 * 60 * 1000 };
	is(subs::weather_observe_tick()->{'skipped'}, 'held', 'the lock holds a second machine');
	delete $store{'weather|observe|lock'};
	is(subs::weather_observe_tick()->{'ok'}, 1, 'the lock expires and the pass runs');
}

# --- one actor for the house, however many screens record a reading ----------
{
	my %store;
	my $now = 1794020000000;
	my @written;
	my @evaluated;
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::weather_observe_leader = sub { 0 };
	local *subs::weather_observe_prepare = sub {
		return { condition => { type => 'text', value => 'rain', cm => [
			{ uuid => 'r1', match => 'rain', app => 'raining', action => 'start' },
		] } };
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return Mojo::JSON::encode_json([{ uuid => 'm1', when => [{ measure => 'wind_gust', op => '>', value => 20 }], for_ms => 0, action => 'start', app => 'gusty' }])
			if $q->{'app'} eq 'weather_station' && $q->{'setting'} eq 'weather_rules';
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::cache_get = sub { {} };
	local *subs::cache_set = sub { 1 };
	local *subs::db_query = sub { bless { rows => [] }, 'FakeResult' };
	local *subs::db_select = sub { bless { rows => [] }, 'FakeResult' };
	local *subs::db_query = sub {
		my ($q) = @_;
		return bless { rows => [ { value => $store{'setting|weather|locations'} } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'locations'/ && $store{'setting|weather|locations'};
		return bless { rows => [] }, 'FakeResult';
	};
	local *subs::controller_builder = sub { bless {}, 'FakeController' };
	local *Manager::appt_measure_writer = sub {
		my ($c, $data) = @_;
		push @written, $data;
		return 'measure-uuid';
	};
	local *subs::weather_measure_rule_evaluate = sub {
		my (@args) = @_;
		push @evaluated, \@args;
		return [];
	};
	my $result = subs::weather_observe_record({ current => { condition => 'Rain' } }, { force => 1, location => 'dev:phone' });
	is($result->{'ok'}, 1, 'a machine that is not the house server still records the reading');
	is($result->{'leader'}, 0, 'and says the house server is the actor');
	ok((grep { $_->{'skip_actions'} } @written), 'the measure writer is told not to run the rules there');
	is(scalar @evaluated, 0, 'and the measurement rules are not evaluated there');
}

{
	my %store;
	my $now = 1794020000000;
	my @written;
	my @evaluated;
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::weather_observe_leader = sub { 1 };
	local *subs::weather_observe_prepare = sub {
		return { condition => { type => 'text', value => 'rain', cm => [
			{ uuid => 'r1', match => 'rain', app => 'raining', action => 'start' },
		] } };
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return Mojo::JSON::encode_json([{ uuid => 'm1', when => [{ measure => 'wind_gust', op => '>', value => 20 }], for_ms => 0, action => 'start', app => 'gusty' }])
			if $q->{'app'} eq 'weather_station' && $q->{'setting'} eq 'weather_rules';
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::cache_get = sub { {} };
	local *subs::cache_set = sub { 1 };
	local *subs::db_query = sub { bless { rows => [] }, 'FakeResult' };
	local *subs::db_select = sub { bless { rows => [ { warranty => '2109000000000' } ] }, 'FakeResult' };
	local *subs::controller_builder = sub { bless {}, 'FakeController' };
	local *Manager::appt_measure_writer = sub {
		my ($c, $data) = @_;
		push @written, $data;
		return 'measure-uuid';
	};
	local *subs::weather_measure_rule_evaluate = sub {
		my (@args) = @_;
		push @evaluated, \@args;
		return [];
	};
	my $result = subs::weather_observe_record({ current => { condition => 'Rain' } }, { force => 1, location => 'dev:phone' });
	is($result->{'leader'}, 1, 'the house server is the actor');
	ok(!(grep { $_->{'skip_actions'} } @written), 'so the measure writer runs the rules');
	is(scalar @evaluated, 1, 'and the measurement rules are evaluated');
	is($evaluated[0][5], '2109000000000', 'with the reading warranty to give the app it starts');
}

# --- one start for the house, and it carries the reading's warranty ----------
{
	my %store;
	my @appointments;
	my $now = 1794020000000;
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *Manager::appointment_writer = sub {
		my ($c, $data) = @_;
		push @appointments, $data;
		return $data;
	};
	local *subs::open_session_uuid = sub { '' };
	is(subs::weather_rule_app_switch('raining', 1, 'appt-1', $now, '2109000000000'), 1, 'a measurement rule starts its app');
	is($store{'setting|raining|toggle'}, 'on', 'and switches it on');
	is($appointments[0]{'warranty'}, '2109000000000', 'the start carries the reading warranty');

	$store{'setting|raining|toggle'} = 'off';
	@appointments = ();
	local *subs::open_session_uuid = sub { 'open-uuid' };
	is(subs::weather_rule_app_switch('raining', 1, 'appt-2', $now, ''), 1, 'a second reading reports the app as on');
	is($store{'setting|raining|toggle'}, 'on', 'and repairs the toggle');
	is(scalar @appointments, 0, 'but does not write a second start');
}

{
	my %store = ( 'setting|raining|toggle' => 'off' );
	my @appointments;
	my $now = 1794020000000;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *Manager::appointment_writer = sub {
		my ($c, $data) = @_;
		push @appointments, $data;
		return $data;
	};
	local *subs::open_session_uuid = sub { '' };
	my $rule = { type => 'match', match => 'rain', app => 'raining', action => 'start' };
	Manager::appt_measure_action({
		appt_uuid => 'appt-1', appt_measure => { cm => [ $rule ] },
		value => 'light_rain', 'state' => 'light_rain', measure => 'condition',
		timestamp => $now, location => 'dev:phone', warranty => '2109000000000',
	});
	is($store{'setting|raining|toggle'}, 'on', 'a matching condition starts its app');
	is($appointments[0]{'warranty'}, '2109000000000', 'and the appointment carries the reading warranty');

	@appointments = ();
	$store{'setting|raining|toggle'} = 'off';
	local *subs::open_session_uuid = sub { 'open-uuid' };
	Manager::appt_measure_action({
		appt_uuid => 'appt-2', appt_measure => { cm => [ $rule ] },
		value => 'light_rain', 'state' => 'light_rain', measure => 'condition',
		timestamp => $now, location => 'dev:phone', warranty => '2109000000000',
	});
	is(scalar @appointments, 0, 'an app that is already running is not started again');
	is($store{'setting|raining|toggle'}, 'on', 'the toggle follows the running app');
}

# --- the new helpers ---------------------------------------------------------
my $stamp = subs::weather_stamp_text(1794000104000);
like($stamp, qr{^\d{2}/\d{2}/\d{4} \d{1,2}:\d{2}:\d{2}(am|pm)$}, 'the picker stamp is MM/DD/YYYY h:mm:ssam/pm');
is(subs::weather_stamp_text(undef), '', 'no stamp without a time');
is(subs::weather_pressure_kpa(1012, 'hPa'), 101.2, 'hPa pressure reads as kPa');
is(subs::weather_pressure_kpa(101.2, 'kPa'), 101.2, 'kPa pressure is left alone');

is(subs::weather_place_display_name('loc:demotown', { name => 'Demo Town' }, 'Demo Shores'), 'Demo Town', 'a saved place keeps its name for the observation');
is(subs::weather_place_display_name('dev:phone', { name => 'Demo Shores' }, 'Demo Shores'), 'Demo Shores', 'a device reading keeps the provider name');
is(subs::weather_place_display_name('loc:demotown', undef, 'Demo Shores'), 'Demo Shores', 'a missing place falls back to the provider');

my $measured = subs::weather_measure_values({ current => {
	temperature => 5, condition => 'Light Rain', wind_gust => 25,
	wind_direction => 'NNE', pressure => 1012, pressure_unit => 'hPa',
	precip_rate => 0.25, precip_total => 21.84,
} });
is($measured->{'temperature'}, 5, 'the observer reads the temperature');
is($measured->{'wind_gust'}, 25, 'the observer reads the gust');
is($measured->{'wind_direction'}, 'nne', 'the observer reads the direction as the stored key');
is($measured->{'pressure'}, 101.2, 'the observer reads pressure in kPa');
is($measured->{'condition'}, 'light_rain', 'the observer reads the condition as the stored key');
is($measured->{'precip_rate'}, 0.25, 'the observer reads the precipitation rate');
is($measured->{'precip_total'}, 21.84, 'and the accumulated precipitation');
is($measured->{'precipitation'}, 'rain', 'the condition word names rain');
my $no_gauge = subs::weather_measure_values({ current => { condition => 'Light Rain', temperature => 2 } });
is($no_gauge->{'precipitation'}, 'rain', 'without a gauge the condition word says rain');
ok(!defined $no_gauge->{'precip_rate'}, 'and no rate is invented');
my $dry_gauge = subs::weather_measure_values({ current => { condition => 'Light Rain', precip_rate => 0, temperature => 2 } });
is($dry_gauge->{'precipitation'}, 'rain', 'a zero gauge rate falls back to the condition word');
my $dry_snow = subs::weather_measure_values({ current => { condition => 'Snow', precip_rate => 0, temperature => -1 } });
is($dry_snow->{'precipitation'}, 'snow', 'and a zero rate does not hide snow');
my $dry_cloud = subs::weather_measure_values({ current => { condition => 'Cloudy', precip_rate => 0, temperature => -1 } });
is($dry_cloud->{'precipitation'}, 'none', 'a cloudy condition with a zero rate is still dry');
my $snow_fallback = subs::weather_measure_values({ current => { condition => 'Snow', temperature => -1 } });
is($snow_fallback->{'precipitation'}, 'snow', 'without a gauge the condition word says snow');
my $freezing = subs::weather_measure_values({ current => { condition => 'Freezing Rain', temperature => -1 } });
is($freezing->{'precipitation'}, 'rain', 'freezing rain keeps the rain word, whatever the thermometer says');
my $cloudy_fallback = subs::weather_measure_values({ current => { condition => 'Cloudy', temperature => 2 } });
is($cloudy_fallback->{'precipitation'}, 'none', 'a cloudy condition is not precipitation');

is(subs::weather_precipitation_word('Light Snow'), 'snow', 'the word says snow');
is(subs::weather_precipitation_word('Flurries'), 'snow', 'flurries are snow');
is(subs::weather_precipitation_word('Sleet'), 'snow', 'sleet is snow');
is(subs::weather_precipitation_word('Ice pellets'), 'snow', 'ice pellets are snow');
is(subs::weather_precipitation_word('Light freezing drizzle'), 'rain', 'freezing drizzle keeps the drizzle word');
is(subs::weather_precipitation_word('Light freezing rain'), 'rain', 'freezing rain keeps the rain word');
is(subs::weather_precipitation_word('Slight rain showers'), 'rain', 'showers are rain');
is(subs::weather_precipitation_word('Thunderstorm with slight hail'), 'rain', 'a thunderstorm with hail is the rain app');
is(subs::weather_precipitation_word('Hail'), 'snow', 'bare hail is frozen');
is(subs::weather_precipitation_word('SHSN'), 'snow', 'a METAR snow-shower code is read');
is(subs::weather_precipitation_word('RA'), 'rain', 'a METAR rain code is read');
is(subs::weather_precipitation_word('FZRA'), 'rain', 'a METAR freezing-rain code is read');
is(subs::weather_precipitation_word('Precipitation'), '', 'a generic word names no type');
is(subs::weather_precipitation_word('Partly cloudy'), '', 'a cloud word is not precipitation');
my $warm_snow = subs::weather_measure_values({ current => { condition => 'Snow', precip_rate => 0.4, temperature => 3 } });
is($warm_snow->{'precipitation'}, 'snow', 'the word beats a thermometer above freezing');
my $cold_rain = subs::weather_measure_values({ current => { condition => 'Rain', precip_rate => 0.4, temperature => -2 } });
is($cold_rain->{'precipitation'}, 'rain', 'the word beats a thermometer below freezing');
my $warm_flurry = subs::weather_measure_values({ current => { condition => 'Flurries', precip_rate => 0, temperature => 4 } });
is($warm_flurry->{'precipitation'}, 'snow', 'flurries are snow above freezing too');
my $cold_drizzle = subs::weather_measure_values({ current => { condition => 'Freezing Drizzle', precip_rate => 0, temperature => -1 } });
is($cold_drizzle->{'precipitation'}, 'rain', 'freezing drizzle is still the drizzle word');
my $generic_warm = subs::weather_measure_values({ current => { condition => 'Precipitation', precip_rate => 0, temperature => 4.4 } });
is($generic_warm->{'precipitation'}, 'rain', 'a generic word still falls back to temperature');
my $generic_cold = subs::weather_measure_values({ current => { condition => 'Precipitation', precip_rate => 0, temperature => -1 } });
is($generic_cold->{'precipitation'}, 'snow', 'and reads snow below freezing');
my $metar_snow = subs::weather_measure_values({ current => { condition => 'SHSN', temperature => 2 } });
is($metar_snow->{'precipitation'}, 'snow', 'a snow code needs no gauge');
my $metar_rain = subs::weather_measure_values({ current => { condition => 'RA', temperature => -2 } });
is($metar_rain->{'precipitation'}, 'rain', 'a rain code needs no gauge');

# --- a nearby METAR names the present weather -------------------------------
{
	is(subs::weather_metar_word('METAR CYKF 241200Z AUTO 30008KT 15SM -SN BKN038 M01/M01 A3005 RMK AO2'),
		'snow', 'a METAR snow group is read');
	is(subs::weather_metar_word('METAR CYKF 241200Z AUTO 30008KT 2SM RA BR OVC008 01/01 A3005'),
		'rain', 'rain with mist reads as rain');
	is(subs::weather_metar_word('METAR CYKF 241200Z AUTO 30008KT 15SM BKN038 01/M01 A3005 RMK AO2'),
		'', 'a report with no weather group names nothing');
	is(subs::weather_metar_word('METAR CYKF 241200Z AUTO 30008KT 15SM VCSH BKN038 01/M01 A3005'),
		'', 'showers in the vicinity are not at the station');
	is(subs::weather_metar_word('METAR CYKF 241200Z AUTO 30008KT 15SM -RASN BKN038 01/M01 A3005'),
		'snow', 'a rain-and-snow group counts as snow');
	is(subs::weather_metar_word('METAR CYKF 241200Z AUTO 30008KT 2SM TSRA BKN038 01/M01 A3005'),
		'rain', 'a thunderstorm with rain is rain');
	is(subs::weather_metar_word('METAR CYKF 241200Z AUTO 30008KT 2SM TS BKN038 01/M01 A3005'),
		'', 'a thunderstorm with no precipitation is not rain');
	is(subs::weather_metar_word('METAR CYKF 241200Z AUTO 30008KT 2SM BLSN BKN038 M05/M08 A3005'),
		'snow', 'blowing snow is snow');
	is(subs::weather_metar_word('METAR CYKF 241200Z AUTO 30008KT 15SM BKN038 01/M01 A3005 RMK TSRA'),
		'', 'the remarks are not read');

	my $metar_snow_values = subs::weather_measure_values({ current => { condition => 'Cloudy', temperature => 3 }, metar => { word => 'snow' } });
	is($metar_snow_values->{'precipitation'}, 'snow', 'the airport word beats a cloudy forecast');
	my $metar_over_rain = subs::weather_measure_values({ current => { condition => 'Rain', temperature => 3 }, metar => { word => 'snow' } });
	is($metar_over_rain->{'precipitation'}, 'snow', 'and beats the forecast rain');
	my $metar_clear = subs::weather_measure_values({ current => { condition => 'Snow', temperature => 3 }, metar => { word => '' } });
	is($metar_clear->{'precipitation'}, 'snow', 'a clear METAR leaves the forecast word alone');
}

# --- the nearest airport is found and cached --------------------------------
{
	my %cache;
	my $calls = 0;
	no warnings 'redefine';
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::cache_get = sub {
		my ($q) = @_;
		return $cache{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') };
	};
	local *subs::cache_set = sub {
		my ($q, $value) = @_;
		$cache{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') } = $value;
		return 1;
	};
	local *subs::weather_http_get = sub {
		$calls++;
		return ([
			{ icaoId => 'KNEAR', name => 'Near', lat => 43.0, lon => -81.9, obsTime => 1_799_999_000,
			  rawOb => 'METAR KNEAR 240500Z AUTO 28007KT 9SM -SN BKN025 M01/M04 A3023 RMK AO2' },
			{ icaoId => 'KNEAR', name => 'Near', lat => 43.0, lon => -81.9, obsTime => 1_799_998_000,
			  rawOb => 'SPECI KNEAR 240440Z AUTO 28007KT 9SM RA BKN025 M01/M04 A3023' },
			{ icaoId => 'KFAR', name => 'Far', lat => 44.5, lon => -81.9, obsTime => 1_799_999_500,
			  rawOb => 'METAR KFAR 240500Z AUTO 28007KT 9SM RA BKN025 M01/M04 A3023' },
		], undef);
	};
	my $metar = subs::weather_metar_near(43.0, -81.9);
	is($metar->{'id'}, 'KNEAR', 'the nearest station is chosen');
	is($metar->{'word'}, 'snow', 'and its newest report is read');
	is($metar->{'distance_km'}, 0, 'the distance is kept');
	like($metar->{'raw'}, qr/-SN/, 'the raw report is kept');
	is($calls, 1, 'one request');
	subs::weather_metar_near(43.0, -81.9);
	is($calls, 1, 'the answer is cached for ten minutes');
}

# --- a stale or distant report is not used ----------------------------------
{
	no warnings 'redefine';
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::cache_get = sub { return undef };
	local *subs::cache_set = sub { return 1 };
	local *subs::weather_http_get = sub {
		return ([
			{ icaoId => 'KOLD', name => 'Old', lat => 43.0, lon => -81.9, obsTime => 1_799_000_000,
			  rawOb => 'METAR KOLD 232000Z 28007KT 9SM -SN BKN025 M01/M04 A3023' },
			{ icaoId => 'KFAR', name => 'Far', lat => 44.5, lon => -81.9, obsTime => 1_799_999_000,
			  rawOb => 'METAR KFAR 240500Z 28007KT 9SM RA BKN025 M01/M04 A3023' },
		], undef);
	};
	my $metar = subs::weather_metar_near(43.0, -81.9);
	ok(!defined $metar->{'id'}, 'an old or distant report leaves no station');
}

my $measure_defs = subs::weather_measure_definitions();
is($measure_defs->{'precip_rate'}{'unit'}, 'mm/h', 'the rate is a measure in mm/h');
is($measure_defs->{'precip_total'}{'unit'}, 'mm', 'the total is a measure in mm');
is($measure_defs->{'precipitation'}{'type'}, 'text', 'the derived state is a text measure');
my %measure_catalog = map { $_->{'key'} => $_ } @{ subs::weather_measure_catalog() };
ok($measure_catalog{'precip_rate'}, 'the rule picker offers the precipitation rate');
ok($measure_catalog{'precip_total'}, 'and the accumulated precipitation');
ok($measure_catalog{'precipitation'}, 'and the derived precipitation state');
my $rain_rule = subs::weather_measure_rule_normalize({
	uuid => 'rain-rate-rule', name => 'Rain rate',
	when => [{ measure => 'precip_rate', op => '>', value => 0 }],
	for_ms => 20 * 60000, action => 'start', app => 'raining',
});
is($rain_rule->{'when'}[0]{'measure'}, 'precip_rate', 'a rule can name the precipitation rate');
is($rain_rule->{'when'}[0]{'value'}, 0, 'and keeps a zero threshold');
my $wa_source = read_file("$root/lib/JawnOS/Domain/WeatherAutomation.pm");
like($wa_source, qr/\@order = qw\([^)]*precip_rate precip_total precipitation\)/, 'the observer writes the precipitation measures');

my $gust_rule = subs::weather_measure_rule_normalize({
	uuid => 'gust-rule', name => 'Gusty north wind',
	when => [
		{ measure => 'wind_gust', op => '>=', value => 20 },
		{ measure => 'wind_direction', op => 'from', value => 'N' },
	],
	action => 'start', app => 'gusty',
});
is(scalar @{ $gust_rule->{'when'} }, 2, 'a measurement rule keeps both conditions');
is($gust_rule->{'when'}[1]{'value'}, 'n', 'a direction is stored as the compass key');
is($gust_rule->{'for_ms'}, 0, 'no duration means immediately');
is($gust_rule->{'location'}, '', 'a measurement rule with no place applies anywhere');
is($gust_rule->{'hold_check'}, 0, 'a rule without the hold stops on the first dry reading');
my $held_rule = subs::weather_measure_rule_normalize({
	uuid => 'rain-held', when => [{ measure => 'precip_rate', op => '>', value => 0 }],
	hold_check => 1, action => 'start', app => 'raining',
});
is($held_rule->{'hold_check'}, 1, 'a rule can hold its stop until the next check');
is(subs::weather_measure_rule_normalize({
	uuid => 'cabin-gust',
	when => [{ measure => 'wind_gust', op => '>', value => 20 }],
	action => 'start', app => 'gusty', location => 'loc:cabin',
})->{'location'}, 'loc:cabin', 'a measurement rule can name its place');

my $long_rule = subs::weather_measure_rule_normalize({
	uuid => 'long-rule',
	when => [{ measure => 'pressure', op => '<', value => 101.2 }],
	for_ms => 6 * 3600000, action => 'run', command => 'echo hi',
});
is($long_rule->{'for_ms'}, 6 * 3600000, 'a six-hour rule keeps its window');
is($long_rule->{'action'}, 'run', 'a rule can run a command');
ok(!subs::weather_measure_rule_normalize({ when => [{ measure => 'pressure', op => '<', value => 101 }], action => 'run' }), 'a run rule needs a command');
ok(!subs::weather_measure_rule_normalize({ when => [], action => 'start', app => 'x' }), 'a rule needs at least one condition');
ok(!subs::weather_measure_rule_normalize({ when => [{ measure => 'nonsense', op => '>', value => 1 }], action => 'start', app => 'x' }), 'an unknown measure is refused');

is(subs::weather_rule_condition_match({ measure => 'wind_gust', op => '>', value => 20 }, { wind_gust => 25 }), 1, 'a gust above the threshold matches');
is(subs::weather_rule_condition_match({ measure => 'wind_gust', op => '>', value => 20 }, { wind_gust => 15 }), 0, 'a gust below it does not');
is(subs::weather_rule_condition_match({ measure => 'wind_direction', op => 'from', value => 'n' }, { wind_direction => 'nne' }), 1, 'a north sector includes NNE');
is(subs::weather_rule_condition_match({ measure => 'wind_direction', op => 'from', value => 'n' }, { wind_direction => 's' }), 0, 'a north sector excludes south');
is(subs::weather_rule_condition_match({ measure => 'condition', op => 'contains', value => 'rain' }, { condition => 'light_rain' }), 1, 'a condition word matches its stored key');

{
	my $now = 1794010000000;
	my $pressure = { measure => 'pressure', op => '<', value => 101.2 };
	my $held = [
		{ ts => $now - 6 * 3600000, values => { pressure => 100 } },
		{ ts => $now - 3 * 3600000, values => { pressure => 101 } },
		{ ts => $now, values => { pressure => 99 } },
	];
	is(subs::weather_rule_held($held, $pressure, 6 * 3600000, $now), 1, 'a rule holds when every reading covers the window');
	$held->[1]{'values'}{'pressure'} = 102;
	is(subs::weather_rule_held($held, $pressure, 6 * 3600000, $now), 0, 'one reading above the line breaks the hold');
	my $short = [
		{ ts => $now - 5 * 3600000, values => { pressure => 100 } },
		{ ts => $now, values => { pressure => 100 } },
	];
	is(subs::weather_rule_held($short, $pressure, 6 * 3600000, $now), 0, 'a window with no reading at its start waits');
}

{
	my $now = 1794010000000;
	my $rows = [
		{ timestamp => $now - 7200000, measures => Mojo::JSON::encode_json([
			{ ts => '' . ($now - 7200000), wind_gust => '25', wind_direction => 'nne' },
			{ ts => '' . ($now - 7200000), pressure => '100' },
		]) },
		{ timestamp => $now, measures => Mojo::JSON::encode_json([
			{ ts => '' . $now, wind_gust => '10', wind_direction => 's' },
		]) },
	];
	no warnings 'redefine';
	local *subs::db_query = sub { return bless { rows => $rows }, 'FakeResult' };
	my $series = subs::weather_observation_series('weather_station', $now - 86400000, $now);
	is(scalar @{$series}, 2, 'the series merges the measures written at one timestamp');
is($series->[0]{'values'}{'wind_gust'}, '25', 'the series keeps the gust');
is($series->[0]{'values'}{'pressure'}, '100', 'the series keeps the pressure');
}

# --- a measurement rule acts on its edge -------------------------------------
{
	my %store;
	my @appointments;
	my @runs;
	my $now = 1794010000000;
	my $rules_json = Mojo::JSON::encode_json([{
		uuid => 'g1', name => 'Gusty north wind',
		when => [
			{ measure => 'wind_gust', op => '>', value => 20 },
			{ measure => 'wind_direction', op => 'from', value => 'n' },
		],
		for_ms => 0, action => 'start', app => 'gusty',
	}]);
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	# the start appointment now carries the reading that drove it
	local *subs::random_string_creator = sub { 'rule-measure' };
	local *subs::open_session_uuid = sub { '' };
	local *subs::cache_get = sub {
		my ($q) = @_;
		return $store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') };
	};
	local *subs::cache_set = sub {
		my ($q, $value) = @_;
		$store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') } = $value;
		return 1;
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $rules_json if $q->{'app'} eq 'weather_station' && $q->{'setting'} eq 'weather_rules';
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *Manager::appointment_writer = sub {
		my ($c, $data) = @_;
		push @appointments, $data;
		return $data;
	};
	local *subs::run_command = sub {
		my ($app, $command) = @_;
		push @runs, $command;
		return 1;
	};
	my $values = { wind_gust => 25, wind_direction => 'nne' };
	my $fired = subs::weather_measure_rule_evaluate($values, [], 'appt-1', $now);
	is(scalar @{$fired}, 1, 'a matching measurement rule fires');
	is($fired->[0]{'action'}, 'start', 'and starts an app');
	is($store{'setting|gusty|toggle'}, 'on', 'the target app is switched on');
	my ($start) = grep { ($_->{'type'} // '') eq 'start' } @appointments;
	ok($start, 'a start appointment is written');
	is($start->{'app'}, 'gusty', 'for the target app');
	is(scalar @{ subs::weather_measure_rule_evaluate($values, [], 'appt-1', $now) }, 0, 'a rule acts on its rising edge only');
	my $fall = subs::weather_measure_rule_evaluate({ wind_gust => 10, wind_direction => 'nne' }, [], 'appt-1', $now);
	is($fall->[0]{'action'}, 'stop', 'the falling edge stops the app');
	is($store{'setting|gusty|toggle'}, 'off', 'and switches it off');

	# the same engine can run a command instead
	delete $store{'weather|rules|state'};
	$rules_json = Mojo::JSON::encode_json([{
		uuid => 'r1', name => 'Low pressure',
		when => [{ measure => 'pressure', op => '<', value => 101.2 }],
		for_ms => 0, action => 'run', command => 'echo hi',
	}]);
	my $run = subs::weather_measure_rule_evaluate({ pressure => 100 }, [], 'appt-1', $now);
	is($run->[0]{'action'}, 'run', 'a run rule fires');
	is_deeply(\@runs, ['echo hi'], 'the command is run once');
	is(scalar @{ subs::weather_measure_rule_evaluate({ pressure => 100 }, [], 'appt-1', $now) }, 0, 'and not again while the condition holds');
}

# --- a held stop waits for the next check, and a manual check skips it --------
{
	my %store;
	my @appointments;
	my $now = 1794020000000;
	my $rules_json = Mojo::JSON::encode_json([{
		uuid => 'rain-1', name => 'Rain',
		when => [{ measure => 'precip_rate', op => '>', value => 0 }],
		for_ms => 0, hold_check => 1, action => 'start', app => 'raining',
	}]);
	no warnings 'redefine';
	local $gb::timeouts = { weather_observe => { interval => 1800 } };
	local *subs::cache_get = sub {
		my ($q) = @_;
		return $store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') };
	};
	local *subs::cache_set = sub {
		my ($q, $value) = @_;
		$store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') } = $value;
		return 1;
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $rules_json if $q->{'app'} eq 'weather_station' && $q->{'setting'} eq 'weather_rules';
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *Manager::appointment_writer = sub {
		my ($c, $data) = @_;
		push @appointments, $data;
		return $data;
	};
	local *subs::open_session_uuid = sub { '' };
	local *subs::random_string_creator = sub { 'measure-uuid' };
	my $wet = { precip_rate => 0.5 };
	my $dry = { precip_rate => 0 };
	is(scalar @{ subs::weather_measure_rule_evaluate($wet, [], 'appt-1', $now) }, 1, 'the first wet reading starts the app');
	is(scalar @{ subs::weather_measure_rule_evaluate($dry, [], 'appt-1', $now + 30 * 60000) }, 0, 'a dry check inside the hold keeps it on');
	is(scalar @{ subs::weather_measure_rule_evaluate($dry, [], 'appt-1', $now + 60 * 60000) }, 1, 'the next check stops it');
	delete $store{'weather|rules|state'};
	is(scalar @{ subs::weather_measure_rule_evaluate($wet, [], 'appt-2', $now + 120 * 60000) }, 1, 'the app starts again on a wet check');
	is(scalar @{ subs::weather_measure_rule_evaluate($dry, [], 'appt-2', $now + 130 * 60000, '', '', { manual => 1 }) }, 1, 'a manual dry check stops it at once');
}

# --- the appointment carries the reading that drove the rule -----------------
{
	my %store = ( 'setting|snowing|toggle' => 'off' );
	my @appointments;
	my $now = 1794020000000;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *Manager::appointment_writer = sub {
		my ($c, $data) = @_;
		push @appointments, $data;
		return $data;
	};
	local *subs::open_session_uuid = sub { '' };
	local *subs::random_string_creator = sub { 'measure-uuid' };
	my $rule = { when => [
		{ measure => 'precip_rate', op => '>', value => 0 },
		{ measure => 'temperature', op => '<=', value => 0 },
	], action => 'start', app => 'snowing' };
	is(subs::weather_rule_app_switch('snowing', 1, 'appt-9', $now, '', { precip_rate => 0.5, precip_total => 3.2, temperature => -2, wind_gust => 20 }, 'loc:home', $rule), 1, 'a snow rule starts its app');
	my ($start) = grep { ($_->{'type'} // '') eq 'start' } @appointments;
	my $measures = Mojo::JSON::decode_json($start->{'measures'} // '[]');
	my %got = map { %{$_} } @{$measures};
	is($got{'precip_rate'}, 0.5, 'the appointment carries the precipitation rate');
	ok(!exists $got{'precip_total'}, 'the running reader owns the accumulated total');
	is($got{'temperature'}, -2, 'and the temperature the rule named');
	ok(!exists $got{'wind_gust'}, 'it does not carry a measure the rule did not name');
}

# --- a running app keeps the readings the rule is still seeing ---------------
{
	my $now = 1794020000000;
	my $n = 0;
	my %appt = ( 'run-1' => '[]' );
	no warnings 'redefine';
	local $subs::WEATHER_MEASURE_GAP_MS = 60000;
	local $subs::WEATHER_MEASURE_CAP = 4;
	local *subs::rightNow = sub { $now };
	local *subs::random_string_creator = sub { 'read-' . (++$n) };
	local *subs::setting_grabber = sub { undef };
	local *subs::setting_setter = sub { 1 };
	local *subs::db_query = sub {
		my ($query, @bind) = @_;
		my @rows = map { { uuid => $_, measures => $appt{$_} } } sort keys %appt;
		return bless { rows => \@rows }, 'FakeResult';
	};
	local *subs::db_update = sub {
		my ($table, $data, $where) = @_;
		$appt{ $where->{'uuid'} } = $data->{'measures'};
		return 1;
	};
	my $rule = { when => [{ measure => 'precipitation', op => 'is', value => 'rain' }], action => 'start', app => 'raining' };
	is(subs::weather_app_reading_record('raining', 'run-1', { precipitation => 'rain', precip_rate => 0.5, precip_total => 9.5 }, $rule, $now, 'loc:home'), 1, 'a running app records the reading');
	my $m = Mojo::JSON::decode_json($appt{'run-1'});
	my %got = map { %{$_} } @{$m};
	is(scalar @{$m}, 2, 'the rate and the total are the readings, not the condition word');
	is($got{'precip_rate'}, 0.5, 'the rate is kept');
	is($got{'precip_total'}, 9.5, 'and the total');
	is($got{'ts'}, "$now", 'stamped with the check, so today and this week count it');

	is(subs::weather_app_reading_record('raining', 'run-1', { precip_rate => 0.6, precip_total => 9.8 }, $rule, $now + 30000, 'loc:home'), 0, 'a second check inside the gap adds nothing');
	is(scalar @{ Mojo::JSON::decode_json($appt{'run-1'}) }, 2, 'and leaves the session as it was');

	my $later = $now + 3600000;
	is(subs::weather_app_reading_record('raining', 'run-1', { precip_rate => 0.7, precip_total => 10.1 }, $rule, $later, 'loc:home'), 1, 'the next check updates the day\'s reading');
	my $same = Mojo::JSON::decode_json($appt{'run-1'});
	my %day = map { %{$_} } @{$same};
	is(scalar @{$same}, 2, 'so the panel keeps one reading for the day');
	is($day{'precip_rate'}, 0.7, 'the rate is the latest the day was seen');
	is($day{'ts'}, "$later", 'and its timestamp moves with the check');

	my $next_day = $now + 86400000;
	is(subs::weather_app_reading_record('raining', 'run-1', { precip_rate => 0.6, precip_total => 9.8 }, $rule, $next_day, 'loc:home'), 1, 'a new day adds its own reading');
	is(scalar @{ Mojo::JSON::decode_json($appt{'run-1'}) }, 4, 'one more reading for the new day');

	subs::weather_app_reading_record('raining', 'run-1', { precip_rate => 0.8, precip_total => 10.4 }, $rule, $now + 2 * 86400000, 'loc:home');
	my $capped = Mojo::JSON::decode_json($appt{'run-1'});
	is(scalar @{$capped}, 4, 'a long rain keeps only its newest days');
	my @rates = map { $_->{'precip_rate'} } grep { defined $_->{'precip_rate'} } @{$capped};
	is_deeply([ sort { $a <=> $b } @rates ], [0.6, 0.8], 'the oldest day\'s readings are the ones dropped');

	# a day already kept on another session's row is updated there, not copied
	my $day4 = $now + 3 * 86400000;
	my ($day4_begin) = subs::period_bounds('day', $day4, 0);
	$appt{'run-0'} = Mojo::JSON::encode_json([{ precip_total => 11.2, ts => $day4_begin + 3600000, uuid => 'older' }]);
	my $checked = $day4_begin + 7200000;
	is(subs::weather_app_reading_record('raining', 'run-1', { precip_total => 12.5 }, $rule, $checked, 'loc:home'), 1, 'a reading already kept for the day on another row is updated');
	my %other = map { %{$_} } @{ Mojo::JSON::decode_json($appt{'run-0'}) };
	is($other{'precip_total'}, 12.5, 'on the row that holds the day');
	is($other{'ts'}, "$checked", 'at the new check');
	ok(!(grep { defined $_->{'precip_total'} && "$_->{'precip_total'}" eq '12.5' } @{ Mojo::JSON::decode_json($appt{'run-1'}) }), 'and the new value is not copied to the open row');
}

# --- a rule that is still matched keeps its running app's reading fresh ------
{
	my $now = 1794020000000;
	my $rules_json = Mojo::JSON::encode_json([{
		uuid => 'rain-1', name => 'Rain',
		when => [{ measure => 'precipitation', op => 'is', value => 'rain' }],
		for_ms => 0, hold_check => 1, action => 'start', app => 'raining',
		location => 'loc:home',
	}]);
	my %appt = ( 'run-1' => '[]' );
	my @appointments;
	no warnings 'redefine';
	local $subs::WEATHER_MEASURE_GAP_MS = 60000;
	local *subs::rightNow = sub { $now };
	local *subs::random_string_creator = sub { 'read-uuid' };
	local *subs::cache_get = sub { {} };
	local *subs::cache_set = sub { 1 };
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $rules_json if ($q->{'app'} // '') eq 'weather_station' && $q->{'setting'} eq 'weather_rules';
		return 'on' if ($q->{'setting'} // '') eq 'toggle';
		return undef;
	};
	local *subs::setting_setter = sub { 1 };
	local *subs::open_session_uuid = sub { 'run-1' };
	local *Manager::appointment_writer = sub {
		my ($c, $data) = @_;
		push @appointments, $data;
		return $data;
	};
	local *subs::db_query = sub {
		return bless { rows => [ { uuid => 'run-1', measures => $appt{'run-1'} } ] }, 'FakeResult';
	};
	local *subs::db_select = sub {
		my ($table, $cols, $where) = @_;
		return bless { rows => [ { uuid => 'run-1', measures => $appt{'run-1'} } ] }, 'FakeResult';
	};
	local *subs::db_update = sub {
		my ($table, $data, $where) = @_;
		$appt{'run-1'} = $data->{'measures'};
		return 1;
	};
	my $fired = subs::weather_measure_rule_evaluate({ precipitation => 'rain', precip_rate => 0.4, precip_total => 7 }, [], 'obs-1', $now, 'loc:home');
	is(scalar @{$fired}, 1, 'the still-matched rule is read');
	is(scalar @appointments, 0, 'and the app it is already running is not started again');
	my $m = Mojo::JSON::decode_json($appt{'run-1'});
	my %got = map { %{$_} } @{$m};
	is(scalar @{$m}, 2, 'but its appointment takes the reading the rule is seeing');
	is($got{'precip_rate'}, 0.4, 'the rate lands on the running session');
	is($got{'precip_total'}, 7, 'and the day\'s accumulated total');
	is($got{'ts'}, "$now", 'at the check');
}

# --- a rule that finds its app running adopts it and stops it ---------------
{
	my $now = 1794020000000;
	my $rules_json = Mojo::JSON::encode_json([{
		uuid => 'rain-new', name => 'Rain',
		when => [{ measure => 'precipitation', op => 'is', value => 'rain' }],
		for_ms => 0, hold_check => 1, action => 'start', app => 'raining',
		location => 'loc:home',
	}]);
	my %store = ( 'setting|raining|toggle' => 'on' );   # left on by the rule it replaced
	my %cache;
	my @appointments;
	no warnings 'redefine';
	local $gb::timeouts = { weather_observe => { interval => 1800 } };
	local *subs::rightNow = sub { $now };
	local *subs::cache_get = sub {
		my ($q) = @_;
		return $cache{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') };
	};
	local *subs::cache_set = sub {
		my ($q, $value) = @_;
		$cache{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') } = $value;
		return 1;
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $rules_json if ($q->{'app'} // '') eq 'weather_station' && $q->{'setting'} eq 'weather_rules';
		return $store{ 'setting|' . ($q->{'app'} // '') . '|' . ($q->{'setting'} // '') };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . ($q->{'app'} // '') . '|' . ($q->{'setting'} // '') } = $q->{'value'};
		return 1;
	};
	local *Manager::appointment_writer = sub {
		my ($c, $data) = @_;
		push @appointments, $data;
		return $data;
	};
	my $open_uuid = 'run-1';
	local *subs::open_session_uuid = sub { $open_uuid };
	local *subs::random_string_creator = sub { 'stop-measure' };
	my $session_start = $now - 7 * 3600000;
	my $wet_at = $now - 6 * 3600000;
	my $dry_at = $now - 5 * 3600000;
	local *subs::db_select = sub {
		my ($table, $cols, $where) = @_;
		return bless { rows => [ { timestamp => $session_start } ] }, 'FakeResult';
	};
	local *subs::db_query = sub {
		return bless { rows => [
			{ timestamp => $wet_at, measures => Mojo::JSON::encode_json([
				{ precipitation => 'rain', precip_rate => 0.5, ts => $wet_at, location => 'loc:home' },
			]) },
			{ timestamp => $dry_at, measures => Mojo::JSON::encode_json([
				{ precipitation => 'none', precip_rate => 0, ts => $dry_at, location => 'loc:home' },
			]) },
		] }, 'FakeResult';
	};
	my $dry = { precipitation => 'none', precip_rate => 0, precip_total => 23.1 };
	is(scalar @{ subs::weather_measure_rule_evaluate($dry, [], 'obs-1', $now, 'loc:home') }, 0,
		'the first dry check on a replaced rule holds its stop');
	is($store{'setting|raining|toggle'}, 'on', 'and the app stays on through the hold');
	is(scalar @{ subs::weather_measure_rule_evaluate($dry, [], 'obs-2', $now + 30 * 60000, 'loc:home') }, 1,
		'the next dry check stops the app it found running');
	is($store{'setting|raining|toggle'}, 'off', 'and switches it off');
	my ($stop) = grep { ($_->{'type'} // '') eq 'stop' } @appointments;
	ok($stop, 'a stop appointment is written for the app it adopted');
	is($stop->{'timestamp'}, $dry_at, 'stamped at the reading where the condition actually cleared');
	is($stop->{'uuid'}, 'run-1', 'and names the session it closes, so a late stop is applied');

	# the failed-stop shape: the latch is already off but the session is open
	%cache = ();
	@appointments = ();
	$store{'setting|raining|toggle'} = 'off';
	$open_uuid = 'run-1';
	is(scalar @{ subs::weather_measure_rule_evaluate($dry, [], 'obs-3', $now + 60 * 60000, 'loc:home') }, 0,
		'an open session with the latch off is adopted and held');
	is(scalar @{ subs::weather_measure_rule_evaluate($dry, [], 'obs-4', $now + 90 * 60000, 'loc:home') }, 1,
		'and the next check stops it');
	my ($late) = grep { ($_->{'type'} // '') eq 'stop' } @appointments;
	ok($late, 'a stop is written even though the latch was off');
	is($late->{'uuid'}, 'run-1', 'naming the open session');

	# with no session and the latch off there is nothing to adopt
	%cache = ();
	@appointments = ();
	$open_uuid = '';
	$store{'setting|raining|toggle'} = 'off';
	is(scalar @{ subs::weather_measure_rule_evaluate($dry, [], 'obs-5', $now + 120 * 60000, 'loc:home') }, 0,
		'a dry check with no session and the latch off does nothing');
	is(scalar @appointments, 0, 'and writes no stop');
}

# --- the rain and snow apps read precipitation as a peak and a daily total ---
{
	my %store;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ ($q->{'app'} // '') . '|' . ($q->{'setting'} // '') . '|' . ($q->{'subsetting'} // '') };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ ($q->{'app'} // '') . '|' . ($q->{'setting'} // '') . '|' . ($q->{'subsetting'} // '') } = $q->{'value'};
		return 1;
	};
	is(subs::weather_app_measure_defaults(), 1, 'the rain and snow apps get their measures');
	is($store{'raining|measure_calc|precip_rate'}, 'high', 'the rate reads as its peak');
	is($store{'raining|measure_calc|precip_total'}, 'sum', 'the total adds the days up');
	my $raining = Mojo::JSON::decode_json($store{'raining|app_measures|'});
	is($raining->{'precip_total'}{'unit'}, 'mm', 'the app knows the measure');
	$store{'raining|measure_calc|precip_total'} = 'average';
	subs::weather_app_measure_defaults();
	is($store{'raining|measure_calc|precip_total'}, 'average', 'a calc the person chose is left alone');
}

# --- the one-time rain/snow migration ----------------------------------------
{
	my %store;
	my $n = 0;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::weather_home_place = sub { return { uuid => 'home1', name => 'Home' } };
	local *subs::random_string_creator = sub { 'rule-' . (++$n) };
	$store{'setting|weather_station|app_measures'} = Mojo::JSON::encode_json({
		condition => { type => 'text', value => 'rain', cm => [
			{ uuid => 'rain-old', match => 'rain', app => 'raining', action => 'start', location => 'loc:home1', type => 'match' },
			{ uuid => 'snow-old', match => 'snow', app => 'snowing', action => 'start', location => 'loc:home1', type => 'match' },
			{ uuid => 'fog-old', match => 'fog', app => 'foggy', action => 'start', location => 'loc:home1', type => 'match' },
		] },
	});
	$store{'setting|raining|app_measures'} = Mojo::JSON::encode_json({ speed => { type => 'number', unit => 'km/h' } });
	is(subs::weather_automation_precip_rules(), 1, 'the rain and snow rules migrate');
	my $am = Mojo::JSON::decode_json($store{'setting|weather_station|app_measures'});
	my @cm = @{ $am->{condition}{cm} };
	is(scalar @cm, 1, 'the old rain and snow condition rules are gone');
	is($cm[0]{app}, 'foggy', 'the fog rule stays a condition rule');
	my $rules = Mojo::JSON::decode_json($store{'setting|weather_station|weather_rules'});
	is(scalar @{$rules}, 2, 'two precipitation rules are added');
	my ($rain) = grep { $_->{'app'} eq 'raining' } @{$rules};
	my ($snow) = grep { $_->{'app'} eq 'snowing' } @{$rules};
	is($rain->{'when'}[0]{'measure'}, 'precipitation', 'rain reads the derived precipitation state');
	is($rain->{'when'}[0]{'op'}, 'is', 'with an is comparison');
	is($rain->{'when'}[0]{'value'}, 'rain', 'for rain');
	is($snow->{'when'}[0]{'value'}, 'snow', 'and snow for the snow rule');
	is($rain->{'hold_check'}, 0, 'the rain rule stops on the reading, not the next check');
	is($rain->{'location'}, 'loc:home1', 'at the place the old rule named');
	my $raining = Mojo::JSON::decode_json($store{'setting|raining|app_measures'});
	is($raining->{'precip_rate'}{'unit'}, 'mm/h', 'the raining app knows the precipitation measure');
	is($store{'setting|weather_station|precip_rules'}, 'v3', 'the migration is marked done');
	is(subs::weather_automation_precip_rules(), 0, 'and it does not run again');
}

# --- a v1 precip_rate rule is upgraded to the derived state ------------------
{
	my %store;
	my $n = 0;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::weather_home_place = sub { return { uuid => 'home1' } };
	local *subs::random_string_creator = sub { 'rule-' . (++$n) };
	$store{'setting|weather_station|precip_rules'} = 'v1';
	$store{'setting|weather_station|weather_rules'} = Mojo::JSON::encode_json([
		{ uuid => 'v1-rain', name => 'Rain', when => [
			{ measure => 'precip_rate', op => '>', value => 0 },
			{ measure => 'temperature', op => '>', value => 0 },
		], for_ms => 0, hold_check => 1, action => 'start', app => 'raining', location => 'loc:home1' },
		{ uuid => 'other', when => [{ measure => 'wind_gust', op => '>', value => 20 }], action => 'start', app => 'gusty', location => 'loc:home1' },
	]);
	is(subs::weather_automation_precip_rules(), 1, 'a v1 rule is upgraded');
	my $rules = Mojo::JSON::decode_json($store{'setting|weather_station|weather_rules'});
	my ($rain) = grep { $_->{'app'} eq 'raining' } @{$rules};
	is($rain->{'when'}[0]{'measure'}, 'precipitation', 'the precip_rate rule becomes the derived state');
	is($rain->{'uuid'}, 'v1-rain', 'the replacement keeps the uuid, so its edge state survives');
	ok(!(grep { grep { ($_->{'measure'} // '') eq 'precip_rate' } @{ $_->{'when'} || [] } } @{$rules}), 'and no precip_rate rule is left');
	ok((grep { $_->{'uuid'} eq 'other' } @{$rules}), 'the other measurement rule stays');
	is($store{'setting|weather_station|precip_rules'}, 'v3', 'the marker moves to v3');
}

# --- a v2 rain rule's held stop is cleared once ------------------------------
{
	my %store;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::weather_home_place = sub { return { uuid => 'home1' } };
	local *subs::random_string_creator = sub { 'rule-new' };
	$store{'setting|weather_station|precip_rules'} = 'v2';
	$store{'setting|weather_station|weather_rules'} = Mojo::JSON::encode_json([
		{ uuid => 'rain-held', name => 'Rain', when => [ { measure => 'precipitation', op => 'is', value => 'rain' } ],
			for_ms => 0, hold_check => 1, action => 'start', app => 'raining', location => 'loc:home1' },
	]);
	is(subs::weather_automation_precip_rules(), 1, 'a v2 rule is revisited');
	my $rules = Mojo::JSON::decode_json($store{'setting|weather_station|weather_rules'});
	my ($rain) = grep { $_->{'app'} eq 'raining' } @{$rules};
	is($rain->{'hold_check'}, 0, 'its held stop is cleared');
	is($store{'setting|weather_station|precip_rules'}, 'v3', 'and the marker moves to v3');
}

# --- a rule names its own place ----------------------------------------------
is(subs::weather_rule_location_normalize('dev:abc123'), 'dev:abc123', 'a device fix is a location');
is(subs::weather_rule_location_normalize('loc:abc123'), 'loc:abc123', 'a saved place is a location');
is(subs::weather_rule_location_normalize('browser'), '', 'a one-off browser reading is not a rule location');
is(subs::weather_rule_location_normalize('nowhere'), '', 'a bare word is refused');
is(subs::weather_rule_location_normalize(undef), '', 'no location is the old global rule');

{
	my $place_rules = [
		{ uuid => 'r-cottage', match => 'rain', app => 'cottage_raining', action => 'start', location => 'loc:cottage' },
		{ uuid => 'r-cabin', match => 'rain', app => 'cabin_raining', action => 'start', location => 'loc:cabin' },
		{ uuid => 'r-global', match => 'rain', app => 'raining', action => 'start' },
	];
	my $at_cottage = subs::weather_automation_matches($place_rules, 'Light Rain', 'loc:cottage');
	is(scalar @{$at_cottage}, 2, 'the cottage reading wakes its rule and the global one');
	is_deeply([ sort map { $_->{'app'} } @{$at_cottage} ], [qw(cottage_raining raining)], 'and not the cabin rule');
	my $at_cabin = subs::weather_automation_matches($place_rules, 'Light Rain', 'loc:cabin');
	is(scalar @{$at_cabin}, 2, 'the cabin reading wakes its own rule');
	is_deeply([ sort map { $_->{'app'} } @{$at_cabin} ], [qw(cabin_raining raining)], 'and not the cottage rule');
	is(scalar @{ subs::weather_automation_matches($place_rules, 'Light Rain', '') }, 1, 'a reading with no place wakes only the global rule');
}

# --- the tab is scoped to the picker's place ----------------------------------
{
	my $now = 1794010000000;
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { 'phone' };
	local *subs::rightNow = sub { $now };
	local *subs::weather_device_fix = sub {
		return $_[0] eq 'phone' ? { lat => 44.0000, lon => -80.0000 } : undef;
	};
	local *subs::weather_locations = sub {
		return [
			{ uuid => 'demotown', name => 'Demo Town', lat => 44.0000, lon => -80.0000, anchor => 1 },
			{ uuid => 'cottage', name => 'Cottage', lat => 45, lon => -79, anchor => 0 },
			{ uuid => 'cabin', name => 'Cabin', lat => 45.5, lon => -79.5, anchor => 0 },
		];
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return Mojo::JSON::encode_json({ condition => { type => 'text', cm => [
			{ uuid => 'r', match => 'rain', app => 'raining', location => 'loc:cottage' },
		] } }) if $q->{'app'} eq 'weather_station' && $q->{'setting'} eq 'app_measures';
		return '[]' if $q->{'app'} eq 'weather_station' && $q->{'setting'} eq 'weather_rules';
		return undef;
	};
	is(subs::weather_automation_view_location({ device => 'me' }), 'loc:demotown',
		'a machine at the anchored home views the home place');
	is(subs::weather_automation_view_location({ device => 'loc:cottage' }), 'loc:cottage',
		'a saved place views itself');
	is(subs::weather_automation_view_location({ device => 'me', lat => 45, lon => -79 }), 'loc:cottage',
		'a machine at an unanchored place a rule names views that place');
	is(subs::weather_automation_view_location({ device => 'me', lat => 45.5, lon => -79.5 }), 'dev:phone',
		'a machine at a place no rule names keeps its own key');
}

{
	my $now = 1794010000000;
	my $cm = Mojo::JSON::encode_json({ condition => { type => 'text', cm => [
		{ uuid => 'a', match => 'rain', app => 'raining', location => 'loc:cottage' },
		{ uuid => 'b', match => 'snow', app => 'snowing' },
	] } });
	my $wr = Mojo::JSON::encode_json([
		{ uuid => 'm1', when => [{ measure => 'wind_gust', op => '>', value => 20 }], action => 'start', app => 'gusty', location => 'loc:cabin' },
	]);
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $cm if $q->{'app'} eq 'weather_station' && $q->{'setting'} eq 'app_measures';
		return $wr if $q->{'app'} eq 'weather_station' && $q->{'setting'} eq 'weather_rules';
		return '[]' if $q->{'setting'} eq 'seen_measures';
		return undef;
	};
	local *subs::setting_setter = sub { 1 };
	local *subs::rightNow = sub { $now };
	local *subs::signatorial_designer = sub { 'phone' };
	local *subs::cache_get = sub { {} };
	local *subs::weather_device_fixes = sub { [] };
	local *subs::weather_locations = sub { [] };
	local $gb::known_appts = {};

	my $all = subs::weather_automation_state();
	is(scalar @{ $all->{'rules'} }, 2, 'without a place the tab still lists every rule');
	is($all->{'view_location'}, '', 'and names no view');

	my $cottage = subs::weather_automation_state({ location => 'loc:cottage' });
	is($cottage->{'view_location'}, 'loc:cottage', 'the view names the chosen place');
	is_deeply([ map { $_->{'uuid'} } @{ $cottage->{'rules'} } ], [qw(a b)],
		'and shows the cottage rule beside the one for any location');
	is(scalar @{ $cottage->{'measure_rules'} }, 0, 'another place\'s measurement rule stays off this tab');

	my $cabin = subs::weather_automation_state({ location => 'loc:cabin' });
	is_deeply([ map { $_->{'uuid'} } @{ $cabin->{'rules'} } ], [qw(b)],
		'the cabin tab shows only the rule for any location');
	is_deeply([ map { $_->{'uuid'} } @{ $cabin->{'measure_rules'} } ], [qw(m1)],
		'and its own measurement rule');
}

# --- the place-less rules become the home's rules -----------------------------
{
	my $now = 1794010000000;
	my %store = (
		'app_measures' => Mojo::JSON::encode_json({ condition => { type => 'text', cm => [
			{ uuid => 'r1', match => 'rain', app => 'raining', action => 'start' },
			{ uuid => 'r2', match => 'snow', app => 'snowing', action => 'start', location => 'loc:cabin' },
		] } }),
		'weather_rules' => Mojo::JSON::encode_json([
			{ uuid => 'm1', when => [{ measure => 'wind_gust', op => '>', value => 20 }], action => 'start', app => 'gusty' },
		]),
	);
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { 'phone' };
	local *subs::rightNow = sub { $now };
	local *subs::weather_home_place = sub { { uuid => 'demotown', name => 'Demo Town' } };
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ $q->{'setting'} } if $q->{'app'} eq 'weather_station';
		return undef;
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ $q->{'setting'} } = $q->{'value'};
		return 1;
	};

	ok(subs::weather_automation_adopt_home(), 'the home place is adopted');
	my $am = Mojo::JSON::decode_json($store{'app_measures'});
	my ($placed) = grep { $_->{'uuid'} eq 'r2' } @{ $am->{'condition'}{'cm'} };
	my ($adopted) = grep { $_->{'uuid'} eq 'r1' } @{ $am->{'condition'}{'cm'} };
	is($adopted->{'location'}, 'loc:demotown', 'a place-less condition rule moves to the home place');
	is($placed->{'location'}, 'loc:cabin', 'a rule that already names a place is left alone');
	my $wr = Mojo::JSON::decode_json($store{'weather_rules'});
	is($wr->[0]{'location'}, 'loc:demotown', 'a place-less measurement rule moves too');

	my %before = %store;
	ok(subs::weather_automation_adopt_home(), 'a second pass is still a pass');
	is($store{'app_measures'}, $before{'app_measures'}, 'and writes nothing new');

	local *subs::weather_home_place = sub { undef };
	is(subs::weather_automation_adopt_home(), 0, 'a house with no home place waits for the next pass');
}

{
	my $now = 1794010000000;
	my $cm = Mojo::JSON::encode_json({ condition => { type => 'text', cm => [
		{ uuid => 'a', match => 'rain', app => 'raining', location => 'loc:cottage' },
		{ uuid => 'b', match => 'snow', app => 'snowing' },
	] } });
	my $wr = Mojo::JSON::encode_json([
		{ uuid => 'm1', when => [{ measure => 'wind_gust', op => '>', value => 20 }], action => 'start', app => 'gusty', location => 'loc:cabin' },
	]);
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $cm if $q->{'app'} eq 'weather_station' && $q->{'setting'} eq 'app_measures';
		return $wr if $q->{'app'} eq 'weather_station' && $q->{'setting'} eq 'weather_rules';
		return undef;
	};
	local *subs::setting_setter = sub { 1 };
	local *subs::rightNow = sub { $now };
	local *subs::signatorial_designer = sub { 'phone' };
	local *subs::db_query = sub {
		return bless { rows => [ {
			signatorial => 'phone', latitude => '44.10', longitude => '-80.10',
			accuracy => '5', server_time => '' . $now, label => 'Phone',
		} ] }, 'FakeResult';
	};
	my $keys = subs::weather_rule_locations();
	is_deeply($keys, ['loc:cottage', 'loc:cabin'],
		'the tick covers every rule place, and does not follow a fix that applies anywhere');
}

{
	my $now = 1794010000000;
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { 'phone' };
	local *subs::rightNow = sub { $now };
	local *subs::db_query = sub {
		my ($q) = @_;
		return bless { rows => [ { value => Mojo::JSON::encode_json([{ uuid => 'cottage', name => 'cottage', lat => 45, lon => -79 }]) } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'locations'/;
		return bless { rows => [
			{ signatorial => 'phone', latitude => '44.10', longitude => '-80.10', accuracy => '5', server_time => '' . $now, label => 'Phone' },
			{ signatorial => 'table', latitude => '44.15', longitude => '-80.05', accuracy => '9', server_time => '' . ($now - 1000), label => 'table' },
		] }, 'FakeResult';
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return undef;
	};
	my $options = subs::weather_location_options();
	is($options->[0]{'key'}, '', 'any location comes first in the picker');
	is($options->[0]{'label'}, 'Any location', 'and says so');
	is($options->[1]{'key'}, 'dev:phone', 'the current device is offered');
	is($options->[1]{'label'}, 'This device', 'and is called this device');
	is($options->[2]{'key'}, 'dev:table', 'another machine with a fix is offered');
	is($options->[3]{'key'}, 'loc:cottage', 'a saved place is offered');
	is($options->[3]{'label'}, 'Cottage', 'and shown by its name');
}

{
	my %store;
	my @appointments;
	my $now = 1794010000000;
	my $rules_json = Mojo::JSON::encode_json([{
		uuid => 'cabin-gust', name => 'Cabin gust',
		when => [{ measure => 'wind_gust', op => '>', value => 20 }],
		for_ms => 0, action => 'start', app => 'gusty', location => 'loc:cabin',
	}]);
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::cache_get = sub {
		my ($q) = @_;
		return $store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') };
	};
	local *subs::cache_set = sub {
		my ($q, $value) = @_;
		$store{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') } = $value;
		return 1;
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $rules_json if $q->{'app'} eq 'weather_station' && $q->{'setting'} eq 'weather_rules';
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *Manager::appointment_writer = sub {
		my ($c, $data) = @_;
		push @appointments, $data;
		return $data;
	};
	local *subs::random_string_creator = sub { 'rule-measure' };
	local *subs::open_session_uuid = sub { '' };
	my $values = { wind_gust => 25 };
	is(scalar @{ subs::weather_measure_rule_evaluate($values, [], 'appt-1', $now, 'dev:phone') }, 0,
		'the phone reading does not fire the cabin rule');
	is($store{'setting|gusty|toggle'}, undef, 'and the target app stays off');
	my $fired = subs::weather_measure_rule_evaluate($values, [], 'appt-1', $now, 'loc:cabin');
	is(scalar @{$fired}, 1, 'the cabin reading runs it');
	is($store{'setting|gusty|toggle'}, 'on', 'and switches the app on');
}

# --- saved locations ---------------------------------------------------------
{
	my %store;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::random_string_creator = sub { 'locuuid1234' };
	local *subs::db_query = sub {
		my ($q) = @_;
		return bless { rows => [ { value => $store{'setting|weather|locations'} } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'locations'/ && $store{'setting|weather|locations'};
		return bless { rows => [] }, 'FakeResult';
	};
	my $saved = subs::weather_location_save('Cottage', 44.10, -80.10);
	is($saved->{'uuid'}, 'locuuid1234', 'a saved location gets a uuid');
	is(subs::weather_location_find('locuuid1234')->{'name'}, 'Cottage', 'and can be found by it');
	my $renamed = subs::weather_location_save('The cottage', 44.10, -80.10);
	is($renamed->{'uuid'}, 'locuuid1234', 'the same ground keeps its uuid');
	is(scalar @{ $renamed->{'locations'} }, 1, 'and is not duplicated');
	is($renamed->{'locations'}[0]{'name'}, 'The cottage', 'the new name wins');
	my $blank = subs::weather_location_save('', 44.0, -80.0);
	like($blank->{'locations'}[1]{'name'}, qr/^44\.0000, -80\.0000$/, 'a nameless point is named by its coordinate');
	ok(!subs::weather_location_save('Nowhere', 200, 10), 'an impossible latitude is refused');
}

# --- deleting a saved place --------------------------------------------------
{
	my %store;
	my $n = 0;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::random_string_creator = sub { 'locuuid' . (++$n) };
	local *subs::db_query = sub {
		my ($q) = @_;
		return bless { rows => [ { value => $store{'setting|weather|locations'} } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'locations'/ && $store{'setting|weather|locations'};
		return bless { rows => [] }, 'FakeResult';
	};
	subs::weather_location_save('Cottage', 45, -79);
	subs::weather_location_save('Camp', 46, -80);
	my $deleted = subs::weather_location_delete('locuuid1');
	ok($deleted, 'a saved place can be deleted');
	is(scalar @{ $deleted->{'locations'} }, 1, 'the list keeps the other place');
	is($deleted->{'locations'}[0]{'name'}, 'Camp', 'and it is the one not deleted');
	ok(!subs::weather_location_delete('locuuid1'), 'deleting it again is refused');
	ok(!subs::weather_location_delete('nonsense!'), 'an impossible uuid is refused');
}

# --- one weather pass per household ------------------------------------------
{
	no warnings 'redefine';
	my $now = 1794020000000;
	my $me = 'me123';
	my @rows;
	local *subs::rightNow = sub { $now };
	local *subs::signatorial_designer = sub { $me };
	local *subs::db_query = sub {
		my ($query) = @_;
		return bless { rows => \@rows }, 'FakeResult'
			if ($query // '') =~ /from remote_machines/;
		return bless { rows => [] }, 'FakeResult';
	};
	@rows = (
		{ signatorial => 'server1', device => 'server', connection => 'active', server_time => $now - 60000 },
	);
	is(subs::weather_observe_leader(), 0, 'a live house server leads');
	$me = 'server1';
	is(subs::weather_observe_leader(), 1, 'the house server runs the pass');

	# The server has gone quiet: the live machines elect the lowest signatorial.
	@rows = (
		{ signatorial => 'server1', device => 'server', connection => 'inactive', server_time => $now - 3600000 },
		{ signatorial => 'aaa', device => 'computer', connection => 'active', server_time => $now - 60000 },
		{ signatorial => 'zzz', device => 'phone', connection => 'active', server_time => $now - 60000 },
	);
	$me = 'zzz';
	is(subs::weather_observe_leader(), 0, 'the stand-in is the lowest live machine, not every machine');
	$me = 'aaa';
	is(subs::weather_observe_leader(), 1, 'and that machine takes the pass while the server is away');
	$me = 'me123';
	is(subs::weather_observe_leader(), 0, 'a machine outside the election stays a reader');

	@rows = ();
	is(subs::weather_observe_leader(), 1, 'a household with no server row still checks');

	@rows = (
		{ signatorial => 'server1', device => 'server', connection => 'inactive', server_time => $now - 3600000 },
	);
	is(subs::weather_observe_leader(), 1, 'a lone live machine takes the pass while the server is away');
}

# --- the house server leads even though its roster omits itself --------------
{
	no warnings 'redefine';
	local *subs::device_setter = sub { 'server' };
	local *subs::signatorial_designer = sub { 'hub' };
	local *subs::rightNow = sub { 1794020000000 };
	local *subs::db_query = sub {
		return bless { rows => [
			{ signatorial => 'phone', device => 'mobile', connection => 'active', server_time => 1794020000000 },
		] }, 'FakeResult';
	};
	is(subs::weather_observe_leader(), 1, 'the house server leads its own house');
}

# --- the whole house is back together ----------------------------------------
{
	no warnings 'redefine';
	my $now = 1794020000000;
	my @rows;
	local *subs::rightNow = sub { $now };
	local *subs::db_query = sub {
		my ($query) = @_;
		return bless { rows => \@rows }, 'FakeResult'
			if ($query // '') =~ /from remote_machines/;
		return bless { rows => [] }, 'FakeResult';
	};
	@rows = (
		{ signatorial => 'hub', device => 'server', connection => 'active', server_time => $now - 60000 },
		{ signatorial => 'phone', device => 'mobile', connection => 'active', server_time => $now - 60000 },
	);
	is(subs::weather_observe_house_together(), 1, 'every machine is connected and heard from');
	$rows[1]->{'connection'} = 'inactive';
	is(subs::weather_observe_house_together(), 0, 'one machine away means the house is still apart');
	$rows[1]->{'connection'} = 'active';
	$rows[1]->{'server_time'} = $now - 3600000;
	is(subs::weather_observe_house_together(), 0, 'a machine that has gone quiet is not together either');
	@rows = ();
	is(subs::weather_observe_house_together(), 1, 'a single machine is its own whole house');
}

# --- duplicates fold when the house is together ------------------------------
{
	no warnings 'redefine';
	my $now = 1794020000000;
	my $reading = sub {
		my ($temp, $time, $place) = @_;
		return Mojo::JSON::encode_json([
			{ condition => 'cloudy', temperature => $temp, location => ($place || 'dev:phone'), ts => '' . $time, uuid => 'm' . $time },
		]);
	};
	my @rows;
	my @folded;
	local *subs::rightNow = sub { $now };
	local *subs::db_query = sub {
		my ($query) = @_;
		return bless { rows => \@rows }, 'FakeResult' if ($query // '') =~ /from appointments/;
		return bless { rows => [] }, 'FakeResult';
	};
	local *subs::records_tombstone = sub {
		my ($app, $uuid) = @_;
		push @folded, $uuid;
		return 1;
	};
	local *subs::cache_set = sub { 1 };
	@rows = (
		{ uuid => 'keep', timestamp => $now - 120000, device => 'Laptop', measures => $reading->('7.1', $now - 120000) },
		{ uuid => 'dup', timestamp => $now - 60000, device => 'Phone', measures => $reading->('7.1', $now - 60000) },
		{ uuid => 'changed', timestamp => $now - 30000, device => 'Phone', measures => $reading->('7.2', $now - 30000) },
		{ uuid => 'back', timestamp => $now, device => 'Phone', measures => $reading->('7.1', $now) },
		{ uuid => 'cabin', timestamp => $now - 60000, device => 'Phone', measures => $reading->('7.1', $now - 60000, 'loc:cabin') },
	);
	my $out = subs::weather_observe_reconcile({ days => 1 });
	is($out->{'removed'}, 1, 'one duplicate reading is folded');
	is_deeply(\@folded, ['dup'], 'and it is the later copy of the same reading');
	is($out->{'checked'}, 5, 'every reading was considered');
	ok(!grep { $_ eq 'back' } @folded, 'the value that returned is kept');
	ok(!grep { $_ eq 'changed' } @folded, 'the changed value is kept');
	ok(!grep { $_ eq 'cabin' } @folded, 'the same reading at another place is kept');

	# The house server's copy is the one the rules saw; keep it in the run.
	@rows = (
		{ uuid => 'early', timestamp => $now - 120000, device => 'Laptop', measures => $reading->('9.0', $now - 120000) },
		{ uuid => 'house', timestamp => $now - 60000, device => 'server', measures => $reading->('9.0', $now - 60000) },
	);
	@folded = ();
	$out = subs::weather_observe_reconcile({ days => 1 });
	is_deeply(\@folded, ['early'], 'the house server copy is kept when the run has one');
}

{
	no warnings 'redefine';
	local *subs::weather_observe_leader = sub { 0 };
	is(subs::weather_observe_tick()->{'skipped'}, 'not the house', 'only the house holds the hourly pass');
	local *subs::weather_observe_leader = sub { 1 };
	local *subs::rightNow = sub { 1794010000000 };
	local *subs::weather_observe_prepare = sub { {} };
	local *subs::weather_rule_locations = sub { [] };
	local *subs::weather_device_fixes = sub { [ { signatorial => 'phone', lat => 1, lon => 2, seen => 1 } ] };
	local *subs::weather_device_fix = sub { { lat => 1, lon => 2 } };
	local *subs::weather_observe_now = sub { my ($o) = @_; return { ok => 1 } };
	local *subs::cache_get = sub { {} };
	local *subs::cache_set = sub { 1 };
	my $tick = subs::weather_observe_tick();
	is($tick->{'skipped'}, 'no fix', 'the pass does not follow the newest fix when no place is a station');
}

# --- a place reads as a name, and machines at one place are one entry --------
is(subs::weather_name_is_coordinate('Location 44.2000, -80.2000'), 1, 'the map\'s coordinate fill is not a name');
is(subs::weather_name_is_coordinate('44.2000, -80.2000'), 1, 'a bare coordinate is not a name');
is(subs::weather_name_is_coordinate('Cottage'), 0, 'a real name is a name');
is(subs::weather_name_is_coordinate(''), 0, 'an empty name is not a coordinate either');

{
	my %store;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	is(subs::weather_place_name(44.10, -80.10), '', 'a place has no name until one is learned');
	is(subs::weather_place_name_remember(44.10, -80.10, ' Sample City '), 1, 'the provider name is remembered');
	is(subs::weather_place_name(44.101, -80.102), 'Sample City', 'a coordinate near it shares the name');
	is(subs::weather_place_name_remember(44.10, -80.10, 'Location 44.1000, -80.1000'), 0, 'a coordinate is never stored as a name');
}

{
	my %store;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::weather_provider_for = sub { 'openmeteo' };
	local *subs::rightNow = sub { 1000000 };
	local *subs::weather_reverse_geocode = sub { '' };
	is(subs::weather_place_lookup(44.3, -80.3), '', 'a place the geocoder cannot name stays empty');
	is_deeply([ sort keys %{ subs::weather_place_misses() } ], ['44.30,-80.30'], 'and the miss is remembered for that place');
	is(subs::weather_place_lookup(44.3, -80.3), '', 'so the same place is not asked again');
	local *subs::weather_reverse_geocode = sub { 'Demo Beach' };
	is(subs::weather_place_lookup(44.2, -80.2), 'Demo Beach', 'another place is still tried and named by the geocoder');
	is(subs::weather_place_name(44.2, -80.2), 'Demo Beach', 'and the name is kept');
}

{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return undef };
	is(subs::weather_provider_for(44.20, -80.20), 'ec', 'a Canadian coordinate reads its provider without an override');
}

{
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { 'phone' };
	local *subs::setting_grabber = sub { return undef };
	my $groups = subs::weather_place_groups([
		{ signatorial => 'phone', label => 'Phone', lat => 44.1000, lon => -80.1000, seen => 100 },
		{ signatorial => 'laptop', label => 'Laptop', lat => 44.1002, lon => -80.1001, seen => 90 },
		{ signatorial => 'cabin', label => 'Cabin phone', lat => 45.0000, lon => -79.0000, seen => 80 },
	]);
	is(scalar @{$groups}, 2, 'machines at one place are one entry');
	is($groups->[0]{'signatorial'}, 'phone', 'this device keys its group');
	ok($groups->[0]{'me'}, 'and the group knows it is this device');
	is($groups->[0]{'label'}, 'This device', 'with no name it reads as this device');
	is($groups->[0]{'devices_text'}, 'This device, Laptop', 'the tooltip lists the machines in it');
	is($groups->[0]{'seen'}, 100, 'the group keeps the newest fix');
	is($groups->[1]{'signatorial'}, 'cabin', 'a machine elsewhere is its own entry');
}

{
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { 'phone' };
	local *subs::setting_grabber = sub { return undef };
	my $groups = subs::weather_place_groups([
		{ signatorial => 'phone', label => 'Phone', lat => 44.1000, lon => -80.1000, seen => 100 },
		{ signatorial => 'laptop', label => 'Laptop', lat => 44.1360, lon => -80.1000, seen => 90 },
		{ signatorial => 'cabin', label => 'Cabin', lat => 44.1000, lon => -80.0100, seen => 80 },
	]);
	is(scalar @{$groups}, 2, 'a machine within five kilometres shares the place');
	is($groups->[0]{'devices_text'}, 'This device, Laptop', 'and is one entry, not two');
	is($groups->[1]{'signatorial'}, 'cabin', 'a machine seven kilometres away is its own place');
}

# --- fourteen days and a reverse geocoder ------------------------------------
{
	my @week = map { { date => sprintf('2026-11-%02d', $_), high => $_ } } (1 .. 7);
	my @fortnight = map { { date => sprintf('2026-11-%02d', $_), high => 100 + $_ } } (1 .. 14);
	my $merged = subs::weather_daily_extend(\@week, \@fortnight);
	is(scalar @{$merged}, 14, 'the week is filled out to a fortnight');
	is($merged->[0]{'high'}, 1, 'a national day is kept');
	is($merged->[7]{'high'}, 108, 'the eighth day comes from the fallback');
	ok($merged->[7]{'extended'}, 'and is marked as extended');
	is(scalar @{ subs::weather_daily_extend(\@fortnight, \@week) }, 14, 'a full fortnight is not duplicated');
}

{
	no warnings 'redefine';
	local *subs::weather_http_get = sub {
		my ($url) = @_;
		return ({ city => 'Demo Beach', locality => 'Demo Bay', principalSubdivision => 'Sample Region' }, undef)
			if $url =~ /latitude=44\.3/;
		return ({ city => '', locality => 'Somewhere' }, undef);
	};
	is(subs::weather_reverse_geocode(44.3, -80.3), 'Demo Beach', 'a coordinate outside the national services is named');
	is(subs::weather_reverse_geocode(10, 10), 'Somewhere', 'the locality is the fallback when there is no city');
	local *subs::weather_http_get = sub { return ({}, undef) };
	is(subs::weather_reverse_geocode(10, 10), '', 'an answer with no name is no name');
}

{
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { 'phone' };
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return Mojo::JSON::encode_json({ '44.10,-80.10' => 'Sample City' }) if $q->{'setting'} eq 'place_names';
		return undef;
	};
	my $groups = subs::weather_place_groups([
		{ signatorial => 'phone', label => 'Phone', lat => 44.1000, lon => -80.1000, seen => 100 },
	]);
	is($groups->[0]{'label'}, 'Sample City', 'a learned place shows its name instead of the device');
}

# --- the EC city lookup's user agent verifies TLS ---------------------------
# weather_place_lookup used to call $ua->insecure(1) before handing the agent
# to Weather.pm's Environment Canada city lookup. That lookup dials
# https://api.weather.gc.ca, a public-CA service, so the flag only disabled a
# check that should run. Point the agent this code builds at a self-signed
# local server: it must refuse the handshake unless insecure(1) is put back.
SKIP: {
	my $openssl = `command -v openssl 2>/dev/null`;
	chomp $openssl;
	skip 'openssl is not installed', 4 unless $openssl && length $openssl && -x $openssl;
	skip 'IO::Socket::SSL is not installed', 4 unless eval { require IO::Socket::SSL; 1 };

	my $tmp = tempdir(CLEANUP => 1);
	my $cert = "$tmp/cert.pem";
	my $key  = "$tmp/key.pem";
	`$openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=localhost' -keyout '$key' -out '$cert' >/dev/null 2>&1`;
	skip 'could not make a self-signed certificate', 4 unless -s $cert && -s $key;

	my $probe = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp',
		Listen => 1, ReuseAddr => 1);
	skip 'could not find a free port', 4 unless $probe;
	my $port = $probe->sockport;
	close $probe;

	my $pid = fork();
	skip 'fork failed', 4 unless defined $pid;
	if (!$pid) {
		open(STDOUT, '>', '/dev/null');
		open(STDERR, '>', '/dev/null');
		exec($openssl, 's_server', '-quiet', '-www', '-accept', "127.0.0.1:$port", '-cert', $cert, '-key', $key);
		exit 1;
	}

	my $up = 0;
	for (1 .. 30) {
		my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 1);
		if ($s) { $up = 1; close $s; last }
		select(undef, undef, undef, 0.1);
	}
	if (!$up) {
		kill 'TERM', $pid;
		waitpid($pid, 0);
		skip 'the self-signed server did not start', 4;
	}

	my $tls_error = 'not attempted';
	my $name = '';
	{
		no warnings 'redefine';
		local *subs::weather_place_name = sub { return '' };
		local *subs::weather_place_name_remember = sub { return 1 };
		local *subs::weather_place_misses = sub { return {} };
		local *subs::weather_provider_for = sub { return 'ec' };
		local *subs::weather_ec_find_city = sub {
			my ($lat, $lon, $agent) = @_;
			my $tx = eval { $agent->get("https://127.0.0.1:$port/") };
			$tls_error = $tx ? ($tx->error ? ($tx->error->{'message'} // 'refused') : '') : 'exception';
			return { name => 'Nowhere' };
		};
		$name = subs::weather_place_lookup(51.5, -0.1);
	}

	ok($up, 'the self-signed server came up');
	is($name, 'Nowhere', 'the EC city lookup still runs');
	my $permissive = Mojo::UserAgent->new(connect_timeout => 3)->insecure(1)
		->get("https://127.0.0.1:$port/");
	ok(!$permissive->error, 'the server answers when verification is disabled');
	ok(length $tls_error, 'the EC weather user agent refuses the self-signed certificate')
		or diag('the handshake succeeded, so insecure(1) is still applied');

	kill 'TERM', $pid;
	waitpid($pid, 0);
}

{
	my $locs = Mojo::JSON::encode_json([
		{ uuid => 'a', name => 'Cottage', lat => 45, lon => -79 },
		{ uuid => 'b', name => '44.2000, -80.2000', lat => 44.200, lon => -80.200 },
		{ uuid => 'c', name => 'Location 44.0000, -80.0000', lat => 44, lon => -80 },
	]);
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $locs if $q->{'app'} eq 'weather' && $q->{'setting'} eq 'locations';
		return Mojo::JSON::encode_json({ '44.20,-80.20' => 'Sample Town' }) if $q->{'setting'} eq 'place_names';
		return undef;
	};
	local *subs::db_query = sub {
		my ($q) = @_;
		return bless { rows => [ { value => $locs } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'locations'/;
		return bless { rows => [] }, 'FakeResult';
	};
	my $labels = subs::weather_location_labels();
	is($labels->{'a'}, 'Cottage', 'a place the person named keeps that name');
	is($labels->{'b'}, 'Sample Town', 'a coordinate name reads as the provider place');
	is($labels->{'c'}, 'Saved location 1', 'a nameless place is numbered, never a coordinate');
}

# --- recording a place names it, and renames a saved coordinate --------------
{
	my %store;
	my %cache;
	my $now = 1794010000000;
	$store{'setting|weather|locations'} = Mojo::JSON::encode_json([
		{ uuid => 'abc', name => '44.1000, -80.1000', lat => 44.10, lon => -80.10 },
	]);
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::random_string_creator = sub { 'newrule' };
	local *subs::db_query = sub {
		my ($q) = @_;
		return bless { rows => [ { value => $store{'setting|weather|locations'} } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'locations'/ && $store{'setting|weather|locations'};
		return bless { rows => [] }, 'FakeResult';
	};
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::cache_get = sub {
		my ($q) = @_;
		return $cache{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') };
	};
	local *subs::cache_set = sub {
		my ($q, $value) = @_;
		$cache{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') } = $value;
		return 1;
	};
	local *subs::controller_builder = sub { return bless {}, 'FakeController' };
	local *subs::weather_observe_leader = sub { 1 };
	local *Manager::appt_measure_writer = sub { return 'measure-uuid' };
	my $result = subs::weather_observe_record({
		current => { condition => 'Rain' },
		location_name => 'Sample City',
		lat => 44.10, lon => -80.10,
	}, { location => 'loc:abc' });
	is($result->{'ok'}, 1, 'the observation is recorded');
	my $names = Mojo::JSON::decode_json($store{'setting|weather|place_names'} // '{}');
	is($names->{'44.10,-80.10'}, 'Sample City', 'the reading names its place');
	my $locs = Mojo::JSON::decode_json($store{'setting|weather|locations'});
	is($locs->[0]{'name'}, 'Sample City', 'and a coordinate-named saved place takes the name');
	is($locs->[0]{'uuid'}, 'abc', 'keeping its uuid');
}

# --- a fix becomes a place you can anchor or delete --------------------------
{
	my %store;
	no warnings 'redefine';
	local *subs::rightNow = sub { 1794020000000 };
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::random_string_creator = sub { 'fallbackplace' };
	local *subs::db_query = sub {
		my ($q) = @_;
		return bless { rows => [ { value => $store{'setting|weather|locations'} } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'locations'/ && $store{'setting|weather|locations'};
		return bless { rows => [] }, 'FakeResult';
	};
	my $place = subs::weather_location_for_fix(44.0000, -80.0000, 'Demo Shores', { create => 1, seen => 1794020000000 });
	ok($place, 'a fix becomes a place');
	is($place->{'name'}, 'Demo Shores', 'named by the provider');
	is($place->{'auto'}, 1, 'marked automatic');
	is($place->{'anchor'}, 0, 'and not anchored');
	is(subs::weather_place_match_km(), 30, 'a saved place is matched within thirty kilometres');
	my $near_km = subs::weather_saved_place_km(44.2000, -80.0000);
	ok(defined $near_km && $near_km > 20 && $near_km < 25, 'a nearby fix measures its distance to the saved place');
	my $again = subs::weather_location_for_fix(44.0007, -80.0006, 'Demo Shores', { create => 1 });
	is($again->{'uuid'}, $place->{'uuid'}, 'the same ground keeps one place');
	my $saved = subs::weather_location_save('Demo Town', 44.0001, -79.9999, { anchor => 1, auto => 0 });
	my $demotown = subs::weather_location_find($saved->{'uuid'});
	is($demotown->{'uuid'}, $place->{'uuid'}, 'naming the ground reuses the auto place');
	is($demotown->{'name'}, 'Demo Town', 'and keeps the name the person gave it');
	is($demotown->{'anchor'}, 1, 'the place is anchored');
	my $found = subs::weather_location_for_fix(44.0001, -80.0001, 'Demo Shores', { create => 0 });
	is($found->{'uuid'}, $place->{'uuid'}, 'a later fix lands on the anchored place');
	is($found->{'name'}, 'Demo Town', 'and does not take the provider name back');
	my $toggled = subs::weather_location_anchor($place->{'uuid'}, 0);
	is($toggled->{'anchor'}, 0, 'the anchor can be turned off again');
	is(scalar @{ $toggled->{'locations'} }, 1, 'and the place is still listed');
	my $near = subs::weather_location_for_fix(44.2000, -80.0000, 'Nearby', { create => 0 });
	is($near->{'uuid'}, $place->{'uuid'}, 'a fix within thirty kilometres is the same place');
	my $far = subs::weather_location_for_fix(44.6000, -80.0000, 'Faraway', { create => 1 });
	isnt($far->{'uuid'}, $place->{'uuid'}, 'a fix beyond thirty kilometres is a new place');
}

# --- the home plate is the house's own station -------------------------------
{
	my %store;
	no warnings 'redefine';
	local *subs::db_query = sub {
		my ($q) = @_;
		return bless { rows => [ { value => $store{'home_plate'} } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'home_plate'/ && $store{'home_plate'};
		return bless { rows => [ { value => $store{'locations'} } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'locations'/ && $store{'locations'};
		return bless { rows => [] }, 'FakeResult';
	};
	$store{'home_plate'} = Mojo::JSON::encode_json({ latitude => '44.0001', longitude => '-80.0000' });
	$store{'locations'} = Mojo::JSON::encode_json([
		{ uuid => 'demotown', name => 'Demo Town', lat => 44.0000, lon => -80.0000, anchor => 1 },
	]);
	my $plate = subs::weather_home_plate();
	is($plate->{'from'}, 'home', 'the home app plate is the house');
	is($plate->{'lat'}, 44.0001, 'and carries its latitude');
	my $home_place = subs::weather_home_place();
	is($home_place->{'uuid'}, 'demotown', 'the picker finds the place at the home plate');
	$store{'home_plate'} = '';
	$plate = subs::weather_home_plate();
	is($plate->{'from'}, 'anchor', 'without a plate the anchored place is the house');
	is($plate->{'uuid'}, 'demotown', 'and names that place');
	is(subs::weather_home_place()->{'uuid'}, 'demotown', 'and stands in for the marked entry');
	$store{'locations'} = Mojo::JSON::encode_json([]);
	is(subs::weather_home_place(), undef, 'no plate and no anchor has no place to mark');
}

{
	no warnings 'redefine';
	local *subs::weather_locations = sub { [] };
	is(subs::weather_saved_place_km(44.0000, -80.0000), undef, 'no saved place has no distance');
}

# --- moving the home plate unanchors the old home ----------------------------
{
	my %store = (home_place => 'demotown');
	my %anchors;
	no warnings 'redefine';
	local *subs::rightNow = sub { 1794030000000 };
	local *subs::weather_home_place = sub { { uuid => 'farcity', name => 'Far City', lat => 45.20, lon => -80.20 } };
	local *subs::weather_location_find = sub {
		return { uuid => 'demotown', name => 'Demo Town', lat => 44.0000, lon => -80.0000, anchor => 1 } if $_[0] eq 'demotown';
		return { uuid => $_[0], name => uc $_[0], anchor => 0 };
	};
	local *subs::weather_location_anchor = sub { my ($u, $a) = @_; $anchors{$u} = $a; return { anchor => $a }; };
	local *subs::db_query = sub {
		return bless { rows => [ { value => $store{'home_place'} } ] }, 'FakeResult'
			if ($_[0] // '') =~ /setting = 'home_place'/ && $store{'home_place'};
		return bless { rows => [] }, 'FakeResult';
	};
	local *subs::setting_setter = sub { my ($q) = @_; $store{ $q->{'setting'} } = $q->{'value'}; return 1; };
	my $place = subs::weather_home_place_sync();
	is($place->{'uuid'}, 'farcity', 'the new home plate is the home place');
	is($anchors{'demotown'}, 0, 'the old home is unanchored');
	is($store{'home_place'}, 'farcity', 'and the new home is remembered');
	%anchors = ();
	subs::weather_home_place_sync();
	ok(!exists $anchors{'farcity'} && !exists $anchors{'demotown'}, 'the same home is left alone');
	$store{'home_place'} = 'demotown';
	delete $anchors{'demotown'};
	local *subs::weather_location_find = sub { { uuid => 'demotown', anchor => 0 } };
	subs::weather_home_place_sync();
	ok(!exists $anchors{'demotown'}, 'an old home that was already unanchored is not rewritten');
}

# --- the display name follows the home, but not a name you chose -------------
{
	my %store = (
		home_label => 'Demo Town Weather',
		text_weather => 'Demo Town Weather',
		text_weather_station => 'Demo Town Weather',
	);
	no warnings 'redefine';
	local *subs::db_query = sub {
		my ($q, @args) = @_;
		return bless { rows => [ { value => $store{'home_label'} } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'home_label'/ && $store{'home_label'};
		if (($q // '') =~ /setting = 'notification_text'/) {
			my $app = $args[0] // '';
			return bless { rows => [ { value => $store{"text_$app"} } ] }, 'FakeResult'
				if defined $store{"text_$app"} && length $store{"text_$app"};
			return bless { rows => [] }, 'FakeResult';
		}
		return bless { rows => [] }, 'FakeResult';
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ $q->{'setting'} } = $q->{'value'};
		$store{ 'text_' . $q->{'app'} } = $q->{'value'} if ($q->{'setting'} // '') eq 'notification_text';
		return 1;
	};
	local *subs::format_name = sub { return $_[0] eq 'weather_station' ? 'Weather Station' : 'Weather'; };
	local *subs::ui = sub { return $_[0] // ''; };
	subs::weather_home_name_sync({ name => 'Far City' });
	is($store{'text_weather'}, 'Far City Weather', 'the weather app follows the new home');
	is($store{'text_weather_station'}, 'Far City Weather', 'and the station display name too');
	is($store{'home_label'}, 'Far City Weather', 'and the remembered label moves');
	$store{'text_weather'} = 'My Weather';
	$store{'text_weather_station'} = 'Demo Town Weather';
	$store{'home_label'} = 'Demo Town Weather';
	subs::weather_home_name_sync({ name => 'Demo City' });
	is($store{'text_weather'}, 'My Weather', 'a name the person chose is left alone');
	is($store{'text_weather_station'}, 'Demo City Weather', 'a name still tracking the home follows');
	$store{'home_label'} = 'Demo City Weather';
	subs::weather_home_name_sync({ name => '45.2000, -80.2000' });
	is($store{'home_label'}, 'Demo City Weather', 'an unnamed place does not move the label');
}

# --- the scheduled pass keeps an anchored place, not its covered phone -------
{
	no warnings 'redefine';
	local *subs::weather_observe_prepare = sub { {} };
	local *subs::weather_automation_rules = sub { [ { location => '' } ] };
	local *subs::weather_measure_rules = sub { [] };
	local *subs::weather_locations = sub { [ { uuid => 'demotown', name => 'Demo Town', lat => 44.0000, lon => -80.0000, anchor => 1 } ] };
	local *subs::weather_device_fixes = sub { [ { signatorial => 'phone', lat => 44.0000, lon => -80.0000 } ] };
	my $keys = subs::weather_rule_locations();
	is_deeply($keys, ['loc:demotown'], 'the anchored place keeps its pass and the covered phone is not doubled');
	local *subs::weather_device_fixes = sub { [ { signatorial => 'phone', lat => 44.00, lon => -80.00 } ] };
	$keys = subs::weather_rule_locations();
	is_deeply($keys, ['loc:demotown'], 'a phone away from the anchor is not a station of its own');
}

# --- a reading carries the place, and an anchored place is written as itself -
{
	my %store;
	my %cache;
	my @written;
	no warnings 'redefine';
	local *subs::rightNow = sub { 1794020000000 };
	local *subs::weather_observe_leader = sub { 1 };
	local *subs::weather_observe_prepare = sub { {} };
	local *subs::weather_automation_rules = sub { [] };
	local *subs::weather_measure_rules = sub { [] };
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::cache_get = sub {
		my ($q) = @_;
		return $cache{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') };
	};
	local *subs::cache_set = sub {
		my ($q, $v) = @_;
		$cache{ join('|', $q->{'app'}, $q->{'context'}, $q->{'subcontext'} // '') } = $v;
		return 1;
	};
	local *subs::controller_builder = sub { bless {}, 'FakeController' };
	local *Manager::appt_measure_writer = sub {
		my ($c, $data) = @_;
		push @written, { %{$data} };
		return 'measure-uuid';
	};
	local *subs::db_select = sub { bless { rows => [] }, 'FakeResult' };
	local *subs::db_query = sub {
		my ($q) = @_;
		return bless { rows => [ { value => $store{'setting|weather|locations'} } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'locations'/ && $store{'setting|weather|locations'};
		return bless { rows => [] }, 'FakeResult';
	};
	$store{'setting|weather|locations'} = Mojo::JSON::encode_json([
		{ uuid => 'demotown', name => 'Demo Town', lat => 44.0000, lon => -80.0000, anchor => 1, auto => 0 },
	]);
	my $r = subs::weather_observe_record({
		current => { condition => 'Rain', temperature => 7 },
		location_name => 'Demo Shores', lat => 44.0000, lon => -80.0000,
	}, { location => 'dev:phone', force => 1 });
	is($r->{'ok'}, 1, 'the anchored reading is recorded');
	is($written[0]{'place'}, 'loc:demotown', 'the reading carries the anchored place');
	is($written[0]{'location'}, 'loc:demotown', 'and is written as the place, not the phone');
	is($cache{'weather|observe|last'}{'place_key'}, 'loc:demotown', 'the last observation points History at the place');

	$store{'setting|weather|locations'} = Mojo::JSON::encode_json([
		{ uuid => 'democity', name => 'Demo City', lat => 44.00, lon => -80.00, anchor => 0, auto => 1 },
	]);
	@written = ();
	$r = subs::weather_observe_record({
		current => { condition => 'Cloudy', temperature => 12 },
		location_name => 'Demo City', lat => 44.00, lon => -80.00,
	}, { location => 'dev:phone', force => 1 });
	is($r->{'ok'}, 1, 'the visiting reading is recorded');
	is($written[0]{'place'}, 'loc:democity', 'it carries the place it was taken at');
	is($written[0]{'location'}, 'dev:phone', 'the rule key stays the phone for a place that is not anchored');
	is($cache{'weather|observe|last'}{'place_key'}, 'loc:democity', 'and History follows the visiting place');
}

# --- deleting a place takes its readings with it ----------------------------
{
	my %store;
	my @tombstoned;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	$store{'setting|weather|locations'} = Mojo::JSON::encode_json([
		{ uuid => 'democity', name => 'Demo City', lat => 44.00, lon => -80.00, auto => 1 },
	]);
	local *subs::db_query = sub {
		my ($q) = @_;
		return bless { rows => [ { value => $store{'setting|weather|locations'} } ] }, 'FakeResult'
			if ($q // '') =~ /setting = 'locations'/ && $store{'setting|weather|locations'};
		return bless { rows => [
			{ uuid => 'row1', measures => Mojo::JSON::encode_json([{ condition => 'Rain', place => 'loc:democity', location => 'dev:phone' }]) },
			{ uuid => 'row2', measures => Mojo::JSON::encode_json([{ condition => 'Rain', location => 'loc:democity' }]) },
			{ uuid => 'row3', measures => Mojo::JSON::encode_json([{ condition => 'Rain', place => 'loc:other' }]) },
		] }, 'FakeResult' if ($q // '') =~ /from appointments/;
		return bless { rows => [] }, 'FakeResult';
	};
	local *subs::records_tombstone = sub { push @tombstoned, $_[1]; return 1 };
	local *subs::cache_get = sub { {} };
	local *subs::cache_delete = sub { 1 };
	my $out = subs::weather_location_delete('democity');
	is($out->{'deleted_readings'}, 2, 'the place takes its readings with it');
	is_deeply(\@tombstoned, ['row1', 'row2'], 'and tombstones each one');
	is(scalar @{ $out->{'locations'} }, 0, 'the place is gone from the picker');
}

# --- the one-day history reads hourly ----------------------------------------
{
	my $now = 1794010000000;
	my $rows = [
		{ timestamp => $now - 7200000, measures => Mojo::JSON::encode_json([{ ts => '' . ($now - 7200000), temperature => '10' }]) },
		{ timestamp => $now - 7200000, measures => Mojo::JSON::encode_json([{ ts => '' . ($now - 7200000), condition => 'light_rain' }]) },
		{ timestamp => $now - 3600000, measures => Mojo::JSON::encode_json([{ ts => '' . ($now - 3600000), temperature => '14' }]) },
	];
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::db_query = sub { return bless { rows => $rows }, 'FakeResult' };
	my $hours = subs::weather_history_hourly('weather', 24);
	is(scalar @{$hours}, 2, 'the last day folds into one row per hour');
	is($hours->[0]{'temperature'}, 10, 'the first hour averages its readings');
	is($hours->[0]{'condition'}, 'Light rain', 'and keeps the condition its readings named');
	is($hours->[1]{'temperature'}, 14, 'the next hour has its own temperature');

	my $place_rows = [
		{ timestamp => $now - 3600000, measures => Mojo::JSON::encode_json([{ ts => '' . ($now - 3600000), temperature => '10', location => 'dev:phone' }]) },
		{ timestamp => $now - 3600000, measures => Mojo::JSON::encode_json([{ ts => '' . ($now - 3600000), temperature => '2', location => 'loc:cabin' }]) },
		{ timestamp => $now - 7200000, measures => Mojo::JSON::encode_json([{ ts => '' . ($now - 7200000), temperature => '9' }]) },
	];
	$rows = $place_rows;
	my $phone_hours = subs::weather_history_hourly('weather_station', 24, 'dev:phone');
	is(scalar @{$phone_hours}, 2, 'the phone day skips the cabin reading');
	is($phone_hours->[0]{'temperature'}, 9, 'a reading from before places were recorded is kept');
	is($phone_hours->[1]{'temperature'}, 10, 'and the phone hour is its own');
	my $cabin_hours = subs::weather_history_hourly('weather_station', 24, 'loc:cabin');
	is(scalar @{$cabin_hours}, 2, 'the cabin day skips the phone reading');
	is($cabin_hours->[1]{'temperature'}, 2, 'and keeps only its own hour');
}

# --- the automation tab is wired into the app --------------------------------
my $routes_auto = read_file("$root/lib/JawnOS/Routes/manager_weather.pm");
like($routes_auto, qr{/manager/weather/automations\b}, 'the automation state route exists');
like($routes_auto, qr{/manager/weather/automation\b}, 'the automation save route exists');
like($routes_auto, qr{/manager/weather/observe\b}, 'the observe-now route exists');
my $controller_auto = read_file("$root/lib/JawnOS/Controller/manager_weather.pm");
like($controller_auto, qr/sub action_52015\b/, 'the automation state action exists');
like($controller_auto, qr/sub action_52016\b/, 'the automation save action exists');
like($controller_auto, qr/sub action_52017\b/, 'the observe-now action exists');
unlike($controller_auto, qr/weather_observe_record/, 'looking at a place does not record it');
like($controller_auto, qr/home_uuid/, 'the page finds the home plate for the picker');
like($controller_auto, qr/manual => 1/, 'Check now and opening the page act at once');
like($controller_auto, qr/migrate => 1/, 'the first observation migrates the rain and snow rules');
like($controller_auto, qr/weather_measure_rule_evaluate\(\$values, \[\], /, 'opening the page applies the rules without recording');

my $page = read_file("$root/templates/apps/weather.html.ep");
like($page, qr/data-tab="automations"/, 'the page has an Automations tab');
like($page, qr{apps/weather/automations}, 'the page includes the Automations panel');
like($page, qr/id="weather_check_here"/, 'the page offers one check where you are');
like($page, qr/data-home="1"/, 'the home plate is marked in the picker');
like($page, qr/Home, always checked/, 'and says it is always checked');
my $weather_script = read_file("$root/public/js/manager/weather.js");
like($weather_script, qr/weatherCheckHere/, 'and the script keeps that reading');
like($weather_script, qr/Always checked/, 'the anchor button marks the home plate always checked');
like($weather_script, qr/data-home/, 'the script knows the home entry');
my $auto_partial = read_file("$root/templates/apps/weather/automations.html.ep");
like($auto_partial, qr/id="weather_automation_list"/, 'the panel has a rule list');
like($auto_partial, qr/id="weather_automation_check"/, 'the panel can check now');
my $core_auto = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like($core_auto, qr{/js/manager/weather_automation\.js}, 'the lazy app loads the automation script');
like($core_auto, qr{weather\s*=>\s*\[qw\(/js/manager/weather\.js /js/manager/weather_history\.js /js/manager/weather_automation\.js /js/manager/weather_map\.js /js/manager/weather_sources\.js /js/manager/weather_radar\.js\)\]}, 'the automation, map, radar and sources scripts are in the Weather chunk');
my $loader_auto = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader_auto, qr/JawnOS::Domain::WeatherAutomation' for qw\([^)]*weather_observe_record/, 'the domain loader maps the observer');
my $president = read_file("$root/perl/utility_jobs.pl");
like($president, qr/weather_observe_tick/, 'the utility attaches the weather observer');
my $defaults = read_file("$root/perl/gb/01_state_and_defaults.pl");
like($defaults, qr/'weather_observe'\s*=>\s*\{/, 'the observer has a scheduled slot');

# --- the location picker and the hourly history are wired --------------------
like($routes_auto, qr{/manager/weather/location\b}, 'the saved-location route exists');
like($routes_auto, qr{/manager/weather/measure_rule\b}, 'the measurement-rule route exists');
like($controller_auto, qr/sub action_52018\b/, 'the saved-location action exists');
like($controller_auto, qr/sub action_52019\b/, 'the measurement-rule action exists');
like($routes_auto, qr{/manager/weather/location/anchor\b}, 'the anchor route exists');
like($controller_auto, qr/sub action_52324\b/, 'and its action');
like($controller_auto, qr/weather_location_save/, 'the page saves a location through the domain');
like($page, qr/id="weather_location_add"/, 'the location dropdown has an Add button');
my ($sticky_bar) = $page =~ m{(<div id="weather_toolbar">.*?</div>)}s;
ok($sticky_bar, 'the pinned bar is the toolbar');
like($sticky_bar, qr/id="weather_device"/, 'the pinned bar holds the location dropdown');
like($sticky_bar, qr/id="weather_location_add"/, 'and the Add button');
unlike($sticky_bar, qr/id="weather_location_delete"/, 'the other controls are not pinned');
like($page, qr{<div id="weather_actions">.*?id="weather_location_delete"}s, 'they scroll with the tab in their own row');
like($page, qr/weather_stamp_text/, 'the dropdown uses the new date stamp');
like($page, qr{apps/weather/map}, 'the page includes the map view');
my $map_partial = read_file("$root/templates/apps/weather/map.html.ep");
like($map_partial, qr/id="weather_map_canvas"/, 'the map view has a canvas');
like($map_partial, qr/id="weather_map_save" disabled/, 'Save waits for a position');
like($map_partial, qr/id="weather_map_cancel"/, 'the map can be cancelled');
my $map_js = read_file("$root/public/js/manager/weather_map.js");
like($map_js, qr{/manager/travel/continent}, 'the picker uses the Travel map data');
like($map_js, qr{/manager/weather/location}, 'the picker saves the location');
like($map_js, qr/weatherPickerFlag/, 'the picker draws a flag');
my $engine_js = read_file("$root/public/js/manager/mapengine/01_engine.js");
like($engine_js, qr/project:\s*function/, 'the map engine can project the flag position');
like($core_auto, qr{/js/manager/weather_map\.js}, 'the lazy app loads the map script');

my $history_partial = read_file("$root/templates/apps/weather/history.html.ep");
like($history_partial, qr/<option value="1"/, 'the history range has a one-day option');
my $history_js = read_file("$root/public/js/manager/weather_history.js");
like($history_js, qr/weatherHistoryHourChart/, 'the history draws an hourly chart');
like($history_js, qr/weatherHistoryHourTable/, 'the history lists hourly readings');
like($loader_auto, qr/weather_history_hourly/, 'the domain loader maps the hourly reader');
like($loader_auto, qr/weather_location_save/, 'the domain loader maps the location writer');
like($loader_auto, qr/weather_measure_rule_save/, 'the domain loader maps the measurement rule writer');

like($auto_partial, qr/id="weather_measure_list"/, 'the Automations tab lists measurement rules');
like($auto_partial, qr/id="weather_measure_form"/, 'the Automations tab has a measurement form');
like($auto_partial, qr/id="weather_measure_condition_add"/, 'a rule can hold more than one condition');
like($auto_partial, qr/id="weather_measure_command"/, 'a rule can run a command');

# --- a rule can be scoped to a place, and the app field suggests apps -------
like($auto_partial, qr/id="weather_automation_location"/, 'the condition form picks the place a rule is about');
like($auto_partial, qr/id="weather_measure_location"/, 'the measurement form picks the place too');
like($auto_partial, qr/id="weather_automation_app" list="weather_app_options"/, 'the app field suggests existing apps');
like($auto_partial, qr/id="weather_measure_app" list="weather_app_options"/, 'and so does the measurement form');
like($auto_partial, qr/<datalist id="weather_app_options"><\/datalist>/, 'the suggestions have a datalist');
my $auto_js = read_file("$root/public/js/manager/weather_automation.js");
like($auto_js, qr/weatherAutomationLocations/, 'the script fills the place pickers');
like($auto_js, qr/data\.apps/, 'and the app suggestions');
like($auto_js, qr/location_label/, 'a saved rule shows its place in the sentence');
like($auto_partial, qr/id="weather_measure_hold"/, 'the measurement form offers the stop hold');
like($auto_js, qr/hold_check/, 'and saves it with the rule');
like($loader_auto, qr/weather_rule_location_normalize/, 'the domain loader maps the place normaliser');
like($loader_auto, qr/weather_rule_locations/, 'and the places the tick covers');

# --- the picker reads places, not coordinates --------------------------------
like($page, qr/\$places/, 'the page is handed place groups');
like($page, qr/data-seen=/, 'an option keeps the fix time for the place label');
like($page, qr/devices_text/, 'and names the machines in a group for the tooltip');
like($page, qr/location_labels/, 'a saved place is shown by its label');
my $weather_js = read_file("$root/public/js/manager/weather.js");
like($weather_js, qr/weatherPlaceLabel/, 'the app names the selected place from the provider');
unlike($map_js, qr/toFixed\(4\)/, 'the map does not fill a coordinate as the name');
like($map_js, qr/response\.labels/, 'the map uses the named place after a save');
like($loader_auto, qr/weather_place_groups/, 'the domain loader maps the place groups');
like($loader_auto, qr/weather_location_labels/, 'and the saved-place labels');
my $now_partial = read_file("$root/templates/apps/weather/now.html.ep");
like($now_partial, qr/14-day forecast/, 'the Now tab promises fourteen days');
like($now_partial, qr/Next 24 hours/, 'and names the hourly strip');
like($weather_js, qr/i < 14/, 'the script draws fourteen days');
like($weather_js, qr/weatherDayToggle/, 'a forecast day opens its detail, and a second press hides it');
like($weather_js, qr/weatherDayDetail/, 'the detail is built from the day and its hours');
like($weather_js, qr/weatherHoursByDate/, 'the hourly forecast is grouped by the day it belongs to');
like($weather_js, qr/weatherHoursNext/, 'the hourly strip starts at the hour one hour from now');
like($weather_js, qr/weatherHourLabelAt/, 'and labels each hour in the reader\'s own clock');
like($weather_js, qr/weatherPrecipWindows/, 'the detail names when precipitation is likely');
like($weather_js, qr/weatherTempTrend/, 'and the warmest and coolest hours');
like($weather_js, qr/weatherDayChart/, 'the day detail draws a small temperature chart');
like($weather_js, qr/function weatherWet/, 'the likely-precipitation threshold is shared');
like($weather_js, qr/weather_day_chart_wet/, 'and the chart shades the hours precipitation is likely');
like($weather_js, qr/Hourly temperature for the day/, 'and labels the chart for assistive tech');
like($weather_js, qr/aria-expanded/, 'the day row reports whether it is open');
like($loader, qr/weather_reverse_geocode/, 'the domain loader maps the reverse geocoder');
like($loader, qr/weather_daily_extend/, 'and the daily extension');

# --- the tab's own style is inside a <style> tag -----------------------------
my $weather_style = read_file("$root/templates/apps/weather/style.html.ep");
like($weather_style, qr/^<style>/m, 'the style partial opens a style element');
like($weather_style, qr{</style>\s*$}m, 'and closes it, so the page does not print CSS');
like($weather_style, qr/#weather_toolbar \{[^}]*position: sticky/, 'the location dropdown and Add stay at the top while a tab scrolls');
like($weather_style, qr/#weather_toolbar \{[^}]*background: var\(--panel\)/, 'and hides the tab scrolling under it');
like($weather_style, qr/\.weather_day_detail\.open/, 'the day detail stays hidden until the row is opened');
like($weather_style, qr/\.weather_day_chart svg/, 'the day chart gets a compact height');
like($weather_style, qr/\.weather_day_chart_wet/, 'with a soft band behind the line');

# --- saving, restoring and the strip ----------------------------------------
like($routes_auto, qr{/manager/weather/location/delete\b}, 'the delete route exists');
like($controller_auto, qr/sub action_52323\b/, 'and its action');
like($auto_partial, qr/class="weather_location_delete"/, 'the rule forms offer Delete beside At');
like($page, qr/id="weather_location_delete"/, 'the toolbar offers Delete too');
like($weather_js, qr/weatherLocationDelete/, 'the script deletes a saved place');
like($page, qr/id="weather_location_anchor"/, 'the toolbar offers Anchor');
like($weather_js, qr/weatherLocationAnchor/, 'the script toggles an anchor');
like($map_partial, qr/id="weather_map_anchor"/, 'the map offers Keep recording here');
like($map_js, qr/weather_map_anchor/, 'and sends it with the save');
like($loader_auto, qr/weather_location_for_fix/, 'the domain loader maps the fix-to-place helper');
like($loader_auto, qr/weather_location_anchor/, 'and the anchor writer');
like($weather_js, qr/weatherDateStamp/, 'the day rows carry a month/day/year stamp');
like($weather_js, qr/weatherPlaceText/, 'the place line uses the local station name');
like($weather_js, qr/See the full report/, 'the alert links to its report');
like($weather_js, qr/weather_alert_meta/, 'and shows the issue and expiry');
like($weather_js, qr/weather_alert_areas/, 'the alert shows where the statement is in effect');
like($weather_js, qr/weather_alert_toggle/, 'the statement body is an accordion');
like($weather_js, qr/weatherAlertToggle/, 'and the title toggles it');
like($weather_js, qr/weatherAlertLabel/, 'the accordion uses the statement first line');
like($weather_js, qr/data-alert-group="space"/, 'a space weather alert is an accordion of its own group');
like($weather_js, qr/weather_space_alert/, 'and wears the regular alert card class');
like($weather_js, qr/weatherDayName/, 'and a weekday name');
like($weather_js, qr/weatherLoading/, 'the app asks once at a time');
like($weather_style, qr/overscroll-behavior-x/, 'the hourly strip scrolls sideways');
like($weather_style, qr/white-space: pre-wrap/, 'the statement body keeps its line breaks');
like($weather_style, qr/\.weather_alert_body\.open/, 'the statement body opens from the accordion');
my $windows_storage = read_file("$root/public/js/manager/windows/01_storage.js");
like($windows_storage, qr/i == 'weather'/, 'a restored Weather window uses its opener');
my $windows_js = read_file("$root/public/js/manager/windows.js");
like($windows_js, qr/weatherLoad\(\)/, 'a refreshed Weather window asks again');
my $defaults_t = read_file("$root/perl/gb/01_state_and_defaults.pl");
like($defaults_t, qr/'weather_observe'\s*=>\s*\{\s*interval\s*=>\s*60 \* 60/, 'the observer runs every hour');
like($loader, qr/weather_location_delete/, 'the domain loader maps the delete');
like($loader, qr/weather_observe_leader/, 'and the household leader');


# --- sources: Closest stations, the barometer and the next nearest -----------
{
	my $obs = {
		stationID => 'IDEMO001', neighborhood => 'Demo Town',
		obsTimeUtc => '2026-11-13T15:24:08Z', lat => 44.0157, lon => -80.0061,
		humidity => 82, winddir => 46, qcStatus => 1,
		metric => {
			temp => 3.7, heatIndex => 3.7, dewpt => 0.8, windSpeed => 12.2,
			windGust => 14.3, pressure => 1006.77, precipRate => 0, precipTotal => 0,
		},
	};
	my $pws = subs::weather_pws_normalize($obs, 1.9);
	is($pws->{'id'}, 'IDEMO001', 'the station keeps its id');
	is($pws->{'name'}, 'Demo Town', 'and its neighbourhood');
	is($pws->{'temperature'}, 3.7, 'the station reads the temperature');
	is($pws->{'humidity'}, 82, 'and the humidity');
	is($pws->{'wind_direction'}, 'NE', 'and turns the bearing into a compass point');
	is($pws->{'pressure_unit'}, 'hPa', 'the barometer stays in hPa for the app');
	is($pws->{'precip_rate'}, 0, 'the station reads the rain rate');
	ok((grep { $_ eq 'precip_rate' } @{ $pws->{'measures'} }), 'the measures list names the rain gauge');
}

{
	my $now = 1794582000000;
	my $pick = {
		barometer => {
			id => 'IDEMO002', name => 'Demo Park', distance_km => 0.33,
			pressure => 1003.05, pressure_unit => 'hPa',
			observed_at => $now - 60000, observed_text => '2026-11-13T15:24:54Z',
		},
		other => {
			id => 'IDEMO001', name => 'Demo Town', distance_km => 1.9,
			temperature => 3.6, humidity => 82, wind_speed => 10, wind_gust => 13,
			wind_direction => 'NE', dew_point => 0.8, precip_rate => 0, precip_total => 9.5,
			observed_at => $now - 60000, observed_text => '2026-11-13T15:24:08Z',
		},
	};
	my $base = {
		provider => 'ec', provider_label => 'Environment Canada',
		current => { condition => 'Light Rain', temperature => 1.4, pressure => 101.3, pressure_unit => 'kPa', glyph => '🌧️' },
		hourly => [ { temperature => 1 } ], daily => [],
	};
	my $merged = subs::weather_pws_merge($base, $pick);
	is($merged->{'provider'}, 'closest', 'the merged reading names the stations');
	is($merged->{'pws'}{'barometer'}{'id'}, 'IDEMO002', 'the nearest station supplies the barometer');
	is($merged->{'pws'}{'other'}{'id'}, 'IDEMO001', 'the next nearest supplies the other readings');
	is($merged->{'current'}{'pressure'}, 1003.05, 'the barometer overrides the city pressure');
	is($merged->{'current'}{'temperature'}, 3.6, 'the other station overrides the city temperature');
	is($merged->{'current'}{'humidity'}, 82, 'and the humidity');
	is($merged->{'current'}{'precip_rate'}, 0, 'the station rain rate rides into the reading');
	is($merged->{'current'}{'precip_total'}, 9.5, 'and the accumulated total');
	is($merged->{'current'}{'condition'}, 'Cloudy', 'a dry local gauge clears the city rain');
	is($merged->{'current'}{'glyph'}, '☁️', 'and changes the glyph');
	is(scalar @{ $merged->{'hourly'} }, 1, 'the forecast rides along unchanged');
}

{
	my $now = 1794582000000;
	my $pick = {
		barometer => { id => 'B', pressure => 1000, observed_at => $now },
		other => { id => 'O', temperature => -1, humidity => 90, precip_rate => 2, observed_at => $now },
	};
	my $merged = subs::weather_pws_merge({ provider => 'ec', current => { condition => 'Cloudy' } }, $pick);
	is($merged->{'current'}{'condition'}, 'Snow', 'precipitation below freezing reads as snow');
	is($merged->{'current'}{'glyph'}, '🌨️', 'with the snow glyph');
	$pick->{'other'}{'temperature'} = 3;
	$merged = subs::weather_pws_merge({ provider => 'ec', current => { condition => 'Cloudy' } }, $pick);
	is($merged->{'current'}{'condition'}, 'Rain', 'precipitation above freezing reads as rain');
	is($merged->{'current'}{'glyph'}, '🌧️', 'with the rain glyph');
	is($merged->{'current'}{'precip_rate'}, 2, 'the wet rate is kept for the measurement rules');
}

{
	my $now = 1794582000000;
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::weather_pws_near = sub {
		return { at => $now, stations => [
			{ id => 'NEAR', name => 'Near', distance_km => 0.33 },
			{ id => 'NEXT', name => 'Next', distance_km => 1.9 },
		] };
	};
	local *subs::weather_pws_current = sub {
		my ($id) = @_;
		return {
			id => $id, name => $id, observed_at => $now - 60000,
			pressure => ($id eq 'NEAR' ? 1003 : 1006),
			temperature => ($id eq 'NEXT' ? 3.6 : undef),
			humidity => ($id eq 'NEXT' ? 82 : undef),
			precip_rate => ($id eq 'NEXT' ? 0 : undef),
		};
	};
	my $pick = subs::weather_pws_pick(43, -81);
	is($pick->{'barometer'}{'id'}, 'NEAR', 'the nearest pressure station is the barometer');
	is($pick->{'other'}{'id'}, 'NEXT', 'the next nearest station supplies everything else');
}

{
	my %store = ( 'setting|weather|sources' => Mojo::JSON::encode_json({
		'loc:home' => { mode => 'ec' },
		'dev:phone' => { mode => 'pws', station => 'IDEMO001' },
		'*' => { mode => 'openmeteo' },
	}) );
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	is(subs::weather_source_for('loc:home')->{'mode'}, 'ec', 'a saved place can choose Environment Canada');
	is(subs::weather_source_for('dev:phone')->{'mode'}, 'pws', 'a device can name one station');
	is(subs::weather_source_for('dev:phone')->{'station'}, 'IDEMO001', 'and keeps the station id');
	is(subs::weather_source_for('loc:other')->{'mode'}, 'openmeteo', 'an unset place follows the house default');
	delete $store{'setting|weather|sources'};
	is(subs::weather_source_for('loc:other')->{'mode'}, 'closest', 'and no setting at all is Closest');
	is(subs::weather_source_for('loc:other')->{'station'}, undef, 'Closest carries no station id');
}

{
	my %store;
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$store{ 'setting|' . $q->{'app'} . '|' . $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::weather_pws_api_key = sub { return 'test-key' };
	local *subs::suds_grabber = sub { return '' };
	local *subs::weather_pws_pick = sub { return { error => 'none' } };
	my $saved = subs::weather_sources_save({ location => 'loc:home', mode => 'closest', api_key => 'abc123' });
	is($saved->{'source'}{'mode'}, 'closest', 'Closest saves for the place');
	is($store{'setting|weather|pws_api_key'}, 'abc123', 'and the key is kept as a setting');
	my $map = Mojo::JSON::decode_json($store{'setting|weather|sources'});
	is($map->{'loc:home'}{'mode'}, 'closest', 'the saved map names the place');
	my $bad = subs::weather_sources_save({ location => 'loc:home', mode => 'pws', station => '' });
	ok($bad->{'error'}, 'a named station needs an id');
}

{
	no warnings 'redefine';
	local *subs::weather_fetch_raw = sub {
		return {
			provider => 'ec', provider_label => 'Environment Canada',
			current => { condition => 'Light Rain', temperature => 1 },
		};
	};
	local *subs::weather_pws_pick = sub {
		return {
			barometer => { id => 'B', pressure => 1003 },
			other => { id => 'O', temperature => 3.6, humidity => 82, precip_rate => 0 },
		};
	};
	my $out = subs::weather_fetch(43, -81, { source => { mode => 'closest' } });
	is($out->{'provider'}, 'closest', 'the fetch dispatch reaches the stations');
	is($out->{'forecast_provider'}, 'ec', 'and remembers the forecast provider');
	is($out->{'current'}{'condition'}, 'Cloudy', 'and clears the city rain');
	my $raw = subs::weather_fetch(43, -81, {});
	is($raw->{'provider'}, 'ec', 'no source keeps the provider');
}

like($page, qr/id="weather_location_sources"/, 'the toolbar offers Sources beside Delete');
like($page, qr/name="weather_source_mode"/, 'and the dialog lists the sources');
like($page, qr/id="weather_sources_back"/, 'the Sources dialog has a way back');
like($now_partial, qr/id="weather_source_detail"/, 'the Now card has a line for the stations');
my $sources_js = read_file("$root/public/js/manager/weather_sources.js");
like($sources_js, qr/weatherSourcesOpen/, 'the Sources script opens the dialog');
like($sources_js, qr#/manager/weather/sources#, 'and asks the sources route');
like($sources_js, qr/weather_sources_back/, 'and the Back button closes the dialog');
like($routes_auto, qr{/manager/weather/sources\b}, 'the sources route exists');
like($controller_auto, qr/sub action_52325\b/, 'and its GET action');
like($controller_auto, qr/sub action_52023\b/, 'and its POST action');
like($controller_auto, qr/weather_alert_enrich/, 'the data route fills the alert body');
like($loader, qr/weather_pws_pick/, 'the domain loader maps the station picker');
like($loader, qr/weather_alert_report_parse/, 'and the alert report parser');
like($loader_auto, qr/weather_sources_save/, 'and the source writer');

# --- the Guide's weather wardrobe reads the same forecast --------------------
{
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	my $base = {
		current => { condition => 'Clear' },
		daily => [ { condition => 'Clear', high => 20, low => 10, precip_prob => 0 } ],
		hourly => [],
	};
	is(subs::guide_weather_kind($base), 'clear', 'a mild clear day keeps the calendar outfit');
	my $rain = { %{$base}, daily => [ { condition => 'Light rain', high => 14, low => 8, precip_prob => 80 } ] };
	is(subs::guide_weather_kind($rain), 'rain', 'rain asks for the raincoat and umbrella');
	my $snow = { %{$base}, daily => [ { condition => 'Light snow', high => 2, low => -4, precip_prob => 80 } ] };
	is(subs::guide_weather_kind($snow), 'snow', 'snow asks for the parka');
	my $cold = { %{$base}, daily => [ { condition => 'Clear', high => 9, low => 2, precip_prob => 0 } ] };
	is(subs::guide_weather_kind($cold), 'cold', 'a low at 4 C or below is a parka day');
	my $cold_high = { %{$base}, daily => [ { condition => 'Clear', high => 7, low => 8, precip_prob => 0 } ] };
	is(subs::guide_weather_kind($cold_high), 'cold', 'a high at 7 C is cold even when the night is mild');
	my $hot = { %{$base}, daily => [ { condition => 'Sunny', high => 30, low => 18, precip_prob => 0 } ] };
	is(subs::guide_weather_kind($hot), 'hot', 'a hot day asks for the sun hat');
	my $wet = { %{$base}, daily => [ { condition => 'Overcast', high => 4, low => 0, precip_prob => 60 } ] };
	is(subs::guide_weather_kind($wet), 'snow', 'a wet forecast at freezing is snow');
	my $wet_mild = { %{$base}, daily => [ { condition => 'Overcast', high => 12, low => 5, precip_prob => 60 } ] };
	is(subs::guide_weather_kind($wet_mild), 'rain', 'a wet forecast above freezing is rain');
	my $hourly_rain = { %{$base}, hourly => [ { time => 1_800_000_000_000 + 3600000, condition => 'Drizzle', precip_prob => 20 } ] };
	is(subs::guide_weather_kind($hourly_rain), 'rain', 'an hourly drizzle inside twelve hours is rain');
	my $hourly_snow = { %{$base}, hourly => [ { time => 1_800_000_000_000 + 3600000, condition => 'Snow', precip_prob => 10 } ] };
	is(subs::guide_weather_kind($hourly_snow), 'snow', 'an hourly snow word wins over a clear daily line');
	my $late = { %{$base}, hourly => [ { time => 1_800_000_000_000 + 20 * 3600000, condition => 'Rain', precip_prob => 90 } ] };
	is(subs::guide_weather_kind($late), 'clear', 'rain twenty hours away is not today\'s coat');
}
like($routes_auto, qr{/manager/weather/guide\b}, 'the Guide weather route exists');
like($controller_auto, qr/sub action_52335\b/, 'and its GET action');
like($controller_auto, qr/guide_weather_snapshot/, 'the action reads the house snapshot');
like($controller_auto, qr/guide_weather_kind/, 'and classifies it for the wardrobe');
like($controller_auto, qr/setting => 'guide_weather_clothes'[^\n]*device => 'all'/, 'the weather switch is house-wide');

done_testing();
