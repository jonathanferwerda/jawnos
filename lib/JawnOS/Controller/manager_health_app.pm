package Manager;

# manager_health_app: the Health app's routes. The app is filed as `health`
# everywhere else (the start menu icon, the window, the media padlock), but its
# page is /manager/wellness because /manager/health is the supervisor's health
# probe and must keep answering that.
#
# The window is fingerprint-locked exactly like Gallery, Music and Folders: the
# page renders the padlock until media_unlock_open() sees a live grant for this
# screen. The body profile and the recorded experiences are JSON in `settings`
# under app `health`, so nothing here touches the appointments log.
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
	# rule is that the list is empty whenever this is false, whatever else is open.
	my $private_open = ($permissive && &subs::private_reachable_now() && &subs::private_revealed()) ? 1 : 0;
	my $private_appointments = $private_open ? _health_private_appointments() : [];
	my $content = $c->render_to_string(
		template => 'apps/health',
		locked => ($permissive ? 0 : 1),
		unlock => $unlock,
		profile => _health_profile(),
		experiences => ($permissive ? _health_experiences() : []),
		private_open => $private_open,
		private_appointments => $private_appointments,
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

# The body the outline is drawn from. A missing or damaged value falls back to a
# neutral adult so the window still draws; the person can set it later.
sub _health_profile {
	my $body = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'body' }) } || {};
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

# The private appointments a live grant may show. This re-reads the table on
# every call (no cache) so a grant that just expired cannot serve a stale row,
# and it repeats the route's gate so the list is empty unless this request may
# see private records at all. Only the safe display fields leave this sub; the
# row's encrypted/credential columns are read for the visibility test and
# dropped. The window is the next 90 days, ascending, capped at 40 rows: enough
# to read, small enough to encode into the page.
sub _health_private_appointments {
	return [] unless &subs::private_reachable_now() && &subs::private_revealed();
	my $now = int(&subs::rightNow() / 1000) * 1000;
	my $horizon = $now + 90 * 24 * 60 * 60 * 1000;
	my $rows = eval {
		&subs::db_raw(
			'select * from appointments where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? order by cast(timestamp as integer) asc limit 200',
			$now, $horizon
		);
	} || [];
	my @safe;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		next unless &subs::appointment_private_now($row);
		my $raw_data = $row->{'data'};
		my $data = (defined $raw_data && length $raw_data) ? eval { decode_json($raw_data) } : {};
		$data = {} unless ref $data eq 'HASH';
		my $zone = $data->{'zone'} // '';
		$zone = '' if ref $zone;
		$zone = '' unless (defined $zone && $health_zone_names{$zone});
		my $title = $data->{'title'} // '';
		$title = '' if ref $title;
		$title = $row->{'type'} // '' unless (defined $title && length "$title");
		my $notes = $row->{'start_notes'};
		$notes = $row->{'notes'} if (!defined $notes || !length "$notes");
		$notes = '' unless defined $notes;
		my $ts = $row->{'timestamp'} // '';
		$ts = 0 unless $ts =~ /^[0-9]+$/;
		push @safe, {
			app => $row->{'app'} // '',
			title => "$title",
			timestamp => 0 + $ts,
			duration => $row->{'duration'} // '',
			notes => "$notes",
			($zone ? (zone => $zone) : ()),
		};
		last if scalar @safe >= 40;
	}
	return \@safe;
}
