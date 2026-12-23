package Manager;

# manager_display_app: the Display app.
#
# Display gathers the three per-device display choices that used to be scattered
# through Configure -> Misc: the desk wallpaper, the screensaver's look and wait,
# and the global zoom. Each is a `misc` setting on the device's own row, so the
# page's Me/device-class tabs and the desk read the same answer.
#
# Wallpaper values are `plain`, `shuffle`, `landscape:<file>` or `house:<uuid>`;
# the catalog and the pick are resolved in Domain::Name, which is also what
# manager_misc6 and backgroundprinter.js read.
use strict;
use warnings;
use utf8;
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);

# The device a page block may name: this machine's own row, one of the device
# classes, or the house row.
sub _display_device_ok {
	my ($device, $signatorial) = @_;
	return 0 unless defined $device && length $device;
	return 1 if $device eq 'all';
	return 1 if defined $signatorial && length $signatorial && $device eq $signatorial;
	return scalar grep { $_ eq $device } @gb::device_types;
}

# GET /manager/display
sub action_99900 {
	my $c = shift;
	my $signatorial = &subs::signatorial_designer();
	my $class = &subs::device_setter();
	# A house picture catalogued before tones were measured is placed the next
	# time Display opens: this request has the house key, so a sealed picture can
	# be opened once and measured. Run it behind the response, and a claim keeps a
	# page refresh from forking a second copy; a dead claim expires after five
	# minutes. The batch is small so an old shelf fills over a few visits.
	my $house_raw = &subs::setting_grabber({ app => 'marker', setting => 'backgrounds' }) || '';
	my $house_list = eval { decode_json($house_raw) } || [];
	my $needs_fill = grep { ref $_ eq 'HASH' && !length($_->{'tone'} // '') } @{ ref $house_list eq 'ARRAY' ? $house_list : [] };
	my $claim = &subs::setting_grabber({ app => '__president', setting => 'wallpaper_tone_fill' }) || '';
	my $now = &subs::rightNow();
	if ($needs_fill && ($claim !~ /^\d+$/ || $now - $claim > 300_000)) {
		&subs::setting_setter({ app => '__president', setting => 'wallpaper_tone_fill', value => $now });
		eval { &subs::subprocessor(sub {
			Mojo::IOLoop->reset;
			eval { &subs::wallpaper_house_tones_backfill(4) };
			&subs::setting_setter({ app => '__president', setting => 'wallpaper_tone_fill', value => '' });
		}, { name => 'wallpaper tones', warranty => '120s' }) };
	}
	my (@devices, %seen);
	foreach my $device ( $signatorial, @gb::device_types ) {
		next unless defined $device && length $device;
		push @devices, $device unless $seen{$device}++;
	}
	my %state;
	foreach my $device (@devices) {
		$state{$device} = {
			wallpaper => &subs::misc_setting('wallpaper', $device) // '',
			wallpaper_opacity => &subs::misc_setting('wallpaper_opacity', $device),
			wallpaper_timeout => &subs::misc_setting('wallpaper_timeout', $device),
			screensaver_style => &subs::misc_setting('screensaver_style', $device) || 'cartoon',
			screensaver_timeout => &subs::misc_setting('screensaver_timeout', $device) // '',
			ui_zoom => &subs::misc_setting('ui_zoom', $device) || 100,
		};
	}
	my $voice_state = _health_voice_state();
	my $contents = $c->render_to_string(
		template => 'apps/display',
		devices => \@devices,
		signatorial => $signatorial,
		machine_class => $class,
		current_device => $signatorial,
		state => \%state,
		landscapes => &subs::wallpaper_landscapes(),
		house => &subs::wallpaper_house(),
		eye_tracking => _health_eye_tracking_on(),
		face_tracking => _health_face_tracking_on(),
		camera_shutter => _health_camera_shutter_on(),
		eye_click => _health_eye_click_on(),
		eye_pointer => _health_eye_pointer_on(),
		eye_edge => _health_eye_edge_on(),
		eye_drag => _health_eye_drag_on(),
		eye_right_click => _health_eye_right_click_on(),
		face_profiles => _health_face_profiles(),
		voice_ready => $voice_state->{'ready'},
		voice_why => $voice_state->{'why'},
		voice_look => $voice_state->{'look'},
		voice_profiles => $voice_state->{'profiles'},
		subjects => _health_subjects(),
	);
	my $window = &window_maker({
		user_agent => $c->param('user_agent'),
		app => 'display',
		title => &subs::lang('display.title'),
		contents => $contents,
	}, $c->param('timestamp'));
	$c->render(json => { window => $window });
}

# POST /manager/display/save
#
# One route for every control on the page: the browser sends a device and the
# keys it changed, and each value is validated here before it lands on that
# row. A wallpaper must still name a real picture; the answer carries the pick
# resolved for that device, so the app can paint it at once.
sub action_99901 {
	my $c = shift;
	my $device = $c->param('device') // '';
	my $signatorial = &subs::signatorial_designer();
	unless (&_display_device_ok($device, $signatorial)) {
		return $c->render(json => { ok => 0, error => 'unknown device' });
	}
	my $posted = eval { decode_json($c->param('settings') || '{}') };
	unless (ref $posted eq 'HASH' && scalar keys %{$posted}) {
		return $c->render(json => { ok => 0, error => 'nothing to save' });
	}
	my %save;
	foreach my $key ( sort keys %{$posted} ) {
		my $value = $posted->{$key};
		if ($key eq 'wallpaper') {
			my $clean = &subs::wallpaper_value_clean($value);
			return $c->render(json => { ok => 0, error => 'unknown wallpaper' }) unless defined $clean;
			$save{$key} = $clean;
		}
		elsif ($key eq 'wallpaper_opacity') {
			return $c->render(json => { ok => 0, error => 'bad opacity' }) unless defined $value && $value =~ /^\d+(?:\.\d+)?$/;
			$value = 0 if $value < 0;
			$value = 1 if $value > 1;
			$save{$key} = sprintf('%.2f', $value);
		}
		elsif ($key eq 'wallpaper_timeout') {
			return $c->render(json => { ok => 0, error => 'bad shuffle timeout' })
				unless defined $value && $value =~ /^\d+$/ && $value >= 30 && $value <= 604800;
			$save{$key} = $value + 0;
		}
		elsif ($key eq 'screensaver_style') {
			return $c->render(json => { ok => 0, error => 'bad screensaver style' })
				unless defined $value && $value =~ /^(?:cartoon|art|slideshow)$/;
			$save{$key} = $value;
		}
		elsif ($key eq 'screensaver_timeout') {
			$value = '' unless defined $value;
			return $c->render(json => { ok => 0, error => 'bad timeout' })
				unless $value =~ /^[0-9A-Za-z .:]{0,24}$/;
			$save{$key} = $value;
		}
		elsif ($key eq 'ui_zoom') {
			return $c->render(json => { ok => 0, error => 'bad zoom' }) unless defined $value && $value =~ /^\d+$/;
			$value = 20 if $value < 20;
			$value = 200 if $value > 200;
			$save{$key} = $value + 0;
		}
	}
	unless (scalar keys %save) {
		return $c->render(json => { ok => 0, error => 'nothing to save' });
	}
	&subs::cache_delete({ app => '__president', context => 'config' });
	my $timestamp = $c->param('timestamp') || &subs::rightNow();
	foreach my $key ( sort keys %save ) {
		&subs::setting_setter({
			app => 'misc',
			setting => $key,
			value => $save{$key},
			device => $device,
			timestamp => $timestamp,
		});
	}
	my $this_machine = ($device eq $signatorial || $device eq &subs::device_setter()) ? 1 : 0;
	# A class row is this machine's own until its machine row writes a value, and
	# a Me row resolves through the class: the page paints the pick the desk will
	# actually show, not just the row that was written.
	$c->render(json => {
		ok => 1,
		saved => [ sort keys %save ],
		wallpaper => ($this_machine ? &subs::wallpaper_pick() : &subs::wallpaper_pick($device)),
		this_machine => $this_machine,
	});
}

# GET /manager/display/pick
#
# The wallpaper this machine should paint, as JSON for the desktop wallpaper
# helper under Sway (jawnos-wallpaper). The page's own copy rides
# __specs.wallpaper; this is the same pick without the Display window.
sub action_99903 {
	my $c = shift;
	my $pick = eval { &subs::wallpaper_pick() } || { value => 'plain', kind => 'plain', opacity => 1 };
	my $background = '#2e3440';
	eval {
		my @state = &subs::theme_state();
		$background = $state[2] if defined $state[2] && length $state[2];
	};
	$c->render(json => {
		ok => 1,
		device => &subs::device_setter(),
		background_colour => $background,
		wallpaper => $pick,
	});
}

# POST /manager/display/house_remove
#
# Unlist one picture from the shared background catalog. A device that still
# names it falls back to a random picture, because wallpaper_pick refuses a
# house uuid the catalog no longer holds.
sub action_99902 {
	my $c = shift;
	my $uuid = $c->param('uuid') // '';
	unless ($uuid =~ /^[A-Za-z0-9_-]{1,80}$/) {
		return $c->render(json => { ok => 0, error => 'unknown picture' });
	}
	my $raw = &subs::setting_grabber({ app => 'marker', setting => 'backgrounds' }) || '';
	my $list = eval { decode_json($raw) } || [];
	my @kept = grep { ref $_ eq 'HASH' && ($_->{'uuid'} // '') ne $uuid }
		@{ ref $list eq 'ARRAY' ? $list : [] };
	&subs::setting_setter({ app => 'marker', setting => 'backgrounds', value => encode_json(\@kept) });
	$c->render(json => { ok => 1, uuid => $uuid });
}

1;
