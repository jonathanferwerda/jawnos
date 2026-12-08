package subs;

# Feel: the feeling writer, shared by the Health window and the voice path.
# The window still owns its own validation and body map; this module is what
# files a feel appointment, so the watch can record through the house lock
# without loading the controller or carrying a media-padlock token.
use strict;
use warnings;
use JSON::PP qw(encode_json decode_json);

# The body map's zones and the feelings it draws. The Health controller keeps
# its own copy for validation and the page's drawing; t/738 pins the two lists
# together so they cannot drift.
my @zone_ids = qw(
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
my %zone_names = map { $_ => 1 } @zone_ids;
my @kind_ids = qw(
	pain headache sore_throat cold flu fever swelling numbness
	stiffness fatigue anxiety low_mood joy
);
my %kind_names = map { $_ => 1 } @kind_ids;
my %zone_alias = (
	left_arm  => 'upper_arm_left',
	right_arm => 'upper_arm_right',
	left_leg  => 'thigh_left',
	right_leg => 'thigh_right',
);

sub health_zone_names { return \%zone_names; }
sub health_kind_names { return \%kind_names; }
sub health_zone_alias { return \%zone_alias; }

sub _feel_text {
	my ($value, $max) = @_;
	return '' if !defined $value || ref $value;
	my $s = "$value";
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/\s+/ /g;
	$max ||= 80;
	$s = substr($s, 0, $max) if length $s > $max;
	return $s;
}

sub _feel_number {
	my ($text) = @_;
	return undef unless defined $text && !ref $text;
	my $s = "$text";
	$s =~ s/[^0-9.,\-+]//g;
	$s =~ s/,/./g;
	return undef unless $s =~ /^[+\-]?(?:\d+(?:\.\d+)?|\.\d+)$/;
	return 0 + $s;
}

sub _feel_clamp {
	my ($value, $lo, $hi, $fallback) = @_;
	$value = _feel_number($value) if defined $value && !ref $value && $value !~ /^[+\-]?(?:\d+(?:\.\d+)?|\.\d+)$/;
	return $fallback unless defined $value;
	return $fallback if $value < $lo || $value > $hi;
	return $value;
}

sub _feel_slug {
	my ($words) = @_;
	my $slug = lc($words // '');
	$slug =~ s/[^a-z0-9]+/_/g;
	$slug =~ s/^_+|_+$//g;
	$slug = substr($slug, 0, 60);
	$slug =~ s/_+$//;
	return $slug;
}

# One active person by app, or '' when the app is not a living person.
sub health_person_app {
	my ($app) = @_;
	return '' unless defined $app && $app =~ /^[a-z0-9_]{1,60}$/;
	my $row = eval { (&subs::db_select('people', undef, { app => $app, status => 'active' }))->hashes->[0] };
	return (ref $row eq 'HASH') ? $app : '';
}

# Whose feelings are being recorded: the remembered choice, else the house's own
# "me", else ''. The remembered value is re-checked against the living people.
sub health_subject {
	my $remembered = &subs::unformat_name(eval { &subs::setting_grabber({ app => 'health', setting => 'subject' }) } || '');
	my $picked = health_person_app($remembered);
	return $picked if length $picked;
	my $me = eval { &subs::voice_funnel_self_app() } || '';
	return health_person_app($me);
}

# The stored body-map experiences, cleaned the way the window's own reader is:
# only a known zone and kind survive, and an old zone lands on its new part.
sub _feel_experiences {
	my $list = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'experiences' }) } || [];
	$list = [] unless ref $list eq 'ARRAY';
	my @keep;
	foreach my $e ( @{$list} ) {
		next unless ref $e eq 'HASH';
		my $zone = $e->{'zone'} // '';
		$zone = $zone_alias{$zone} if exists $zone_alias{$zone};
		next unless $zone_names{$zone} && $kind_names{ $e->{'kind'} // '' };
		my %row = ( %{$e}, zone => $zone );
		$row{'uuid'} = &subs::random_string_creator(18) unless ($row{'uuid'} || '') =~ /^[A-Za-z0-9_-]{1,80}$/;
		push @keep, \%row;
	}
	return \@keep;
}

# Record one feeling. Its own app carries pos=feel, the measures carry intensity
# and polarity, and the subject person rides in the row's data. When the caller
# names a real body kind and zone the feeling is also drawn on the body map, the
# way Weather writes both the reading and the weather station appointment.
sub health_feel_write {
	my ($c, $p) = @_;
	$p ||= {};
	my $words = _feel_text($p->{'feeling'} // $p->{'kind'} // '', 80);
	my $feeling = _feel_slug($words);
	return { ok => 0, error => 'a feeling needs a name' } unless length $feeling;

	my $subtype = lc(_feel_text($p->{'subtype'} // 'emotional', 20));
	$subtype = 'emotional' unless $subtype =~ /^(?:physical|emotional|psychological)$/;
	my $intensity = _feel_clamp($p->{'intensity'}, 0, 100, 60);
	my $polarity = _feel_clamp($p->{'polarity'}, 0, 100, 50);
	# When the words did not say how strong, the voice's own energy fills the
	# intensity (never the polarity - valence is the words' job). The features are
	# kept on the row so the Self app can chart them and calibrate the mapping.
	my $prosody = (ref $p->{'prosody'} eq 'HASH' && $p->{'prosody'}->{'ok'}) ? $p->{'prosody'} : undef;
	my $intensity_stated = defined $p->{'intensity'} && "$p->{'intensity'}" =~ /\d/;
	my $intensity_source = $intensity_stated ? 'words' : 'default';
	if (!$intensity_stated && $prosody && defined $prosody->{'rms'}) {
		my $hint = int(($prosody->{'rms'} || 0) * 250);
		$hint = 0 if $hint < 0;
		$hint = 100 if $hint > 100;
		$intensity = $hint;
		$intensity_source = 'prosody';
	}
	my $source = lc(_feel_text($p->{'source'} // 'self', 20));
	$source = 'self' unless $source =~ /^(?:self|voice|guide|associate|prosody)$/;
	my $notes = _feel_text($p->{'notes'} // $words, 500);
	my $subject = health_person_app(&subs::unformat_name($p->{'person'} // ''));
	$subject = health_subject() unless length $subject;
	my $now = &subs::rightNow();

	# Every feeling is its own app with pos=feel, the same shape the hand-recorded
	# feelings take; the next write derives pos from that setting too.
	eval { &subs::setting_setter({ app => $feeling, setting => 'pos', value => 'feel' }) };
	my $measure = {
		intensity => "$intensity", polarity => "$polarity",
		ts => "$now", uuid => &subs::random_string_creator(11),
	};
	my $appt = eval {
		&Manager::appointment_writer($c, {
			app => $feeling, pos => 'feel', type => 'note', timestamp => $now,
			notes => $notes, measures => encode_json([ $measure ]), source => $source,
			data => encode_json({
				feeling => $feeling, subtype => $subtype,
				source => $source, person => $subject,
				intensity_source => $intensity_source,
				($prosody ? (prosody => {
					rms => 0 + ($prosody->{'rms'} || 0),
					peak => 0 + ($prosody->{'peak'} || 0),
					zcr => 0 + ($prosody->{'zcr'} || 0),
					seconds => 0 + ($prosody->{'seconds'} || 0),
					format => 0 + ($prosody->{'format'} || 0),
				}) : ()),
			}),
		});
	};
	return { ok => 0, error => 'the feeling could not be written' }
		unless ref $appt eq 'HASH' && ($appt->{'uuid'} || '') =~ /^[A-Za-z0-9_-]{1,90}$/;

	my $kind = lc(_feel_text($p->{'kind'} // '', 40));
	my $zone = $p->{'zone'} // '';
	$zone = $zone_alias{$zone} if exists $zone_alias{$zone};
	if ($kind_names{$kind} && $zone_names{$zone}) {
		my $list = _feel_experiences();
		my $severity = $intensity > 0 ? $intensity / 100 : 0.6;
		push @{$list}, {
			zone => $zone, kind => $kind, severity => 0 + $severity, ts => 0 + $now,
			uuid => &subs::random_string_creator(18), appt_uuid => $appt->{'uuid'},
		};
		&subs::setting_setter({ app => 'health', setting => 'experiences', value => encode_json($list) });
	}

	return {
		ok => 1,
		appointment => {
			uuid => $appt->{'uuid'}, app => $feeling, feeling => $feeling,
			subtype => $subtype, intensity => 0 + $intensity, polarity => 0 + $polarity,
			source => $source, person => $subject, timestamp => 0 + $now,
		},
	};
}

1;
