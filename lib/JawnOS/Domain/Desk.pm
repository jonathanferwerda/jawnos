package subs;

# Desk: the manager layout's one server-side bootstrap.
#
# The layout used to call dozens of settings helpers, theme readers and
# Mojo::JSON encoders on every full render: `tax_catalog`, `store_tax_settings`,
# `app_colour_map`, `app_window_places`, `workspace_house_read`,
# `machine_hostname`, `cursor_css` and ~40 misc/setting reads. Most of that is
# either process-static or settings-derived, so it is built once and kept until
# the value that governs it moves.
#
# The cache key is the same kind of stamp the code_revision/jawn_version readers
# use: the version and code fingerprint, this machine's signatorial and device
# class, the config file's own stat thumb, the set of known apps, and one cheap
# aggregate over the settings table (row count, newest server_time, total value
# bytes). A settings write, a landing, a config change or a new app moves the
# key; a request that changes nothing reuses the built hash.
#
# The theme is deliberately not cached: a running appointment can change the
# theme without a settings row, and the theme readers already hold their own
# short-lived memo. Only the theme-dependent values are recomputed here; every
# stable piece comes from the cached hash.
#
# The layout still owns its session-derived values ($c->session, the preload
# app, the probe parameter and cookie, the asset token): those are per request
# and never enter this cache.

use strict;
use warnings;
no warnings 'once';

use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw(md5_sum);

our $desk_bootstrap_cache;
our $desk_bootstrap_cache_stamp;
our %desk_probe_file_cache;

# Forget everything this module remembers. A settings write that lands outside
# a request (a background worker) cannot move the stamp until the next call, so
# a caller that knows it changed the desk may clear the cache explicitly. Tests
# use it between stubbed fixtures.
sub desk_bootstrap_forget {
	undef $desk_bootstrap_cache;
	undef $desk_bootstrap_cache_stamp;
	%desk_probe_file_cache = ();
	return;
}

# The value that governs the cached bootstrap. Mirrors jawn_version/code_revision:
# a marker or an aggregate is read, not the whole output. The settings aggregate
# is one query instead of the dozens the stable build makes on a miss; a value
# write moves max(server_time), an insert/delete moves the count, and a rewrite
# of equal age moves the value-byte total.
sub desk_bootstrap_stamp {
	my @parts;

	push @parts, 'v=' . (&subs::jawn_version() // '');

	my $revision = eval { &subs::code_revision() } || {};
	push @parts, 'r=' . ($revision->{'commit'} // '') . ':' . ($revision->{'fingerprint'} // '');

	push @parts, 'sig=' . (&subs::signatorial_designer() // '');
	push @parts, 'dev=' . (&subs::device_setter() // '');

	my $config = eval { &subs::config_reader() } || {};
	push @parts, 'cfg=' . ($config->{'_config_thumb'} // '')
		. ':' . ($config->{'ws_multiplex'} ? '1' : '0');

	push @parts, 'apps=' . md5_sum(join "\x1f", sort keys %{ ref $gb::known_appts eq 'HASH' ? $gb::known_appts : {} });

	my $settings = eval {
		my $q = &subs::db_query(
			"select count(*) as n,"
			. " coalesce(max(cast(server_time as integer)), 0) as m,"
			. " coalesce(sum(length(coalesce(value, ''))), 0) as l"
			. " from settings"
		);
		my $row = $q ? eval { $q->hash } : undef;
		$row ? join(':', map { $row->{$_} // '' } qw(n m l)) : undef;
	};
	# Without a readable database there is nothing to key on but time. A
	# one-second bucket still keeps a burst of renders from rebuilding every
	# time, while a test that changes its fixtures can call the forget above.
	$settings = 'nodb:' . int((eval { &subs::rightNow() } || (time * 1000)) / 1000)
		unless defined $settings;
	push @parts, 'set=' . $settings;

	return join '|', @parts;
}

# The parts that do not depend on a running appointment's theme. Each helper is
# called exactly once here and the result is kept until desk_bootstrap_stamp()
# moves. The JSON strings are pre-encoded for the same reason: Mojo::JSON sorts
# hash keys, so a stored string is byte-for-byte what the template produced
# when it encoded the same structure itself.
sub desk_bootstrap_stable {
	my %b;

	$b{'language'} = &subs::language();
	$b{'language_dir'} = &subs::language_dir();
	$b{'lang_js'} = &subs::lang_js();

	$b{'ui_zoom'} = &subs::misc_setting('ui_zoom') || 100;

	# The Guide pill's weather switch: house row first, then the cascade read.
	my $guide_weather = eval {
		&subs::setting_grabber({ app => 'health', setting => 'guide_weather_clothes', device => 'all' })
	};
	$guide_weather = eval {
		&subs::setting_grabber({ app => 'health', setting => 'guide_weather_clothes' })
	} unless defined $guide_weather && !ref $guide_weather && length $guide_weather;
	$b{'guide_weather'} = (defined $guide_weather && !ref $guide_weather && $guide_weather eq 'on') ? 1 : 0;

	# The Guide pill's eye-tracking and facial-recognition switches: the
	# screen's own (machine) row first, then a house-wide fallback.
	for my $eye_setting (qw(eye_tracking face_tracking eye_click eye_edge eye_drag eye_right_click)) {
		my $value = eval { &subs::setting_grabber({ app => 'health', setting => $eye_setting }) };
		$value = eval { &subs::setting_grabber({ app => 'health', setting => $eye_setting, device => 'all' }) }
			unless defined $value && !ref $value && length $value;
		$b{$eye_setting} = (defined $value && !ref $value && $value eq 'on') ? 1 : 0;
	}

	# Gaze moves the pointer: on unless this screen or the house turned it off,
	# so ticking Eye tracking and Facial recognition still moves the pointer as
	# before; detaching keeps the gaze ring and the Guide's window hint.
	my $eye_pointer = eval { &subs::setting_grabber({ app => 'health', setting => 'eye_pointer' }) };
	$eye_pointer = eval { &subs::setting_grabber({ app => 'health', setting => 'eye_pointer', device => 'all' }) }
		unless defined $eye_pointer && !ref $eye_pointer && length $eye_pointer;
	$b{'eye_pointer'} = (defined $eye_pointer && !ref $eye_pointer && $eye_pointer eq 'off') ? 0 : 1;

	# The Guide panel's camera-gesture rating switch: house-wide (the same row
	# guide_feedback.js writes), so every screen offers the gesture after an
	# answer; default off until a person ticks it.
	my $guide_camera_feedback = eval {
		&subs::setting_grabber({ app => 'health', setting => 'guide_camera_feedback', device => 'all' })
	};
	$guide_camera_feedback = eval {
		&subs::setting_grabber({ app => 'health', setting => 'guide_camera_feedback' })
	} unless defined $guide_camera_feedback && !ref $guide_camera_feedback && length $guide_camera_feedback;
	$b{'guide_camera_feedback'} = (defined $guide_camera_feedback && !ref $guide_camera_feedback && $guide_camera_feedback eq 'on') ? 1 : 0;

	# The Guide panel's camera-gesture bindings switch: house-wide like the
	# rating switch, off until a person ticks it. When on, the page watches for
	# the gestures bound in __president/guide_gestures.
	my $guide_gestures_watch = eval {
		&subs::setting_grabber({ app => 'health', setting => 'guide_gestures_watch', device => 'all' })
	};
	$guide_gestures_watch = eval {
		&subs::setting_grabber({ app => 'health', setting => 'guide_gestures_watch' })
	} unless defined $guide_gestures_watch && !ref $guide_gestures_watch && length $guide_gestures_watch;
	$b{'guide_gestures_watch'} = (defined $guide_gestures_watch && !ref $guide_gestures_watch && $guide_gestures_watch eq 'on') ? 1 : 0;

	$b{'ai_model_favourites_json'} = encode_json(eval { &subs::ai_model_favourites() } || []);

	my $revision = &subs::code_revision();
	$b{'page_parts_json'} = encode_json($revision->{'parts'} || {});
	$b{'page_revision'} = $revision->{'commit'} || $revision->{'fingerprint'} || '';

	my $config = &subs::config_reader();
	$b{'ws_multiplex'} = ($config->{'ws_multiplex'} ? 'true' : 'false');

	my $tax = &subs::setting_grabber({ app => 'me', setting => 'tax' });
	$tax = 1 unless defined $tax && $tax =~ /^\d+(?:\.\d+)?$/;
	$b{'tax'} = $tax;
	my $sales_tax = &subs::setting_grabber({ app => 'me', setting => 'sales_tax' });
	$sales_tax = 1 unless defined $sales_tax && $sales_tax =~ /^\d+(?:\.\d+)?$/;
	$b{'sales_tax'} = $sales_tax;
	$b{'tax_catalog_json'} = encode_json(&subs::tax_catalog());
	$b{'store_tax_json'} = encode_json(&subs::store_tax_settings());
	$b{'cash_rounding_json'} = encode_json(&subs::cash_rounding_setting());

	$b{'trackpad_sensitivity'} = &subs::setting_grabber({ app => 'keyboard', setting => 'trackpad_sensitivity' }) || '.02';
	$b{'clothesline_sensitivity'} = &subs::setting_grabber({ app => 'keyboard', setting => 'clothesline_sensitivity' }) || '.4';

	my $corner_misc = &subs::misc_setting('corner_radius');
	$corner_misc = 12 unless defined $corner_misc && $corner_misc =~ /^\d{1,2}$/;
	$corner_misc = 28 if $corner_misc > 28;
	$b{'corner_misc'} = $corner_misc;

	my $window_effects = &subs::misc_setting('window_effects') || '';
	$window_effects = 'medium' if $window_effects eq '' || $window_effects eq 'on';
	$window_effects = 'medium' unless grep { $_ eq $window_effects } qw(off light medium maximum);
	$b{'window_effects_level'} = $window_effects;

	my $indexed = &subs::misc_setting('indexed_windows') || '';
	$indexed = 'open' unless grep { $_ eq $indexed } qw(off open all);
	$b{'indexed_windows'} = $indexed;

	my $hostname = &subs::machine_hostname();
	$b{'machine_hostname'} = $hostname;
	$b{'machine_hostname_json'} = encode_json($hostname);

	my %bar = (
		dock_position => &subs::misc_setting('dock_position') || 'bottom',
		taskbar_position => &subs::misc_setting('taskbar_position') || 'bottom',
		search_placement => &subs::misc_setting('search_placement') || 'dock',
		start_button_side => &subs::misc_setting('start_button_side') || 'right',
		dock_icons => &subs::misc_setting('dock_icons') || 'shown',
		dock_transparent => &subs::misc_setting('dock_transparent') || 'off',
		dock_windows => &subs::misc_setting('dock_windows') || 'on',
		taskbar_height => &subs::misc_setting('taskbar_height') || 44,
		navbar_height => &subs::misc_setting('navbar_height') || 36,
		window_effects => $window_effects,
		indexed_windows => $indexed,
		window_border => &subs::misc_setting('window_border') // '',
		window_border_colour => &subs::misc_setting('window_border_colour') || '',
		button_border => &subs::misc_setting('button_border') // '',
		button_border_colour => &subs::misc_setting('button_border_colour') || '',
		clothesline_height => &subs::misc_setting('clothesline_height') || 40,
		clothesline_on => &subs::misc_setting('clothesline_on') || 'on',
		appt_walkman_global => &subs::setting_grabber({ app => 'keyboard', setting => 'appt_walkman_global' }) || 'unchecked',
		dock_pins_json => encode_json(eval { decode_json(&subs::misc_setting('dock_pins')) } || undef),
		shell_layout_json => encode_json(eval { decode_json(&subs::misc_setting('shell_layout')) } || undef),
		house_workspace_json => encode_json(&subs::workspace_house_read()),
		machine_hostname_json => $b{'machine_hostname_json'},
		taskbar_order_json => encode_json(eval { decode_json(&subs::misc_setting('taskbar_order')) } || undef),
		taskbar_window_order_json => encode_json(eval { decode_json(&subs::misc_setting('taskbar_window_order')) } || []),
		taskbar_autohide => &subs::misc_setting('taskbar_autohide') || 'off',
	);
	$b{'bar'} = \%bar;

	$b{'clock_format'} = &subs::misc_setting('clock_format') || '24';
	$b{'clock_timezone'} = &subs::misc_setting('clock_timezone') || '';
	$b{'clock_notifications'} = &subs::misc_setting('clock_notifications') || 'on';

	my $apps = ref $gb::known_appts eq 'HASH' ? $gb::known_appts : {};
	$b{'builtin_apps_json'} = encode_json({ map { $_ => 1 } sort keys %{$apps} });
	$b{'app_colours_json'} = encode_json(&subs::app_colour_map([ sort keys %{$apps} ]));
	$b{'app_places_json'} = encode_json(&subs::app_window_places());
	$b{'app_scripts_json'} = encode_json(\%Manager::manager_app_scripts);
	$b{'app_entry_json'} = encode_json(\%Manager::manager_app_entry);
	$b{'toggle_apps_json'} = encode_json(\%Manager::manager_toggle_apps);
	$b{'colour_windows_json'} = encode_json({
		map { lc($subs::colour_schemes{$_}->[2]) => $subs::colour_schemes{$_}->[3] } @subs::colour_scheme_order
	});

	$b{'assist'} = &subs::accessibility_assist_for(&subs::signatorial_designer());
	$b{'cursor_css'} = &subs::cursor_css();
	$b{'title_font_setting'} = &subs::setting_grabber({ app => 'misc', setting => 'title_font' });

	return \%b;
}

# The one hash the layout reads. Stable pieces come from the cache above; the
# theme-dependent pieces are recomputed so a start/stop appointment is seen at
# once. The returned hash is a copy: the cached stable hash is never mutated.
sub desk_bootstrap {
	my $stamp = &desk_bootstrap_stamp();
	my $stable = ($desk_bootstrap_cache && defined $desk_bootstrap_cache_stamp && $desk_bootstrap_cache_stamp eq $stamp)
		? $desk_bootstrap_cache
		: do {
			my $built = &desk_bootstrap_stable();
			$desk_bootstrap_cache = $built;
			$desk_bootstrap_cache_stamp = $stamp;
			$built;
		};

	my %out = %{$stable};

	my $theme = &subs::active_theme_bundle();
	$out{'theme_bundle'} = $theme;
	$out{'corner_theme_now'} = length($theme->{'slug'}) ? &subs::corner_radius() . 'px' : '';
	$out{'texture'} = &subs::texture_name();
	$out{'icon_set'} = &subs::icon_set();
	$out{'cursor_set'} = &subs::cursor_set();

	my $theme_sig = &subs::theme_signature();
	$out{'theme_sig'} = $theme_sig;
	$out{'theme_base_sig'} = &subs::theme_base_signature($theme_sig);

	my ($manager_bg, $manager_appt_theme) = &subs::active_manager_background();
	$out{'manager_bg'} = $manager_bg;
	$out{'manager_appt_theme'} = $manager_appt_theme;
	$out{'theme_dark'} = &subs::theme_is_dark();
	$out{'theme_panel_css'} = &subs::theme_panel_css($manager_bg);
	$out{'title_font'} = $theme->{'font'}
		|| $out{'title_font_setting'}
		|| 'system-ui, sans-serif';
	$out{'theme_chrome_json'} = encode_json(
		$theme->{'custom'}
			? { map { $_ => $theme->{$_} } qw/panel panel_2 window line ink ink_muted/ }
			: undef
	);

	return \%out;
}

# ~/.president/refresh_probe is local, unsynced state: line one is the collector
# URL and line two the device label. The layout used to stat, open and read it on
# every render even when probing was off. Keep the parsed pair behind the file's
# own stat thumb (mtime:size) and only re-read when that moves; validation and
# the empty-on-any-failure behaviour are the same.
sub desk_refresh_probe {
	my $path = &subs::home('~/.president/refresh_probe');
	my @st = defined $path && length $path ? stat($path) : ();
	my $stamp = @st ? join(':', @st[9, 7]) : '';
	my $hit = $desk_probe_file_cache{$path};
	return $hit->{'value'} if $hit && $hit->{'stamp'} eq $stamp;

	my ($endpoint, $device) = ('', '');
	if (@st && open(my $pf, '<', $path)) {
		local $/;
		my $text = <$pf> // '';
		close $pf;
		($endpoint, $device) = split /\r?\n/, $text;
	}
	$endpoint = '' unless defined $endpoint && $endpoint =~ m{^https?://[^\s'"]+$};
	$device = '' unless defined $device && $device =~ /^[A-Za-z0-9_-]{1,40}$/;

	my $value = { endpoint => $endpoint, device => $device };
	$desk_probe_file_cache{$path} = { stamp => $stamp, value => $value };
	return $value;
}

1;
