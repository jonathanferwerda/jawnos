package Manager;

# manager_health_app: the Health app's routes. The app is filed as `health`
# everywhere else (the start menu icon, the window, the media padlock), but its
# page is /manager/wellness because /manager/health is the supervisor's health
# probe and must keep answering that.
#
# The window is fingerprint-locked exactly like Gallery, Music and Folders: the
# page renders the padlock until media_unlock_open() sees a live grant for this
# screen. The body profile, the recorded experiences, the appointment-to-zone
# map and the clothing list are JSON in `settings` under app `health`, so the
# app never writes the appointments log.
use strict;
use warnings;
use utf8;
use Mojo::JSON qw(decode_json encode_json);

# The zones the outline exposes, and the ailments that may sit on them.
our %health_zone_names = map { $_ => 1 } qw(
	chest upper_back stomach lower_back abdomen buttocks
	thigh_left thigh_right shin_left shin_right
	upper_arm_left upper_arm_right forearm_left forearm_right
	pelvis hip_left hip_right shoulder_left shoulder_right
	head neck knee_left knee_right elbow_left elbow_right
	wrist_left wrist_right ankle_left ankle_right
	hand_left hand_right face jaw throat ear_left ear_right
	foot_left foot_right eye_left eye_right
	finger_left finger_right toe_left toe_right mind
);
our %health_kind_names = map { $_ => 1 } qw(
	pain headache sore_throat cold flu fever swelling numbness
	stiffness fatigue anxiety low_mood joy
);
# The garments the outline can wear.
our @health_clothing_ids = qw(hat shirt jacket trousers shoes);

# Zones the first slice used before the body was split into parts. An experience
# saved on one of them lands on the nearest new part instead of being dropped,
# both when it is written and when the record is read.
our %health_zone_alias = (
	left_arm  => 'upper_arm_left',
	right_arm => 'upper_arm_right',
	left_leg  => 'thigh_left',
	right_leg => 'thigh_right',
);

# GET /manager/wellness
sub action_92311 {
	my $c = shift;
	my $permissive = media_unlock_open($c, 'health') ? 1 : 0;
	my $unlock = $permissive ? ($c->param('unlock') || '') : '';
	# Private records need the window's own fingerprint lock AND the separate
	# private grant: a private place, no lockdown, and a live reveal. The hard
	# rule is that a private row is never returned while this is false.
	my $private_open = ($permissive && &subs::private_reachable_now() && &subs::private_revealed()) ? 1 : 0;
	my $zones = $permissive ? _health_appointment_zones() : {};
	my $content = $c->render_to_string(
		template => 'apps/health',
		locked => ($permissive ? 0 : 1),
		unlock => $unlock,
		profile => _health_profile(),
		experiences => ($permissive ? _health_experiences() : []),
		private_open => $private_open,
		appointments => ($permissive ? _health_appointments($private_open, $zones) : []),
		appointment_zones => $zones,
		clothing => ($permissive ? _health_clothing() : []),
		now => &subs::rightNow(),
	);
	my $contents = &window_maker({
		user_agent => $c->param('user_agent'),
		app => 'health',
		title => &subs::format_name('health'),
		contents => $content,
	}, $c->param('timestamp'));
	$c->render(text => $contents);
}

# POST /manager/wellness/experiences
# Replace the whole list. The Designate tab hands back every experience it wants
# kept, rather than a delta, so a failed render cannot leave a half-saved set.
sub action_92315 {
	my $c = shift;
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	my $raw = $c->param('experiences') || '[]';
	my $list = eval { decode_json $raw } || [];
	$list = [] unless ref $list eq 'ARRAY';
	my @clean;
	foreach my $e ( @{$list} ) {
		next unless ref $e eq 'HASH';
		my $zone = $e->{'zone'} // '';
		my $kind = $e->{'kind'} // '';
		$zone = $health_zone_alias{$zone} if exists $health_zone_alias{$zone};
		next unless $health_zone_names{$zone} && $health_kind_names{$kind};
		my $sev = $e->{'severity'};
		$sev = 0.6 unless (defined $sev && $sev =~ /^[0-9]+(?:\.[0-9]+)?$/);
		$sev = 1 if $sev > 1;
		$sev = 0.1 if $sev < 0.1;
		my $ts = $e->{'ts'} // &subs::rightNow();
		$ts = &subs::rightNow() unless (defined $ts && $ts =~ /^[0-9]{10,16}$/);
		push @clean, { zone => $zone, kind => $kind, severity => 0 + $sev, ts => 0 + $ts };
	}
	&subs::setting_setter({ app => 'health', setting => 'experiences', value => encode_json(\@clean) });
	$c->render(json => { ok => 1, experiences => \@clean });
}

# POST /manager/wellness/appearance
# The small writes behind the same fingerprint: the body profile, where an
# appointment sits on the body, and what the outline is wearing. One route keeps
# the table short; the kind names which setting is being replaced.
sub action_92319 {
	my $c = shift;
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	my $kind = $c->param('kind') || '';
	if ($kind eq 'clothing') {
		my $list = eval { decode_json($c->param('clothing') || '[]') } || [];
		$list = [] unless ref $list eq 'ARRAY';
		my %ok = map { $_ => 1 } @health_clothing_ids;
		my @clean = grep { defined $_ && $ok{$_} } @{$list};
		&subs::setting_setter({ app => 'health', setting => 'clothing', value => encode_json(\@clean) });
		$c->render(json => { ok => 1, clothing => \@clean });
		return;
	}
	if ($kind eq 'profile') {
		my $clean = _health_clean_profile({
			sex => $c->param('sex'),
			age => $c->param('age'),
			height_cm => $c->param('height_cm'),
			weight_kg => $c->param('weight_kg'),
		});
		&subs::setting_setter({ app => 'health', setting => 'body', value => encode_json($clean) });
		$c->render(json => { ok => 1, profile => $clean });
		return;
	}
	if ($kind eq 'zone') {
		my $uuid = $c->param('uuid') || '';
		my $zone = $c->param('zone') || '';
		unless ($uuid =~ /^[A-Za-z0-9_-]{1,80}$/) {
			$c->render(json => { ok => 0, error => 'bad appointment' });
			return;
		}
		# Only an appointment this request may see can be placed, so the route
		# cannot be used to probe a private record while the private grant is shut.
		my $row = eval { (&subs::db_raw('select * from appointments where uuid = ? limit 1', $uuid))->[0] };
		unless (ref $row eq 'HASH') {
			$c->render(json => { ok => 0, error => 'no such appointment' });
			return;
		}
		if (&subs::appointment_private_now($row)
			&& !(&subs::private_reachable_now() && &subs::private_revealed())) {
			$c->render(json => { ok => 0, error => 'private' });
			return;
		}
		$zone = '' unless $health_zone_names{$zone};
		my $map = _health_appointment_zones();
		if (length $zone) { $map->{$uuid} = $zone; }
		else { delete $map->{$uuid}; }
		&subs::setting_setter({ app => 'health', setting => 'appointment_zones', value => encode_json($map) });
		$c->render(json => { ok => 1, zones => $map });
		return;
	}
	$c->render(json => { ok => 0, error => 'bad kind' });
}

# The body the outline is drawn from. A missing or damaged value falls back to a
# neutral adult so the window still draws; the person can set it later.
sub _health_profile {
	my $body = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'body' }) } || {};
	return _health_clean_profile($body);
}

# One source of truth for a body. A value that cannot be used falls back to the
# neutral adult rather than being clamped through to a strange shape.
sub _health_clean_profile {
	my ($body) = @_;
	$body = {} unless ref $body eq 'HASH';
	my $sex = $body->{'sex'} // 'neutral';
	$sex = 'neutral' unless $sex =~ /^(?:male|female|neutral)$/;
	my $age = $body->{'age'} // 40;
	$age = 40 unless (defined $age && $age =~ /^[0-9]{1,3}$/ && $age <= 120);
	my $height = $body->{'height_cm'} // 175;
	$height = 175 unless (defined $height && $height =~ /^[0-9]{2,3}$/ && $height >= 60 && $height <= 250);
	my $weight = $body->{'weight_kg'} // 75;
	$weight = 75 unless (defined $weight && $weight =~ /^[0-9]{1,3}$/ && $weight >= 20 && $weight <= 400);
	return {
		sex => $sex,
		age => 0 + $age,
		height_cm => 0 + $height,
		weight_kg => 0 + $weight,
	};
}

sub _health_experiences {
	my $list = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'experiences' }) } || [];
	return [] unless ref $list eq 'ARRAY';
	my @keep;
	foreach my $e ( @{$list} ) {
		next unless ref $e eq 'HASH';
		my $zone = $e->{'zone'} // '';
		$zone = $health_zone_alias{$zone} if exists $health_zone_alias{$zone};
		next unless $health_zone_names{$zone} && $health_kind_names{ $e->{'kind'} // '' };
		push @keep, { %{$e}, zone => $zone };
	}
	return \@keep;
}

# The appointment-to-zone map, as uuid => zone. Only known zones are kept, so a
# damaged row cannot put a glow nowhere.
sub _health_appointment_zones {
	my $map = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'appointment_zones' }) } || {};
	$map = {} unless ref $map eq 'HASH';
	my %clean;
	foreach my $uuid ( keys %{$map} ) {
		next unless (defined $uuid && $uuid =~ /^[A-Za-z0-9_-]{1,80}$/);
		my $zone = $map->{$uuid} // '';
		next unless $health_zone_names{$zone};
		$clean{$uuid} = $zone;
	}
	return \%clean;
}

# What the outline is wearing, filtered to the garments this version knows.
sub _health_clothing {
	my $list = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'clothing' }) } || [];
	return [] unless ref $list eq 'ARRAY';
	my %ok = map { $_ => 1 } @health_clothing_ids;
	return [ grep { defined $_ && $ok{$_} } @{$list} ];
}

# The appointments that may be placed on the body: the house's own "Up" list
# (upcoming, not a reading), re-read every render. Private rows are skipped
# unless the private grant is live; the caller's own fingerprint lock is already
# required by the route. Only display fields leave this sub. The map is passed in
# so the page and the rows read the same assignments.
sub _health_appointments {
	my ($private_open, $zones) = @_;
	$zones ||= {};
	my $now = int(&subs::rightNow() / 1000) * 1000;
	my $horizon = $now + 90 * 24 * 60 * 60 * 1000;
	my $rows = eval {
		&subs::db_raw(
			"select * from appointments where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? and coalesce(type, '') <> 'measure' order by cast(timestamp as integer) asc limit 200",
			$now, $horizon
		);
	} || [];
	my @safe;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $is_private = &subs::appointment_private_now($row) ? 1 : 0;
		next if ($is_private && !$private_open);
		my $uuid = $row->{'uuid'} // '';
		next unless (defined $uuid && $uuid =~ /^[A-Za-z0-9_-]{1,80}$/);
		my $raw_data = $row->{'data'};
		my $data = (defined $raw_data && length $raw_data) ? eval { decode_json($raw_data) } : {};
		$data = {} unless ref $data eq 'HASH';
		my $title = $data->{'title'} // '';
		$title = '' if ref $title;
		$title = $row->{'type'} // '' unless (defined $title && length "$title");
		$title = &subs::format_name($row->{'app'} // '') unless (defined $title && length "$title");
		my $notes = $row->{'start_notes'};
		$notes = $row->{'notes'} if (!defined $notes || !length "$notes");
		$notes = '' unless defined $notes;
		my $zone = $zones->{$uuid} // $data->{'zone'} // '';
		$zone = '' if ref $zone;
		$zone = '' unless (defined $zone && $health_zone_names{$zone});
		my $ts = $row->{'timestamp'} // '';
		$ts = 0 unless $ts =~ /^[0-9]+$/;
		push @safe, {
			uuid => "$uuid",
			app => $row->{'app'} // '',
			title => "$title",
			timestamp => 0 + $ts,
			duration => $row->{'duration'} // '',
			notes => "$notes",
			private => $is_private,
			($zone ? (zone => $zone) : ()),
		};
		last if scalar @safe >= 60;
	}
	return \@safe;
}
