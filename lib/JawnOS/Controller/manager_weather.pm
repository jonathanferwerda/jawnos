package Manager;

# manager_weather: the Weather app. The page is a shell; the browser asks
# /manager/weather/data for one coordinate, and the server answers from the
# national service of that country (Environment Canada, NWS) or Open-Meteo.
# The coordinate comes from the house's own GPS fixes in `continent`, so a
# phone in another town gets that town's weather, not a fixed city page.
use strict;
use warnings;
use utf8;

our $log;

# The tab is scoped to the location the toolbar has chosen. The browser sends
# the picker's value ('me', a machine's signatorial, or 'loc:<uuid>'); the
# domain resolves it to the key a rule names, which is the place a machine is
# standing on when that place is anchored or a rule names it.
my $automation_scope = sub {
	my $c = shift;
	my $device = $c->param('device');
	return {} unless defined $device && length $device;
	return {
		device => $device,
		(defined $c->param('lat') ? (lat => $c->param('lat')) : ()),
		(defined $c->param('lon') ? (lon => $c->param('lon')) : ()),
	};
};

# GET /manager/weather
sub action_52320 {
	my $c = shift;
	# A place saved from the map with no name stored a coordinate. Name it now,
	# before the picker is built; the lookup is one request and then cached.
	eval { &subs::weather_location_name_repair() };
	my $fixes = eval { &subs::weather_device_fixes(24 * 60 * 60 * 1000) } || [];
	my $places = eval { &subs::weather_place_groups($fixes) } || [];
	my $locations = eval { &subs::weather_locations() } || [];
	my $location_labels = eval { &subs::weather_location_labels() } || {};
	# The home plate is the first entry in the picker, marked as the always-on
	# station. Resolving it here also handles a move: the old home is unanchored
	# and the new place appears immediately, without waiting for the hourly pass.
	my $home_place = eval { &subs::weather_home_place_sync() };
	my $home_uuid = ref $home_place eq 'HASH' ? ($home_place->{'uuid'} // '') : '';
	my ($me_group) = grep { $_->{'me'} } @{$places};
	my $default = $me_group ? 'me' : (@{$places} ? $places->[0]{'signatorial'} : 'me');
	my $content = $c->render_to_string(
		template => 'apps/weather',
		places => $places,
		locations => $locations,
		location_labels => $location_labels,
		home_uuid => $home_uuid,
		default_device => $default,
	);
	my $contents = &window_maker({
		user_agent => $c->param('user_agent'),
		app => 'weather',
		title => &subs::ui('Weather'),
		contents => $content,
	}, $c->param('timestamp'));
	$c->render(text => $contents);
}

# GET /manager/weather/data
sub action_52321 {
	my $c = shift;
	my $device = $c->param('device') || 'me';
	my $lat = $c->param('lat');
	my $lon = $c->param('lon');
	my $fixes = eval { &subs::weather_device_fixes(24 * 60 * 60 * 1000) } || [];
	my ($use_lat, $use_lon, $label, $seen_at, $location_key);
	my $browser = defined $lat && defined $lon
		&& $lat =~ /^-?\d+(?:\.\d+)?$/ && $lon =~ /^-?\d+(?:\.\d+)?$/
		&& $lat >= -90 && $lat <= 90 && $lon >= -180 && $lon <= 180;
	if ($browser) {
		$use_lat = 0 + $lat;
		$use_lon = 0 + $lon;
		$label = $c->param('source') || &subs::ui('Browser location');
		$seen_at = &subs::rightNow();
		$location_key = 'browser';
	}
	elsif ($device =~ /^loc:([A-Za-z0-9_-]+)$/) {
		my $saved = eval { &subs::weather_location_find($1) };
		unless ($saved) {
			$log->warn("weather data: saved location $device is gone") if $log;
			$c->render(json => {
				error => &subs::ui('That saved location is gone.'),
				devices => $fixes,
			});
			return;
		}
		$use_lat = $saved->{'lat'};
		$use_lon = $saved->{'lon'};
		$label = $saved->{'name'};
		$seen_at = &subs::rightNow();
		$location_key = $device;
	}
	else {
		my $sig = $device eq 'me' ? &subs::signatorial_designer() : $device;
		my $fix = eval { &subs::weather_device_fix($sig) };
		my ($known) = grep { ($_->{'signatorial'} || '') eq $sig } @{$fixes};
		unless ($fix) {
			$log->warn("weather data: no recent GPS fix for $device ($sig)") if $log;
			$c->render(json => {
				error => &subs::ui('No recent GPS fix for this device.'),
				devices => $fixes,
			});
			return;
		}
		$use_lat = $fix->{'lat'};
		$use_lon = $fix->{'lon'};
		$label = $device eq 'me'
			? &subs::ui('This device')
			: (($known && $known->{'label'}) || $device);
		$seen_at = $fix->{'seen'};
		$location_key = 'dev:' . $sig;
	}
	my $source = eval { &subs::weather_source_for($location_key) } || { mode => 'closest' };
	# A browser coordinate has no place key of its own, so its last answer is
	# kept under the coordinate the forecast cache itself is keyed by.
	my $peek_key = $browser ? sprintf('browser:%.2f_%.2f', $use_lat, $use_lon) : $location_key;
	my $want_cached = $c->param('cached') ? 1 : 0;
	my $weather;
	# The last reading kept for this place, with no provider or station call:
	# the whole last answer first, then the forecast cache the hourly pass
	# keeps. It is drawn at once and marked stale; the page then asks again
	# for the newest reading, and a stale answer is never recorded or judged.
	my $last_kept = sub {
		my $kept = eval { &subs::weather_last_data_get($peek_key) }
			|| eval { &subs::weather_fetch($use_lat, $use_lon, { cached_only => 1, source => $source }) };
		return (ref $kept eq 'HASH' && !$kept->{'error'}) ? $kept : undef;
	};
	if ($want_cached) {
		$weather = $last_kept->();
		unless ($weather) {
			$c->render(json => { cached_miss => 1, devices => $fixes });
			return;
		}
	}
	else {
		$weather = eval { &subs::weather_fetch($use_lat, $use_lon, { force => ($c->param('force') ? 1 : 0), source => $source }) };
		unless ($weather && ref $weather eq 'HASH' && !$weather->{'error'}) {
			my $why = (ref $weather eq 'HASH' && $weather->{'error'}) || &subs::ui('Weather is unavailable right now.');
			if (my $kept = $last_kept->()) {
				$log->warn("weather data: fetch for $location_key at $use_lat,$use_lon failed: $why; serving the last reading instead") if $log;
				$weather = $kept;
			}
			else {
				$log->warn("weather data: fetch for $location_key at $use_lat,$use_lon failed: $why") if $log;
				$c->render(json => {
					error => $why,
					devices => $fixes,
				});
				return;
			}
		}
	}
	my $stale = ($want_cached || $weather->{'stale'}) ? 1 : 0;
	$log->info("weather data: no hourly for $location_key from " . ($weather->{'provider'} // ''))
		if $log && !$stale && !@{ $weather->{'hourly'} || [] };
	eval { &subs::weather_alert_enrich($weather) } unless $stale;
	# The moon is arithmetic, not a feed: no scraper, no key, and it works on a
	# new install. The hemisphere only decides which limb is drawn lit.
	$weather->{'moon'} = eval { &subs::moon_current({ timestamp => &subs::rightNow(), lat => $use_lat }) } || {};
	$weather->{'source'} = $label;
	$weather->{'source_at'} = $seen_at;
	$weather->{'source_device'} = $device;
	$weather->{'source_location'} = $location_key;
	# A saved place gets the nearest airport's present weather too; the rule
	# check below reads it before the forecast's condition word.
	if (!$stale && ($location_key // '') =~ /^loc:/) {
		$weather->{'metar'} = eval { &subs::weather_metar_near($use_lat, $use_lon) } || {};
	}
	# The pass keeps the home plate; looking at a place must not quietly save a
	# new one. Away from every saved place the page offers "Check weather here",
	# which records through /manager/weather/observe.
	if (($location_key // '') !~ /^loc:/) {
		my $nearest = &subs::weather_saved_place_km($use_lat, $use_lon);
		$weather->{'saved_place_km'} = defined $nearest ? 0 + sprintf('%.1f', $nearest) : undef;
		$weather->{'needs_place'} = (!defined $nearest || $nearest > &subs::weather_place_match_km()) ? 1 : 0;
	}
	# Opening the page is the person looking: a dry reading stops a held app at
	# once, the same as Check now, without recording a second observation.
	if (!$stale && ($location_key // '') =~ /^loc:/ && &subs::weather_observe_leader()) {
		eval {
			my $values = &subs::weather_measure_values($weather);
			&subs::weather_measure_rule_evaluate($values, [], '', &subs::rightNow(), $location_key, '', { manual => 1 });
		};
	}
	# Keep this answer as the place's last reading, so the next open draws it
	# at once while the fresh one loads.
	eval { &subs::weather_last_data_save($peek_key, $weather) } unless $stale;
	$c->render(json => $weather);
}

# GET /manager/weather/history
sub action_52322 {
	my $c = shift;
	my $result = eval { &subs::weather_history_read({
		source => $c->param('source') || '',
		range => $c->param('range') || '30',
		city => $c->param('city') || '',
		region => $c->param('region') || '',
		force => ($c->param('force') ? 1 : 0),
	}) };
	$c->render(json => $result || { error => &subs::ui('History is unavailable.') });
}

# POST /manager/weather/backfill
sub action_52013 {
	my $c = shift;
	my $result = eval { &subs::weather_history_build({ force => 1 }) };
	unless ($result) {
		$c->render(json => { ok => 0, error => &subs::ui('The backfill failed.') });
		return;
	}
	$c->render(json => {
		ok => 1,
		built_at => $result->{'built_at'},
		sources => $result->{'sources'} || [],
	});
}

# GET /manager/weather/accuracy
sub action_52014 {
	my $c = shift;
	my $result = eval { &subs::weather_accuracy_build({
		source => $c->param('source') || '',
		range => $c->param('range') || '30',
		city => $c->param('city') || '',
		region => $c->param('region') || '',
		lat => $c->param('lat'),
		lon => $c->param('lon'),
	}) };
	$c->render(json => $result || { error => &subs::ui('Accuracy is unavailable.') });
}

# GET /manager/weather/automations
sub action_52015 {
	my $c = shift;
	my $state = eval { &subs::weather_automation_state($automation_scope->($c)) };
	$c->render(json => $state || { error => &subs::ui('Automations are unavailable.') });
}

# The saved condition rule a person names ("the rain rule"). The rule's match is
# the condition the engine compares, so this matches the spoken name against
# that and the app it wakes. One match is the rule; none or several is refused.
sub _weather_automation_named {
	my ($want, $scope) = @_;
	my $needle = &subs::unformat_name($want // '');
	return (undef, 'Say which weather rule.') unless length $needle;
	my $state = eval { &subs::weather_automation_state($scope || {}) } || {};
	my $rules = ref $state->{'rules'} eq 'ARRAY' ? $state->{'rules'} : [];
	my @match;
	foreach my $rule ( @{$rules} ) {
		next unless ref $rule eq 'HASH';
		my $shape = &subs::unformat_name($rule->{'match'} // '');
		next unless length $shape;
		push @match, $rule
			if $shape eq $needle || index($shape, $needle) >= 0 || index($needle, $shape) >= 0;
	}
	return (undef, 'I could not find a weather rule for ' . $want . '.') unless @match;
	return (undef, 'More than one weather rule matches ' . $want . '; say which one.') if @match > 1;
	return ($match[0], '');
}

# POST /manager/weather/automation
sub action_52016 {
	my $c = shift;
	my $scope = $automation_scope->($c);
	my $uuid = $c->param('uuid') || '';
	my $name = $c->param('name') || '';
	my $remove = ($c->param('remove') ? 1 : 0);
	my $removed;
	# A spoken turn names the rule by its condition; the saved row holds the
	# uuid the writer removes, so the model never invents one.
	if ($remove && !length $uuid && length $name) {
		my $why = '';
		($removed, $why) = &_weather_automation_named($name, $scope);
		unless ($removed) {
			$c->render(json => { error => $why || 'I could not find that weather rule.' });
			return;
		}
		$uuid = $removed->{'uuid'} // '';
	}
	my $result = eval { &subs::weather_automation_save({
		uuid => $uuid,
		match => $c->param('match') || '',
		app => $c->param('app') || '',
		action => $c->param('action') || 'start',
		location => $c->param('location') || '',
		remove => $remove,
	}, $scope) };
	$result ||= { error => &subs::ui('The automation was not saved.') };
	$result->{'removed'} = $removed if $removed && ref $result eq 'HASH';
	$c->render(json => $result);
}

# POST /manager/weather/observe
sub action_52017 {
	my $c = shift;
	my $lat = $c->param('lat');
	my $lon = $c->param('lon');
	my $location = &subs::weather_rule_location_normalize($c->param('location') || '');
	my $opts = { force => 1, manual => 1, migrate => 1, location => $location };
	if (defined $lat && defined $lon
		&& $lat =~ /^-?\d+(?:\.\d+)?$/ && $lon =~ /^-?\d+(?:\.\d+)?$/
		&& $lat >= -90 && $lat <= 90 && $lon >= -180 && $lon <= 180) {
		$opts->{'lat'} = 0 + $lat;
		$opts->{'lon'} = 0 + $lon;
		# A browser's own location is still this machine's place: give the
		# reading a device key so the place can be found, anchored and deleted.
		$opts->{'location'} = 'dev:' . &subs::signatorial_designer() unless length $location;
	}
	my $result = eval { &subs::weather_observe_now($opts) };
	if (ref $result eq 'HASH' && !$result->{'error'}) {
		$result->{'locations'} = eval { &subs::weather_locations() } || [];
		$result->{'labels'} = eval { &subs::weather_location_labels() } || {};
	}
	$c->render(json => $result || { error => &subs::ui('The weather could not be checked.') });
}

# POST /manager/weather/location
sub action_52018 {
	my $c = shift;
	my $lat = $c->param('lat');
	my $lon = $c->param('lon');
	my $name = $c->param('name') // '';
	$name =~ s/^\s+|\s+$//g;
	# A place with no name (or only the coordinate the map filled in) is named
	# after what the weather service calls it. The person is waiting on Save, so
	# a full lookup is allowed here; if it fails, storage keeps the coordinate
	# and the picker shows a numbered "Saved location" instead.
	if (!length($name) || &subs::weather_name_is_coordinate($name)) {
		my $found = eval { &subs::weather_place_lookup($lat, $lon, { fetch => 1, retry => 1 }) } || '';
		$name = $found if length $found;
	}
	my $save_opts = {};
	$save_opts->{'anchor'} = $c->param('anchor') ? 1 : 0
		if defined $c->param('anchor') && length $c->param('anchor');
	my $saved = eval {
		&subs::weather_location_save($name, $lat, $lon, $save_opts);
	};
	if (ref $saved eq 'HASH') {
		my $labels = eval { &subs::weather_location_labels() } || {};
		$saved->{'labels'} = $labels;
		$saved->{'name'} = $labels->{ $saved->{'uuid'} } // '';
	}
	$c->render(json => $saved || { error => &subs::ui('The location was not saved.') });
}

# POST /manager/weather/measure_rule
sub action_52019 {
	my $c = shift;
	my $conditions = eval { decode_json($c->param('when') // '[]') } || [];
	my $result = eval {
		&subs::weather_measure_rule_save({
			uuid => $c->param('uuid') || '',
			name => $c->param('name') || '',
			when => $conditions,
			for_ms => $c->param('for_ms') || 0,
						hold_check => ($c->param('hold_check') ? 1 : 0),
			action => $c->param('action') || 'start',
			app => $c->param('app') || '',
			command => $c->param('command') || '',
			location => $c->param('location') || '',
			remove => ($c->param('remove') ? 1 : 0),
		}, $automation_scope->($c));
	};
	$c->render(json => $result || { error => &subs::ui('The measurement rule was not saved.') });
}

# POST /manager/weather/location/delete
sub action_52323 {
	my $c = shift;
	my $deleted = eval { &subs::weather_location_delete($c->param('uuid') // '') };
	$c->render(json => $deleted || { error => &subs::ui('That saved location is gone.') });
}

# POST /manager/weather/location/anchor
sub action_52324 {
	my $c = shift;
	my $result = eval {
		&subs::weather_location_anchor($c->param('uuid') // '', $c->param('anchor') ? 1 : 0);
	};
	$c->render(json => $result || { error => &subs::ui('That saved location is gone.') });
}


# GET /manager/weather/sources
sub action_52325 {
	my $c = shift;
	my $result = eval {
		&subs::weather_sources_state({
			location => $c->param('location') || '',
			lat => $c->param('lat'),
			lon => $c->param('lon'),
			force => ($c->param('force') ? 1 : 0),
		})
	};
	$c->render(json => $result || { error => &subs::ui('Weather sources are unavailable.') });
}

# GET /manager/weather/space_weather
# The planetary K index, Dst, storm scales, forecast and the local sky. A
# separate request so a slow NOAA or USGS never holds the weather page shut.
sub action_52331 {
	my $c = shift;
	my $lat = $c->param('lat');
	my $lon = $c->param('lon');
	my $space = eval {
		&subs::space_weather_fetch({
			force => ($c->param('force') ? 1 : 0),
			(defined $lat && length $lat ? (lat => $lat) : ()),
			(defined $lon && length $lon ? (lon => $lon) : ()),
		})
	};
	$c->render(json => { space_weather => $space || { error => &subs::ui('Space weather is unavailable right now.') } });
}

# GET /manager/weather/precipitation
# The rainfall chart is its own request: the History tab draws the days first and
# the gridded rain fills in when Open-Meteo answers, so a slow feed never holds
# the temperature chart shut.
sub action_52332 {
	my $c = shift;
	my $range = $c->param('range') || '30';
	my $now = &subs::rightNow();
	my $from = $now - 30 * 86400000;
	if ($range =~ /^\d+$/ && $range > 0) { $from = $now - $range * 86400000; }
	else { $from = $now - 365 * 86400000; }
	$from = $now - 366 * 86400000 if $from < $now - 366 * 86400000;
	my $result = eval {
		&subs::weather_history_precipitation_days(
			$c->param('lat'), $c->param('lon'),
			&subs::weather_day_key($from), &subs::weather_day_key($now)
		)
	};
	$c->render(json => $result || {
		days => [], source => 'Open-Meteo',
		note => &subs::ui('Rainfall is unavailable right now.'),
	});
}

# GET /manager/weather/radar_frames
# The recorded radar timeline (24 hours by default) plus the settings the Radar
# panel needs to know whether the model forecast is on. A client that is not the
# house server has no archive of its own; it still gets the live frame list from
# RainViewer directly.
sub action_52333 {
	my $c = shift;
	my $state = eval { &subs::weather_radar_archive_state() };
	$c->render(json => $state || { frames => [], z => 7, record => 0, forecast => 0 });
}

# GET /manager/weather/radar_forecast
# A 17x17 grid of hourly model rain for the place on screen, out to the hours
# the Weather pill allows. Its own request, so the radar frames draw first.
sub action_52334 {
	my $c = shift;
	my $grid = eval {
		&subs::weather_radar_forecast_grid({
			lat => $c->param('lat'),
			lon => $c->param('lon'),
		})
	};
	$c->render(json => $grid || {
		enabled => 0, frames => [], source => 'Open-Meteo',
		note => &subs::ui('The model rain forecast is unavailable right now.'),
	});
}

# GET /manager/weather/guide
# The Guide's weather wardrobe. The setting is house-wide, so every surface
# agrees; the snapshot is the house's own ground, never a page's coordinates.
# The page asks only when the switch is on, and the 10-minute forecast cache
# keeps a cold page from paying for a fresh call on every mount.
sub action_52335 {
	my $c = shift;
	my $on = eval { &subs::setting_grabber({ app => 'health', setting => 'guide_weather_clothes', device => 'all' }) };
	$on = eval { &subs::setting_grabber({ app => 'health', setting => 'guide_weather_clothes' }) }
		unless defined $on && !ref $on && length $on;
	unless (defined $on && !ref $on && $on eq 'on') {
		$c->render(json => { enabled => 0, kind => '' });
		return;
	}
	my $snapshot = eval { &subs::guide_weather_snapshot() };
	unless (ref $snapshot eq 'HASH' && !$snapshot->{'error'}) {
		$c->render(json => {
			enabled => 1,
			kind => '',
			error => (ref $snapshot eq 'HASH' && $snapshot->{'error'})
				|| &subs::ui('Weather is unavailable right now.'),
		});
		return;
	}
	my $kind = eval { &subs::guide_weather_kind($snapshot) } || '';
	my $today = (ref $snapshot->{'daily'} eq 'ARRAY' && @{ $snapshot->{'daily'} })
		? $snapshot->{'daily'}[0] : {};
	$c->render(json => {
		enabled => 1,
		kind => $kind,
		location => $snapshot->{'location'},
		condition => $today->{'condition'},
		high => $today->{'high'},
		low => $today->{'low'},
		precip_prob => $today->{'precip_prob'},
	});
}

# POST /manager/weather/sources
sub action_52023 {
	my $c = shift;
	my $result = eval {
		&subs::weather_sources_save({
			location => $c->param('location') || '',
			mode => $c->param('mode') || '',
			station => $c->param('station') || '',
			lat => $c->param('lat'),
			lon => $c->param('lon'),
			force => ($c->param('force') ? 1 : 0),
			(defined $c->param('api_key') ? (api_key => $c->param('api_key')) : ()),
		})
	};
	$c->render(json => $result || { error => &subs::ui('The sources were not saved.') });
}

1;
