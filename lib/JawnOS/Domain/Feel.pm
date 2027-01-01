package subs;

# Feel: the feeling writer, shared by the Health window and the voice path.
# The window still owns its own validation and body map; this module is what
# files a feel appointment, so the watch can record through the house lock
# without loading the controller or carrying a media-padlock token.
use strict;
use warnings;
use Fcntl qw(:flock O_CREAT O_RDWR);
use File::Path qw(make_path);
use File::Spec ();
use Mojo::JSON qw(decode_json encode_json);

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD, so
# it is false in a fresh worker until the module happens to load. Ask the
# Loader's map instead (subs::provides) when the Loader is loaded.
my $_subs_provides = sub {
	my ($name) = @_;
	return (defined &subs::provides && subs::provides($name)) ? 1 : 0;
};

# The observation vocabulary lives in Domain::HealthVocabulary. Feel is loaded
# first on the voice path, so pull the shelf in lazily and never assume it:
# an unloaded vocabulary simply means the qualifiers are dropped, not guessed.
sub _feel_vocab_loaded {
	return 1 if $_subs_provides->('health_symptom_meta');
	my $ok = eval { require JawnOS::Domain::HealthVocabulary; 1 };
	return $ok ? 1 : 0;
}

sub _feel_slug_field {
	my ($value, $max) = @_;
	return '' if !defined $value || ref $value;
	my $s = lc "$value";
	$s =~ s/[^a-z0-9_]+/_/g;
	$s =~ s/^_+|_+$//g;
	$s = substr($s, 0, $max || 40);
	$s =~ s/_+$//;
	return $s;
}

sub _feel_word_field {
	my ($value, $max) = @_;
	return '' if !defined $value || ref $value;
	my $s = "$value";
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/\s+/ /g;
	return substr($s, 0, $max || 120);
}

# The qualifiers a feeling may carry beside its zone and kind. Closed where the
# house has a closed set; a value the vocabulary does not know is dropped, never
# guessed. This is what lets the record say "itchy, comes and goes, just now,
# a sensation I feel, wants it checked" instead of a bare severity.
sub _feel_observation {
	my ($p) = @_;
	$p ||= {};
	my %m;
	my $loaded = _feel_vocab_loaded();
	my $symptom = _feel_slug_field($p->{'symptom'}, 40);
	if (length $symptom && $loaded && $_subs_provides->('health_symptom_meta')) {
		my $meta = eval { &subs::health_symptom_meta($symptom) };
		$m{'symptom'} = $symptom if ref $meta eq 'HASH';
	}
	my $custom = _feel_word_field($p->{'custom'}, 80);
	if (!length $custom && length $symptom && !$m{'symptom'}) {
		$custom = _feel_word_field($p->{'symptom'}, 80);
	}
	$m{'custom'} = $custom if length $custom;
	$m{'zone_raw'} = _feel_word_field($p->{'zone_raw'}, 80) if length _feel_word_field($p->{'zone_raw'}, 80);
	$m{'part'} = _feel_slug_field($p->{'part'}, 40) if length _feel_slug_field($p->{'part'}, 40);
	$m{'surface'} = _feel_word_field($p->{'surface'}, 60) if length _feel_word_field($p->{'surface'}, 60);
	$m{'extent'} = _feel_word_field($p->{'extent'}, 60) if length _feel_word_field($p->{'extent'}, 60);
	$m{'severity_word'} = _feel_word_field($p->{'severity_word'}, 40) if length _feel_word_field($p->{'severity_word'}, 40);
	$m{'quote'} = _feel_word_field($p->{'quote'}, 300) if length _feel_word_field($p->{'quote'}, 300);
	$m{'treatment'} = _feel_word_field($p->{'treatment'}, 120) if length _feel_word_field($p->{'treatment'}, 120);
	my %check = (
		pattern => 'health_symptom_pattern_ok',
		onset => 'health_symptom_onset_ok',
		trend => 'health_symptom_trend_ok',
		evidence => 'health_symptom_evidence_ok',
		certainty => 'health_symptom_certainty_ok',
		care => 'health_symptom_care_ok',
		treatment_response => 'health_symptom_treatment_response_ok',
	);
	foreach my $field ( sort keys %check ) {
		my $value = _feel_slug_field($p->{$field}, 30);
		next unless length $value;
		next unless $loaded;
		my $code = subs->can($check{$field});
		next unless $code;
		my $ok = eval { $code->($value) };
		$m{$field} = $value if $ok;
	}
	return \%m;
}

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
	itch rash lesion weakness sensory sick breath heart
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

# The acoustic sources the house may keep. `health/prosody_sources` is a JSON
# array of these; absent means every key (today's behaviour), empty means none.
# `keyboard` is the phone's soft keyboard, `guide` the Guide and its associate,
# `recording` the watch/deck whole clips, `call` reception/IVR call audio when
# it feeds prosody, and `other` the catch-all for a producer not named here.
# `call` and `other` are reserved for future/unknown producers; the controller
# keeps the same list so the window and the gate cannot drift.
my @prosody_source_ids = qw(keyboard guide recording call other);
my %prosody_source_names = map { $_ => 1 } @prosody_source_ids;

# The gate both the log and the feeling writer ask. Absent or unreadable
# settings keep every source (today's behaviour); an empty list keeps none.
my $prosody_source_allowed = sub {
	my ($source) = @_;
	$source = 'other' if !defined $source || ref $source || !length "$source";
	$source = 'other' unless $prosody_source_names{$source};
	# The selector is house data; fall back to a legacy per-device row.
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'prosody_sources', device => 'all' }) };
	$raw = eval { &subs::setting_grabber({ app => 'health', setting => 'prosody_sources' }) }
		unless defined $raw && !ref $raw && length $raw;
	return 1 unless defined $raw && !ref $raw && length $raw;
	my $list = eval { decode_json $raw };
	return 1 unless ref $list eq 'ARRAY';
	return scalar(grep { !ref $_ && $_ eq $source } @{$list}) ? 1 : 0;
};

# The soft keyboard's microphone choice: `auto` (the browser recorder, then the
# APK's AudioRecord bridge, then the recogniser), `webview` (the browser recorder
# only, then the recogniser), or `native` (the AudioRecord bridge first). The
# setting is house data; an absent or unknown value is `auto`, so an older page
# keeps the old order. The controller saves it and the soft keyboard template
# renders it as data-dictate-mic.
sub health_dictate_mic {
	my ($value) = @_;
	if (!defined $value) {
		$value = eval { &subs::setting_grabber({ app => 'health', setting => 'dictate_mic', device => 'all' }) };
		$value = eval { &subs::setting_grabber({ app => 'health', setting => 'dictate_mic' }) }
			unless defined $value && !ref $value && length $value;
	}
	return 'auto' if !defined $value || ref $value;
	$value = lc "$value";
	return 'webview' if $value eq 'webview';
	return 'native' if $value eq 'native';
	return 'auto';
}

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
# A line through the stated (rms, intensity) pairs: intensity = a + b*rms. Pure,
# so the fit can be tested without a database; fewer than four pairs keep the
# house default (rms * 250).
sub _feel_fit {
	my ($pairs) = @_;
	my @p = grep { ref $_ eq 'ARRAY' && defined $_->[0] && defined $_->[1] } @{ $pairs || [] };
	my $n = scalar @p;
	return { a => 0, b => 250, n => 0, source => 'default' } if $n < 4;
	my ($sx, $sy, $sxx, $sxy) = (0, 0, 0, 0);
	foreach my $pair (@p) {
		my ($x, $y) = (0 + $pair->[0], 0 + $pair->[1]);
		$sx += $x; $sy += $y; $sxx += $x * $x; $sxy += $x * $y;
	}
	my $den = $n * $sxx - $sx * $sx;
	return { a => 0, b => 250, n => $n, source => 'default' } if abs($den) < 1e-9;
	my $b = ($n * $sxy - $sx * $sy) / $den;
	my $a = ($sy - $b * $sx) / $n;
	# A fit that says louder is quieter is not a calibration.
	return { a => 0, b => 250, n => $n, source => 'default' } if $b <= 0;
	$a = -50 if $a < -50; $a = 50 if $a > 50;
	$b = 1 if $b < 1; $b = 1000 if $b > 1000;
	return { a => 0 + sprintf('%.3f', $a), b => 0 + sprintf('%.3f', $b), n => $n, source => 'fit' };
}

my %FEEL_CALIB_MEMO;
# The person's own calibration, from the feel rows that carried both a stated
# intensity and the prosody of the same turn. Memoized for ten minutes so a run
# of recordings is not a query each time.
sub health_feel_calibration {
	my ($person) = @_;
	my $key = (defined $person && length $person) ? $person : '*';
	my $now = &subs::rightNow();
	if ($FEEL_CALIB_MEMO{$key} && $FEEL_CALIB_MEMO{$key}->{'at'} > $now - 600_000) {
		return $FEEL_CALIB_MEMO{$key}->{'cal'};
	}
	my @args = ('%"intensity_source":"words"%', '%"prosody"%');
	my $person_filter = '';
	if ($key ne '*') {
		$person_filter = " and coalesce(data, '') like ?";
		push @args, '%"person":"' . $key . '"%';
	}
	my $rows = eval {
		&subs::db_raw(
			"select measures, data from appointments where pos = 'feel'"
				. " and coalesce(data, '') like ? and coalesce(data, '') like ?"
				. $person_filter
				. " order by cast(timestamp as integer) desc limit 200",
			@args
		);
	} || [];
	my @pairs;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $data = eval { decode_json($row->{'data'} // '') } || {};
		my $measures = eval { decode_json($row->{'measures'} // '') } || [];
		next unless ref $data eq 'HASH' && ref $measures eq 'ARRAY' && ref $measures->[0] eq 'HASH';
		next unless ($data->{'intensity_source'} // '') eq 'words';
		next unless ref $data->{'prosody'} eq 'HASH' && defined $data->{'prosody'}->{'rms'};
		push @pairs, [ 0 + $data->{'prosody'}->{'rms'}, 0 + ($measures->[0]{'intensity'} // 0) ];
	}
	my $cal = _feel_fit(\@pairs);
	$FEEL_CALIB_MEMO{$key} = { at => $now, cal => $cal };
	return $cal;
}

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
	my $source = lc(_feel_text($p->{'source'} // 'self', 20));
	$source = 'self' unless $source =~ /^(?:self|voice|guide|associate|prosody|coding)$/;
	my $notes = _feel_text($p->{'notes'} // $words, 500);
	my $obs = _feel_observation($p);
	# The broad kind still drives the glow; when the shelf named a symptom but
	# the caller did not name a kind, the symptom's own family supplies it.
	my $kind = lc(_feel_text($p->{'kind'} // '', 40));
	if (!$kind_names{$kind} && $obs->{'symptom'} && $_subs_provides->('health_symptom_meta')) {
		my $meta = eval { &subs::health_symptom_meta($obs->{'symptom'}) };
		$kind = $meta->{'kind'} if ref $meta eq 'HASH' && $kind_names{ $meta->{'kind'} // '' };
	}
	my $zone = $p->{'zone'} // '';
	$zone = $zone_alias{$zone} if exists $zone_alias{$zone};
	if (!length $zone && $obs->{'symptom'} && $_subs_provides->('health_symptom_default_zone')) {
		$zone = eval { &subs::health_symptom_default_zone($obs->{'symptom'}) } || '';
	}
	if (!length($obs->{'part'} // '') && $obs->{'symptom'} && $_subs_provides->('health_symptom_default_part')) {
		$obs->{'part'} = eval { &subs::health_symptom_default_part($obs->{'symptom'}) } || '';
	}
	if (!length $zone && length($obs->{'part'} // '') && $_subs_provides->('health_part_default_zone')) {
		$zone = eval { &subs::health_part_default_zone($obs->{'part'}) } || '';
	}
	my $subject = health_person_app(&subs::unformat_name($p->{'person'} // ''));
	$subject = health_subject() unless length $subject;
	# When the words did not say how strong, the voice's own energy fills the
	# intensity (never the polarity - valence is the words' job), using the line
	# the person's own stated energies taught. The features and the calibration
	# are kept on the row so the Self app can chart and re-fit them.
	my $prosody = (ref $p->{'prosody'} eq 'HASH' && $p->{'prosody'}->{'ok'}) ? $p->{'prosody'} : undef;
	# A disabled source keeps its acoustic data off the feeling too, not just out
	# of the log: the source defaults to the catch-all when the caller names none.
	$prosody = undef if $prosody && !$prosody_source_allowed->($p->{'prosody_source'} // 'other');
	my $intensity_stated = defined $p->{'intensity'} && "$p->{'intensity'}" =~ /\d/;
	my $intensity_source = $intensity_stated ? 'words' : 'default';
	my $calibration;
	if (!$intensity_stated && $prosody && defined $prosody->{'rms'}) {
		$calibration = health_feel_calibration($subject);
		my $hint = int(($calibration->{'a'} // 0)
			+ ($calibration->{'b'} // 250) * ($prosody->{'rms'} || 0) + 0.5);
		$hint = 0 if $hint < 0;
		$hint = 100 if $hint > 100;
		$intensity = $hint;
		$intensity_source = 'prosody';
	}
	my $now = &subs::rightNow();
	# The moment the words name, not the moment they were typed. The parser
	# passes the time it read from an observation's own quote; otherwise the
	# whole description is read here, so the window and the voice agree. A
	# moment cannot be in the future, and no record is filed more than five
	# years back.
	my $at = 0;
	my $onset_text = (!ref $p->{'onset_text'} && defined $p->{'onset_text'}) ? "$p->{'onset_text'}" : '';
	my $physical = ($subtype eq 'physical')
		|| ($kind_names{$kind} && $zone_names{$zone})
		|| length($obs->{'symptom'} // '');
	if (defined $p->{'started_at'} && !ref $p->{'started_at'} && $p->{'started_at'} =~ /^\d{10,16}$/) {
		$at = 0 + $p->{'started_at'};
	}
	if (!$at && $physical && $_subs_provides->('health_symptom_onset_moment')) {
		my $m = eval { &subs::health_symptom_onset_moment($notes, $now) };
		if (ref $m eq 'HASH' && defined $m->{'at'}) {
			$at = 0 + $m->{'at'};
			$onset_text = $m->{'text'} if !length $onset_text && !ref $m->{'text'} && defined $m->{'text'};
		}
	}
	$at = $now unless $at > 0 && $at <= $now;
	my $oldest = $now - 5 * 365 * 24 * 60 * 60 * 1000;
	$at = $oldest if $at < $oldest;
	# The length the words gave, kept on the row and (when it is a sane episode)
	# on the appointment's own duration, so a "20 minutes" is not lost.
	my $duration_ms = 0;
	my $duration_text = '';
	if (exists $p->{'duration_ms'}) {
		if (defined $p->{'duration_ms'} && !ref $p->{'duration_ms'} && $p->{'duration_ms'} =~ /^\d{10,}$/) {
			$duration_ms = 0 + $p->{'duration_ms'};
			$duration_text = (!ref $p->{'duration_text'} && defined $p->{'duration_text'}) ? "$p->{'duration_text'}" : '';
		}
	}
	elsif ($physical && $_subs_provides->('health_symptom_duration')) {
		my $d = eval { &subs::health_symptom_duration($notes) };
		if (ref $d eq 'HASH' && $d->{'ms'}) {
			$duration_ms = 0 + $d->{'ms'};
			$duration_text = $d->{'text'} // '';
		}
	}
	$duration_ms = 0 unless $duration_ms > 0 && $duration_ms <= 30 * 24 * 60 * 60 * 1000;
	# A feeling the person states is a session: a current one starts it, a
	# historical one is a closed episode (start, then stop at its end). A
	# derived/check-in annotation stays a plain note. The model's tense read is
	# the first answer; a stated length whose end is already past is historical
	# even when the model did not say so.
	my $state = lc(_feel_text($p->{'state'} // '', 20));
	$state = '' unless $state =~ /^(?:current|historical)$/;
	$state = 'historical' if !length $state && $duration_ms && ($at + $duration_ms) <= $now - 60_000;
	$state = 'current' unless length $state;
	my $historical = $state eq 'historical' ? 1 : 0;
	my $session = exists $p->{'session'} ? ($p->{'session'} ? 1 : 0) : 1;
	$session = 0 if $source eq 'coding' || $source eq 'prosody';
	# The record's own name, so the Appointments list reads "Digestive issues"
	# rather than the row's type word.
	my $title = length($obs->{'custom'} // '') ? $obs->{'custom'} : '';
	if (!length $title && $obs->{'symptom'} && $_subs_provides->('health_symptom_meta')) {
		my $meta = eval { &subs::health_symptom_meta($obs->{'symptom'}) };
		$title = $meta->{'label'} if ref $meta eq 'HASH' && length($meta->{'label'} // '');
	}
	$title = &subs::format_name($feeling) if !length $title && $_subs_provides->('format_name');
	$title = $feeling if !length $title;
	$title = &subs::format_name($kind) if !length $title && length $kind && $_subs_provides->('format_name');
	$title = $kind if !length $title && length $kind;
	# A derived reading may carry a bounded set of signals (a coding session's
	# follow-ups and outcome, say) beside the feeling, the same way a spoken one
	# carries prosody. Never a raw sentence: a short scalar per named signal.
	my %signals;
	if (ref $p->{'signals'} eq 'HASH') {
		my $seen = 0;
		for my $key ( sort keys %{ $p->{'signals'} } ) {
			next unless defined $p->{'signals'}{$key} && !ref $p->{'signals'}{$key};
			next unless $key =~ /^[a-z][a-z0-9_]{0,30}$/;
			$signals{$key} = substr("$p->{'signals'}{$key}", 0, 120);
			last if ++$seen >= 12;
		}
	}

	# Every feeling is its own app with pos=feel, the same shape the hand-recorded
	# feelings take; the next write derives pos from that setting too.
	eval { &subs::setting_setter({ app => $feeling, setting => 'pos', value => 'feel' }) };
	my $measure = {
		intensity => "$intensity", polarity => "$polarity",
		ts => "$at", uuid => &subs::random_string_creator(11),
	};
	my $appt = eval {
		&Manager::appointment_writer($c, {
			app => $feeling, pos => 'feel', type => ($session ? 'start' : 'note'), timestamp => $at,
			notes => $notes, measures => encode_json([ $measure ]), source => $source,
			data => encode_json({
				feeling => $feeling, subtype => $subtype,
				source => $source, person => $subject,
				title => $title, state => $state,
				($historical ? (historical => 1) : ()),
				intensity_source => $intensity_source,
				($at != $now ? (onset_at => 0 + $at) : ()),
				(length $onset_text ? (onset_text => $onset_text) : ()),
				($duration_ms ? (duration_ms => 0 + $duration_ms) : ()),
				(length $duration_text ? (duration_text => $duration_text) : ()),
				($calibration ? (intensity_calibration => {
					a => 0 + ($calibration->{'a'} // 0),
					b => 0 + ($calibration->{'b'} // 250),
					n => 0 + ($calibration->{'n'} || 0),
					source => ($calibration->{'source'} // 'default'),
				}) : ()),
				($prosody ? (prosody => {
					rms => 0 + ($prosody->{'rms'} || 0),
					peak => 0 + ($prosody->{'peak'} || 0),
					zcr => 0 + ($prosody->{'zcr'} || 0),
					seconds => 0 + ($prosody->{'seconds'} || 0),
					format => 0 + ($prosody->{'format'} || 0),
					pitch_hz => 0 + ($prosody->{'pitch_hz'} || 0),
					speaking_rate => 0 + ($prosody->{'speaking_rate'} || 0),
					voiced => 0 + ($prosody->{'voiced'} || 0),
				}) : ()),
				(%signals ? (signals => \%signals) : ()),
				(%{$obs}),
			}),
		});
	};
	return { ok => 0, error => 'the feeling could not be written' }
		unless ref $appt eq 'HASH' && ($appt->{'uuid'} || '') =~ /^[A-Za-z0-9_-]{1,90}$/;
	# A past episode is closed at its own end, so the row reads as a stop with a
	# length instead of an open session that started at breakfast. A zero-length
	# episode (only "this morning" was said) still closes, at its onset.
	my $closed = 0;
	if ($session && $historical) {
		my $stop_at = $duration_ms ? $at + $duration_ms : $at;
		$stop_at = $now if $stop_at > $now;
		my $stop = eval {
			&Manager::appointment_writer($c, {
				app => $feeling, type => 'stop', uuid => $appt->{'uuid'}, timestamp => $stop_at,
			});
		};
		$closed = (ref $stop eq 'HASH') ? 1 : 0;
	}

	my $promoted;
	if ($kind_names{$kind} && $zone_names{$zone}) {
		my $list = _feel_experiences();
		my $severity = $intensity > 0 ? $intensity / 100 : 0.6;
		my %entry = (
			zone => $zone, kind => $kind, severity => 0 + $severity, ts => 0 + $at,
			uuid => &subs::random_string_creator(18), appt_uuid => $appt->{'uuid'},
			feeling => $feeling,
			($session && $historical && $closed ? (historical => 1) : ()),
		);
		# The descriptor and its qualifiers ride beside the zone and kind so the
		# map and the doctor-facing record name the actual thing (itchy, rash,
		# mole), not only the broad family.
		foreach my $key (keys %{$obs}) { $entry{$key} = $obs->{$key}; }
		delete $entry{'zone_raw'} unless length($entry{'zone_raw'} // '');
		push @{$list}, \%entry;
		# A custom phrase used three times joins the shelf; its stable id is
		# written onto every matching row so the recurrence can see it.
		if (length($entry{'custom'} // '')) {
			eval { require JawnOS::Domain::HealthSymptom; 1 };
			my $r = eval {
				&subs::health_symptom_custom_note({
					custom => $entry{'custom'}, kind => $kind, zone => $zone,
					part => $entry{'part'}, now => $now,
				});
			};
			$promoted = $r if ref $r eq 'HASH' && $r->{'promoted'} && length($r->{'id'} // '');
			my $id = eval { &subs::health_symptom_promoted_id($entry{'custom'}) } || '';
			if (length $id) {
				for my $e ( @{$list} ) {
					next unless ($e->{'custom'} // '') eq $entry{'custom'};
					next if length($e->{'symptom'} // '');
					$e->{'symptom'} = $id;
				}
			}
		}
		&subs::setting_setter({ app => 'health', setting => 'experiences', value => encode_json($list) });
	}

	return {
		ok => 1,
		appointment => {
			uuid => $appt->{'uuid'}, app => $feeling, feeling => $feeling,
			subtype => $subtype, intensity => 0 + $intensity, polarity => 0 + $polarity,
			source => $source, person => $subject, timestamp => 0 + $at,
			title => $title, state => $state,
			type => ($session ? (($historical && $closed) ? 'stop' : 'start') : 'note'),
			($session && $historical && $closed ? (historical => 1) : ()),
			($kind_names{$kind} ? (kind => $kind) : ()),
			($zone_names{$zone} ? (zone => $zone) : ()),
			(length $onset_text ? (onset_text => $onset_text) : ()),
			($duration_ms ? (duration => 0 + $duration_ms, (length $duration_text ? (duration_text => $duration_text) : ())) : ()),
		},
		($promoted ? (promoted => [ {
			id => $promoted->{'id'}, label => $promoted->{'label'}, kind => $promoted->{'kind'},
		} ]) : ()),
	};
}

# --- a reading from the coding agent -----------------------------------------
# The IDE's Agent mode is a daily surface, so its work is a fourth input to the
# person's mood. The reading is derived from the person's own follow-up turns
# (never the task text, never the agent's reply) and the run's outcome, then
# written as one source=coding feeling per conversation per day. Off unless the
# person turns the source on. It is a reading, not a diagnosis.

my $CODING_FEEL_MAX_FOLLOWUPS = 24;
my $CODING_FEEL_DAY_MAX = 50;

# The automatic feeling reads, and the one Sources control that enables them.
# `health/feel_sources` is a JSON array of these keys (a comma list is read too,
# for a hand-written row). Absent or unreadable falls back to each source's own
# legacy switch, so an existing house keeps exactly what it had; once the row
# exists it decides all three, whether or not an old per-source row disagrees.
# Defaults preserve the old behaviour: the Guide and spoken turns on, the coding
# agent off.
my @feel_source_ids = qw(guide voice coding);

# The saved list, or undef when the setting is absent or unreadable. An empty
# list is a real choice (every automatic read off); a non-empty list holding no
# known key is a damaged row, so it falls back instead of silently stopping all.
sub health_feel_sources {
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'feel_sources', device => 'all' }) };
	$raw = eval { &subs::setting_grabber({ app => 'health', setting => 'feel_sources' }) }
		unless defined $raw && !ref $raw && length $raw;
	return undef unless defined $raw && !ref $raw && length $raw;
	my @given;
	if ($raw =~ /^\s*\[/) {
		my $list = eval { decode_json $raw };
		return undef unless ref $list eq 'ARRAY';
		@given = @{$list};
	} else {
		@given = split /\s*,\s*/, $raw;
	}
	@given = grep { defined $_ && !ref $_ && length "$_" } @given;
	my %wanted = map { $_ => 1 } @given;
	my @known = grep { $wanted{$_} } @feel_source_ids;
	return undef if @given && !@known;
	return [ @known ];
}

# Whether one automatic read may run. The new Sources list decides when it is
# present; otherwise the source's own switch does, with the old defaults.
sub health_feel_source_on {
	my ($source) = @_;
	$source = '' if !defined $source || ref $source;
	my $list = health_feel_sources();
	return (scalar(grep { $_ eq $source } @{$list}) ? 1 : 0) if defined $list;
	# An older house: the per-source rows are the only switch, and a missing or
	# malformed one keeps the read it had. The Guide reads on unless explicitly
	# off; a spoken turn reads on unless explicitly off; the coding agent is off
	# until explicitly on.
	if ($source eq 'guide') {
		my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'guide_feel', device => 'all' }) };
		return 1 unless defined $raw && !ref $raw && length $raw;
		return ($raw eq 'on') ? 1 : 0;
	}
	if ($source eq 'voice') {
		my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'voice_feel', device => 'all' }) };
		return 1 unless defined $raw && !ref $raw && length $raw;
		return 0 if $raw eq 'off';
		return 1;
	}
	if ($source eq 'coding') {
		my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'coding_feel', device => 'all' }) };
		return (defined $raw && !ref $raw && $raw eq 'on') ? 1 : 0;
	}
	return 0;
}

# The coding source switch. Absent reads off: a new input never starts reading a
# person without them choosing it.
sub health_coding_feel_on { return health_feel_source_on('coding'); }

# The Guide conversation starts on: it only notes a feeling the person states in
# their own words, the same self-report the Health window and the voice path
# write. It never infers a mood from a task, an answer or a silence, and turning
# it off stops it at once.
sub health_guide_feel_on { return health_feel_source_on('guide'); }

# A spoken turn also starts on: the automatic read is the same parser and the
# same one short follow-up the Health window and the Guide use, on words the
# person said out loud. Turning it off stops this automatic read and nothing
# else: the explicit "record that I feel X" command is a direct write and still
# lands (see health_voice_feel_turn and _voice_feel_turn).
sub health_voice_feel_on { return health_feel_source_on('voice'); }

# A spoken feeling records at once by default: speaking it is the act. When
# `health/voice_feel_confirm` is on, the voice asks one short yes/no question
# before it writes and keeps the parsed feeling only until the answer.
sub health_voice_feel_confirm_on {
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'voice_feel_confirm', device => 'all' }) };
	return (defined $raw && !ref $raw && "$raw" =~ /^(?:on|1|yes|true)$/i) ? 1 : 0;
}

# The pure read: the conversation's messages and the run's outcome in, a feeling
# hash or {} out. Only follow-up turns count for tone; the first turn is the
# task, and a task that says "fix the broken build" is not the person feeling
# broken. The outcome only moves the magnitude, never invents a tone.
sub _coding_feel_derive {
	my ($messages, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$messages = [] unless ref $messages eq 'ARRAY';
	my @user = grep {
		ref $_ eq 'HASH' && ($_->{'role'} // '') eq 'user'
			&& defined $_->{'content'} && !ref $_->{'content'} && length "$_->{'content'}"
	} @$messages;
	my @reaction = @user > 1
		? map { "$_->{'content'}" } @user[ 1 .. ($#user < $CODING_FEEL_MAX_FOLLOWUPS ? $#user : $CODING_FEEL_MAX_FOLLOWUPS) ]
		: ();
	my $followups = scalar @reaction;
	return {} unless $followups;
	my $text = lc join(' ', @reaction);
	my $frustration = 0;
	$frustration++ while $text =~ /\b(still|again|not working|doesn't work|didn't work|not fixed|didn't fix|same (?:thing|problem|error)|wrong|ugh|annoyed|frustrated|stuck)\b/g;
	my $praise = 0;
	$praise++ while $text =~ /\b(thanks|thank you|perfect|great|nice|works|worked|fixed|love it|brilliant|excellent|appreciate)\b/g;
	my $net = $praise - $frustration;
	return {} unless $net;
	my $failed = $opts->{'failed'} ? 1 : 0;
	my $ok = $opts->{'ok'} ? 1 : 0;
	my $hour = $opts->{'hour'};
	$hour = (localtime())[2] unless defined $hour && "$hour" =~ /^\d+$/;
	$hour = int($hour);
	my $polarity = 50 + 12 * $net;
	my $intensity = 45 + 6 * abs($net);
	# A failed run deepens a bad read and a clean finish warms a good one; neither
	# can turn a neutral follow-up into a feeling.
	if ($failed && $net < 0) { $polarity -= 4; $intensity += 4; }
	if ($ok && $net > 0) { $polarity += 2; $intensity += 2; }
	$intensity -= 5 if $hour >= 22 || $hour < 6;
	$polarity = 0 if $polarity < 0;
	$polarity = 100 if $polarity > 100;
	$intensity = 0 if $intensity < 0;
	$intensity = 100 if $intensity > 100;
	return {
		feeling => $net > 0 ? 'relieved' : 'frustrated',
		intensity => int($intensity),
		polarity => int($polarity),
		followups => $followups,
		frustration => $frustration,
		praise => $praise,
		failed => $failed,
		ok => $ok,
		hour => $hour,
	};
}

my $CODING_FRICTION_WINDOW_MS = 60 * 60 * 1000;
my $CODING_FRICTION_KEEP_MS = 7 * 24 * 3600 * 1000;
my $CODING_FRICTION_MAX = 20;
my $CODING_FRICTION_CONVERSATIONS = 50;

my %coding_task_stop = map { $_ => 1 } qw(
	the a an and or but if then that this these those is are was were be been being
	do does did to of in on at for with from by about into over after before under above
	as so such not no yes can could would should will may might must how what when where
	why who which please
);

# A task signature: lowercase, punctuation gone, short filler dropped, first
# eight words. Two runs with the same signature are the person asking for the
# same thing again.
sub _coding_friction_signature {
	my ($task) = @_;
	return '' unless defined $task && !ref $task && length $task;
	my $q = lc "$task";
	$q =~ s/[^a-z0-9\s]//g;
	my @words = grep { length($_) > 1 && !$coding_task_stop{$_} } split /\s+/, $q;
	return '' unless @words;
	@words = @words[0 .. 7] if @words > 8;
	return join(' ', @words);
}

# The behaviour-only read: how rough the last hour of this conversation was.
# `prior` is the recorded signals (oldest first); the current run is judged
# against them. A retry counts only when the run before it failed, was stopped
# or was itself a retry, so asking for the same thing twice after a success is
# not friction. Two friction signals inside the hour are the mild threshold.
sub _coding_friction_derive {
	my ($prior, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$prior = [] unless ref $prior eq 'ARRAY';
	my $now = (defined $opts->{'now'} && "$opts->{'now'}" =~ /^\d+$/) ? 0 + $opts->{'now'} : 0;
	my $sig = (defined $opts->{'sig'} && !ref $opts->{'sig'}) ? "$opts->{'sig'}" : '';
	my @recent = grep {
		ref $_ eq 'HASH' && defined $_->{'at'} && "$_->{'at'}" =~ /^\d+$/
			&& (0 + $_->{'at'}) <= $now && (0 + $_->{'at'}) >= $now - $CODING_FRICTION_WINDOW_MS
	} @$prior;
	my $failed = $opts->{'failed'} ? 1 : 0;
	my $cancelled = $opts->{'cancelled'} ? 1 : 0;
	my $retry = 0;
	if (length $sig && @recent) {
		my $latest = $recent[-1];
		my $k = defined $latest->{'kind'} ? "$latest->{'kind'}" : '';
		$retry = 1 if (($latest->{'sig'} // '') eq $sig)
			&& ($k eq 'failed' || $k eq 'cancelled' || $k eq 'retry');
	}
	my $kind = $cancelled ? 'cancelled' : $failed ? 'failed' : $retry ? 'retry' : 'done';
	my ($count, $n_failed, $n_cancel, $n_retry) = (0, 0, 0, 0);
	for my $e (@recent) {
		my $k = defined $e->{'kind'} ? "$e->{'kind'}" : '';
		next unless $k eq 'failed' || $k eq 'cancelled' || $k eq 'retry';
		$count++;
		$n_failed++ if $k eq 'failed';
		$n_cancel++ if $k eq 'cancelled';
		$n_retry++ if $k eq 'retry';
	}
	$count++ if $failed || $cancelled || $retry;
	$n_failed++ if $failed;
	$n_cancel++ if $cancelled;
	$n_retry++ if $retry;
	return {
		kind => $kind,
		count => $count,
		failed => $n_failed,
		cancels => $n_cancel,
		retries => $n_retry,
		friction => ($count >= 2 ? 1 : 0),
	};
}

# The model's read of the person's follow-up turns, for the sessions the rule
# set cannot name. It sees only the person's messages - never the code, never
# the agent's reply - and answers one closed JSON object. A model that is not
# set, a failed call or an unparseable reply is no reading, so the behaviour
# fallback still covers the session. `health/coding_model_tone` can turn it off.
sub health_coding_model_on {
	my $v = eval { &subs::setting_grabber({ app => 'health', setting => 'coding_model_tone', device => 'all' }) };
	return 1 unless defined $v && length "$v";
	return 0 if "$v" =~ /^(?:0|off|no|false|disabled)$/i;
	return 1;
}

# The minimum confidence a model tone read must report to stand in for the
# person's words, 0-100, a house-wide slider. 50 when unset. It is a setting
# because a long illness or a reading we cannot measure should not be pinned to
# one hard-coded floor.
sub health_coding_model_confidence {
	my $v = eval { &subs::setting_grabber({ app => 'health', setting => 'coding_model_confidence', device => 'all' }) };
	return 50 unless defined $v && !ref $v && "$v" =~ /^-?\d+(?:\.\d+)?$/;
	my $n = int($v);
	$n = 0 if $n < 0;
	$n = 100 if $n > 100;
	return $n;
}

sub _coding_model_tone {
	my ($messages) = @_;
	$messages = [] unless ref $messages eq 'ARRAY';
	my @user = grep {
		ref $_ eq 'HASH' && ($_->{'role'} // '') eq 'user'
			&& defined $_->{'content'} && !ref $_->{'content'} && length "$_->{'content'}"
	} @$messages;
	return {} unless @user > 1;
	my $last = $#user < 9 ? $#user : 9;
	my @reaction = map { substr("$_->{'content'}", 0, 200) } @user[ 1 .. $last ];
	return {} unless @reaction;
	my $system = 'You read the person\'s follow-up messages in a coding session and rate their tone. '
		. 'Reply with exactly one JSON object and nothing else: '
		. '{"tone":"frustrated|relieved|neutral","polarity":0-100,"intensity":0-100,"confidence":0-100}. '
		. 'polarity is how pleasant (0 unpleasant, 100 pleasant); intensity is how strong; confidence is how sure. '
		. 'A factual request or a neutral correction is neutral, not frustrated. '
		. 'Never infer from code or from the task.';
	my $out = eval {
		&subs::evaluation_model_call_role('help_assistant', $system, join("\n", @reaction),
			&subs::ai_role_thinking_effective('help_assistant'), { json => 1 });
	};
	my $raw = eval { &subs::json_from_model($out) } || {};
	return {} unless ref $raw eq 'HASH';
	my $tone = (defined $raw->{'tone'} && !ref $raw->{'tone'}) ? lc "$raw->{'tone'}" : '';
	return {} unless $tone eq 'frustrated' || $tone eq 'relieved' || $tone eq 'neutral';
	my $clamp = sub {
		my ($value) = @_;
		return 50 unless defined $value && !ref $value && "$value" =~ /^-?\d+(?:\.\d+)?$/;
		$value += 0;
		$value = 0 if $value < 0;
		$value = 100 if $value > 100;
		return int($value + 0.5);
	};
	return {
		tone => $tone,
		polarity => $clamp->($raw->{'polarity'}),
		intensity => $clamp->($raw->{'intensity'}),
		confidence => $clamp->($raw->{'confidence'}),
	};
}

my $coding_friction_map = sub {
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'coding_friction', device => 'all' }) };
	my $map = (defined $raw && !ref $raw && length $raw) ? eval { decode_json($raw) } : undef;
	return ref $map eq 'HASH' ? $map : {};
};

# Append this run to the conversation's bounded history. Entries older than a
# week, beyond twenty, or in a conversation beyond the newest fifty are dropped.
sub _coding_friction_record {
	my ($map, $conversation, $entry, $now) = @_;
	$map = {} unless ref $map eq 'HASH';
	my $keep_since = (defined $now && "$now" =~ /^\d+$/) ? 0 + $now - $CODING_FRICTION_KEEP_MS : 0;
	my $prior = ref $map->{$conversation} eq 'ARRAY' ? $map->{$conversation} : [];
	my @keep = grep {
		ref $_ eq 'HASH' && defined $_->{'at'} && "$_->{'at'}" =~ /^\d+$/
			&& (0 + $_->{'at'}) >= $keep_since
	} @$prior;
	push @keep, $entry;
	@keep = @keep[-$CODING_FRICTION_MAX .. -1] if @keep > $CODING_FRICTION_MAX;
	$map->{$conversation} = \@keep;
	my @conv = sort {
		my $am = (ref $map->{$a} eq 'ARRAY' && ref $map->{$a}[-1] eq 'HASH') ? (0 + ($map->{$a}[-1]{'at'} || 0)) : 0;
		my $bm = (ref $map->{$b} eq 'ARRAY' && ref $map->{$b}[-1] eq 'HASH') ? (0 + ($map->{$b}[-1]{'at'} || 0)) : 0;
		$bm <=> $am;
	} keys %$map;
	splice(@conv, $CODING_FRICTION_CONVERSATIONS) if @conv > $CODING_FRICTION_CONVERSATIONS;
	my %keep_map = map { $_ => $map->{$_} } @conv;
	my $json = eval { encode_json(\%keep_map) };
	eval { &subs::setting_setter({ app => 'health', setting => 'coding_friction', device => 'all', value => $json }) } if defined $json;
	return \%keep_map;
}

my $coding_feel_day_map = sub {
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'coding_feel_day', device => 'all' }) };
	my $map = (defined $raw && !ref $raw && length $raw) ? eval { decode_json($raw) } : undef;
	return ref $map eq 'HASH' ? $map : {};
};

sub _coding_feel_day_taken {
	my ($conversation, $day) = @_;
	my $map = $coding_feel_day_map->();
	return (($map->{$conversation} // '') eq (defined $day ? "$day" : '')) ? 1 : 0;
}

sub _coding_feel_day_mark {
	my ($conversation, $day) = @_;
	my $map = $coding_feel_day_map->();
	$map->{$conversation} = "$day";
	my @keys = sort { ($map->{$b} // '') cmp ($map->{$a} // '') } keys %$map;
	splice(@keys, $CODING_FEEL_DAY_MAX) if @keys > $CODING_FEEL_DAY_MAX;
	my %keep = map { $_ => $map->{$_} } @keys;
	my $json = eval { encode_json(\%keep) };
	eval { &subs::setting_setter({ app => 'health', setting => 'coding_feel_day', device => 'all', value => $json }) } if defined $json;
	return 1;
}

# One reading per conversation per day, when the source is on and either the
# person's own words carry a tone or the last hour was rough. A neutral run does
# not spend the day, so a later reaction can still be read. The run is recorded
# in the conversation's friction history on every read, whether or not it writes.
# Everything is guarded and returns a hash.
sub health_coding_feel {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return { ok => 0, skipped => 'off' } unless &health_coding_feel_on();
	my $conversation = (defined $opts->{'conversation'} && !ref $opts->{'conversation'}) ? "$opts->{'conversation'}" : '';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	my $now = $opts->{'now'};
	$now = &subs::rightNow() unless defined $now && "$now" =~ /^\d+$/;
	my $day = (defined $opts->{'day'} && !ref $opts->{'day'} && length "$opts->{'day'}")
		? "$opts->{'day'}" : &subs::day_key($now);
	return { ok => 0, skipped => 'read' } if &_coding_feel_day_taken($conversation, $day);
	my $hour = (localtime(int($now / 1000)))[2];
	my $sig = &_coding_friction_signature($opts->{'task'});
	my $friction_map = $coding_friction_map->();
	my $prior = ref $friction_map->{$conversation} eq 'ARRAY' ? $friction_map->{$conversation} : [];
	my $word = &_coding_feel_derive($opts->{'messages'}, {
		failed => $opts->{'failed'}, ok => $opts->{'ok'}, hour => $hour,
	});
	my $friction = &_coding_friction_derive($prior, {
		now => $now, sig => $sig,
		failed => $opts->{'failed'}, cancelled => $opts->{'cancelled'},
	});
	# Record the run for the next one before deciding: a single rough run is not
	# a reading, but it is half of the pattern the next run completes.
	&_coding_friction_record($friction_map, $conversation, {
		at => int($now), kind => $friction->{'kind'}, sig => $sig,
	}, $now);
	my $read = (ref $word eq 'HASH' && length($word->{'feeling'} // '')) ? $word : undef;
	my $basis = 'words';
	my $model;
	if (!defined $read && $opts->{'model_read'} && &health_coding_model_on()) {
		my $tone = &_coding_model_tone($opts->{'messages'});
		if (ref $tone eq 'HASH' && $tone->{'tone'} ne 'neutral' && ($tone->{'confidence'} || 0) >= &health_coding_model_confidence()) {
			$read = {
				feeling => $tone->{'tone'} eq 'frustrated' ? 'frustrated' : 'relieved',
				intensity => $tone->{'intensity'},
				polarity => $tone->{'polarity'},
			};
			$basis = 'model';
			$model = $tone;
		}
	}
	if (!defined $read && $friction->{'friction'}) {
		$read = { feeling => 'stuck', intensity => 55, polarity => 42 };
		$basis = 'behaviour';
	}
	return { ok => 0, skipped => 'neutral' } unless defined $read;
	my $subject = &health_subject();
	my $reason = $basis eq 'behaviour'
		? 'coding: a rough session (' . $friction->{'count'} . ' signals in an hour)'
		: $basis eq 'model'
			? 'coding: ' . $read->{'feeling'} . ' (model, confidence ' . ($model->{'confidence'} || 0) . ')'
			: 'coding: ' . $read->{'feeling'} . ' after ' . ($read->{'followups'} || 0) . ' follow-up(s)';
	my $r = eval {
		&health_feel_write(&subs::controller_builder(), {
			feeling => $read->{'feeling'},
			person => $subject,
			subtype => 'emotional',
			intensity => $read->{'intensity'},
			polarity => $read->{'polarity'},
			notes => $reason,
			source => 'coding',
			signals => {
				basis => $basis,
				followups => ($read->{'followups'} || 0),
				frustration => ($read->{'frustration'} || 0),
				praise => ($read->{'praise'} || 0),
				($basis eq 'model' ? (tone => $model->{'tone'}, confidence => $model->{'confidence'}) : ()),
				outcome => $opts->{'failed'} ? 'failed' : ($opts->{'cancelled'} ? 'cancelled' : 'finished'),
				failed => $friction->{'failed'},
				cancels => $friction->{'cancels'},
				retries => $friction->{'retries'},
				hour => $hour,
			},
		});
	};
	return { ok => 0, skipped => 'write failed' } unless ref $r eq 'HASH' && $r->{'ok'};
	&_coding_feel_day_mark($conversation, $day);
	return { ok => 1, feeling => $read->{'feeling'}, basis => $basis, appointment => $r->{'appointment'} };
}

# The Guide conversation as an input. A person talking to the Guide says how
# they feel in ordinary words ("it's been a long day", "I'm so stressed"), and
# that is a self-report, not a derived reading: note it in Health the way the
# Health window and the voice path already do. Only explicit words in the
# person's own turn count - the Guide's reply is never read, nothing is
# inferred from a task or a silence, and one row per feeling per conversation
# per day keeps a long chat from flooding the chart.
my @guide_feel_rules = (
	{ feeling => 'tired', subtype => 'emotional', intensity => 55, polarity => 35,
	  re => qr/\b(?:long|rough|hard|tough|busy|full) day\b|\b(?:exhausted|wiped|drained|knackered|tired|worn out|sleepy|beat)\b/i },
	{ feeling => 'stressed', subtype => 'emotional', intensity => 58, polarity => 32,
	  re => qr/\b(?:stressed|stress|overwhelmed|overloaded|swamped|too much|under pressure)\b/i },
	{ feeling => 'anxious', subtype => 'emotional', intensity => 58, polarity => 30,
	  re => qr/\b(?:anxious|anxiety|nervous|worried|on edge|panick\w*)\b/i },
	{ feeling => 'sad', subtype => 'emotional', intensity => 55, polarity => 25,
	  re => qr/\b(?:sad|depressed|depression|miserable|heartbroken|lonely|feeling down|feeling low)\b/i },
	{ feeling => 'frustrated', subtype => 'emotional', intensity => 58, polarity => 28,
	  re => qr/\b(?:frustrated|frustrating|annoyed|angry|irritated|fed up|pissed)\b/i },
	{ feeling => 'happy', subtype => 'emotional', intensity => 60, polarity => 80,
	  re => qr/\b(?:happy|glad|excited|hopeful|proud|relieved|grateful|content|feeling good)\b/i },
	{ feeling => 'sore', subtype => 'physical', intensity => 55, polarity => 30,
	  re => qr/\b(?:sore|ache|aching|pain|hurts?|headache|migraine|nauseous|unwell|sick)\b/i },
);
my $GUIDE_FEEL_DAY_KEEP_MS = 7 * 24 * 3600 * 1000;
my $GUIDE_FEEL_DAY_MAX = 100;

my $guide_feel_day_map = sub {
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'guide_feel_day', device => 'all' }) };
	my $map = (defined $raw && !ref $raw && length $raw) ? eval { decode_json($raw) } : undef;
	return ref $map eq 'HASH' ? $map : {};
};

sub _guide_feel_day_key {
	my ($now) = @_;
	my @t = localtime(defined $now && "$now" =~ /^\d+$/ ? int($now / 1000) : time);
	return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
}

sub _guide_feel_day_taken {
	my ($conversation, $day, $feeling) = @_;
	my $map = $guide_feel_day_map->();
	my $entry = $map->{$conversation};
	return 0 unless ref $entry eq 'HASH' && ($entry->{'day'} // '') eq $day;
	my $seen = ref $entry->{'seen'} eq 'HASH' ? $entry->{'seen'} : {};
	return $seen->{$feeling} ? 1 : 0;
}

sub _guide_feel_day_mark {
	my ($conversation, $day, $feeling, $now) = @_;
	my $map = $guide_feel_day_map->();
	my %keep;
	foreach my $key ( keys %{$map} ) {
		my $entry = $map->{$key};
		next unless ref $entry eq 'HASH' && defined $entry->{'at'} && "$entry->{'at'}" =~ /^\d+$/;
		next if $now - (0 + $entry->{'at'}) > $GUIDE_FEEL_DAY_KEEP_MS;
		$keep{$key} = $entry;
	}
	my $entry = (ref $keep{$conversation} eq 'HASH' && ($keep{$conversation}->{'day'} // '') eq $day)
		? $keep{$conversation} : { day => $day, seen => {} };
	$entry->{'seen'} = {} unless ref $entry->{'seen'} eq 'HASH';
	$entry->{'seen'}->{$feeling} = 1;
	$entry->{'at'} = $now;
	$keep{$conversation} = $entry;
	if (scalar keys %keep > $GUIDE_FEEL_DAY_MAX) {
		my @conv = sort { (0 + ($keep{$b}->{'at'} || 0)) <=> (0 + ($keep{$a}->{'at'} || 0)) } keys %keep;
		splice(@conv, $GUIDE_FEEL_DAY_MAX);
		%keep = map { $_ => $keep{$_} } @conv;
	}
	my $json = eval { encode_json(\%keep) };
	eval { &subs::setting_setter({ app => 'health', setting => 'guide_feel_day', device => 'all', value => $json }) } if defined $json;
	return 1;
}

sub health_guide_feel {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return { ok => 0, skipped => 'off' } unless &health_guide_feel_on();
	# The acting Guide reads its turn with the Health parser before it answers,
	# because the words may need that parser's one short follow-up. That read
	# claims the turn, so this rule path stands down for it; the reader calls
	# back here with `force` when the model read fails, and a turn nobody claimed
	# (a voice turn, a test) still reads here exactly as before.
	return { ok => 0, skipped => 'parser' }
		if !$opts->{'force'} && &_guide_feel_claim_take($opts->{'conversation'}, $opts->{'question'});
	my $question = _feel_text($opts->{'question'} // '', 1000);
	return { ok => 0, skipped => 'empty' } unless length $question;
	my @found;
	# The physical read first: a clause that names a body part and a symptom is
	# more specific than the generic "sore" rule, and carries the descriptor,
	# the qualifiers and the evidence the record needs.
	my @physical;
	if ($_subs_provides->('health_symptom_readings')) {
		my $readings = eval { &subs::health_symptom_readings($question) } || [];
		my %seen;
		foreach my $r ( @{$readings} ) {
			next unless ref $r eq 'HASH';
			my $symptom = (ref $r->{'symptoms'} eq 'ARRAY' && @{ $r->{'symptoms'} }) ? $r->{'symptoms'}[0] : '';
			my $kind = $r->{'kind'} // '';
			next unless (length $symptom || length $kind) && (length($r->{'zone'} // '') || length $symptom);
			my $meta = length $symptom ? (eval { &subs::health_symptom_meta($symptom) } || {}) : {};
			$kind = $meta->{'kind'} if !length $kind && length($meta->{'kind'} // '');
			next unless length $kind;
			my $key = join('|', $r->{'zone'} // '', $kind, $symptom);
			next if $seen{$key}++;
			my $mods = ref $r->{'modifiers'} eq 'HASH' ? $r->{'modifiers'} : {};
			my $trend = $mods->{'trend'} // '';
			my $feeling = ($trend eq 'cleared') ? 'better'
				: ($trend eq 'better') ? 'improving'
				: ($symptom || $kind);
			my %row = (
				feeling => $feeling, subtype => 'physical', intensity => 55, polarity => 32,
				($trend =~ /^(?:better|cleared)$/ ? () : (kind => $kind, zone => $r->{'zone'} // '')),
				($symptom ? (symptom => $symptom) : ()),
				($r->{'part'} ? (part => $r->{'part'}) : ()),
				($mods->{'pattern'} ? (pattern => $mods->{'pattern'}) : ()),
				($mods->{'onset'} ? (onset => $mods->{'onset'}) : ()),
				($mods->{'trend'} ? (trend => $mods->{'trend'}) : ()),
				($mods->{'evidence'} ? (evidence => $mods->{'evidence'}) : ()),
				($mods->{'certainty'} ? (certainty => $mods->{'certainty'}) : ()),
				($mods->{'care'} ? (care => $mods->{'care'}) : ()),
				($mods->{'treatment'} ? (treatment => $mods->{'treatment'}) : ()),
				($mods->{'treatment_response'} ? (treatment_response => $mods->{'treatment_response'}) : ()),
			);
			push @physical, \%row;
			last if @physical >= 4;
		}
	}
	foreach my $rule (@guide_feel_rules) {
		# The specific physical read already speaks for "sore"/"ache"; the
		# generic rule would add a second, coarser row for the same words.
		next if @physical && $rule->{'feeling'} eq 'sore';
		push @found, $rule if $question =~ $rule->{'re'};
		last if scalar @found >= 3;
	}
	push @found, @physical;
	return { ok => 0, skipped => 'no-feeling' } unless @found;
	my $now = &subs::rightNow();
	$now = time * 1000 unless defined $now && "$now" =~ /^\d+$/;
	my $day = _guide_feel_day_key($now);
	my $conversation = _feel_text($opts->{'conversation'} // '', 120);
	$conversation = 'guide' unless length $conversation;
	my $surface = _feel_text($opts->{'surface'} // 'act', 25);
	my @written;
	foreach my $rule (@found) {
		next if &_guide_feel_day_taken($conversation, $day, $rule->{'feeling'});
		my %extra;
		foreach my $key (qw(symptom zone part pattern onset trend evidence certainty care treatment treatment_response)) {
			$extra{$key} = $rule->{$key} if defined $rule->{$key} && !ref $rule->{$key} && length $rule->{$key};
		}
		my $r = eval {
			&health_feel_write(&subs::controller_builder(), {
				feeling => $rule->{'feeling'},
				subtype => $rule->{'subtype'},
				intensity => $rule->{'intensity'},
				polarity => $rule->{'polarity'},
				notes => 'said to the Guide: ' . $question,
				source => 'guide',
				signals => { basis => 'words', surface => $surface },
				%extra,
			});
		};
		next unless ref $r eq 'HASH' && $r->{'ok'};
		&_guide_feel_day_mark($conversation, $day, $rule->{'feeling'}, $now);
		push @written, $rule->{'feeling'};
	}
	return { ok => @written ? 1 : 0, skipped => @written ? '' : 'already', feelings => \@written };
}

# The words that even hint at a feeling. This is a cheap gate, never a read: a
# turn that names none of them is not handed to any model. The expressions are
# the Guide's own rules plus the body and mood words a description in the Health
# window uses, so "my hand is itchy" and "I am wiped out" get through while
# "what is the weather" does not.
my $guide_feel_hint_re = qr{
	\b(?:
		feel|feels|feeling|felt|
		tire[ds]?|exhaust\w*|fatigu\w*|drain\w*|wiped|sleepy|knackered|
		pain\w*|hurt\w*|sore|ach(?:e|es|ing|y)|
		stiff\w*|numb\w*|
		stress\w*|anxious|anxiety|\bnervous\w*|worr(?:y|ied|ies)|overwhelm\w*|overload\w*|
		nause\w*|sick|unwell|dizzy|faint\w*|
		rash\w*|itch\w*|swell\w*|swollen|lump|mole|symptom\w*|
		headache|migraine|stomach|throat|breath\w*|
		happy|sad|angry|frustrat\w*|depress\w*|miserable|lonely
	)\b
}xi;

sub _guide_feel_words {
	my ($text) = @_;
	return 0 unless defined $text && !ref $text && length $text;
	foreach my $rule (@guide_feel_rules) {
		return 1 if $text =~ $rule->{'re'};
	}
	return $text =~ $guide_feel_hint_re ? 1 : 0;
}

# The acting Guide's reader claims the turn it read, so the completed-turn hook
# - which runs seconds later, in the same worker, after the answer - does not
# add the rules' coarser row for the same words. One claim per conversation and
# question, spent by the first lookup and forgotten after two minutes. This is a
# process handshake only, never a record: the turn's own guide_turn row carries
# the durable truth.
our %GUIDE_FEEL_CLAIM;
my $GUIDE_FEEL_CLAIM_TTL = 120;

sub _guide_feel_claim_key {
	my ($conversation, $question) = @_;
	return '' unless defined $conversation && !ref $conversation && length $conversation;
	return '' unless defined $question && !ref $question && length $question;
	my $words = $question;
	$words =~ s/^\s+|\s+$//g;
	$words =~ s/\s+/ /g;
	return '' unless length $words;
	return substr($conversation, 0, 120) . "\0" . $words;
}

sub _guide_feel_claim_set {
	my ($conversation, $question) = @_;
	my $key = _guide_feel_claim_key($conversation, $question);
	return 0 unless length $key;
	my $now = time();
	foreach my $old ( keys %GUIDE_FEEL_CLAIM ) {
		delete $GUIDE_FEEL_CLAIM{$old} if $now - (0 + $GUIDE_FEEL_CLAIM{$old}) > $GUIDE_FEEL_CLAIM_TTL;
	}
	$GUIDE_FEEL_CLAIM{$key} = $now;
	return 1;
}

sub _guide_feel_claim_take {
	my ($conversation, $question) = @_;
	my $key = _guide_feel_claim_key($conversation, $question);
	return 0 unless length $key;
	my $at = $GUIDE_FEEL_CLAIM{$key};
	return 0 unless defined $at;
	delete $GUIDE_FEEL_CLAIM{$key};
	return (time() - (0 + $at) <= $GUIDE_FEEL_CLAIM_TTL) ? 1 : 0;
}

# A spoken yes or no for a held feeling. A negative word wins ("no, don't
# record it"), otherwise a plain yes or "record it" accepts. Anything else is a
# decline: the house does not record a feeling the person did not clearly say
# yes to.
sub _feel_confirm_yes {
	my ($text) = @_;
	return 0 unless defined $text && !ref $text && length $text;
	my $t = lc "$text";
	return 0 if $t =~ /\b(?:no|nope|nah|don'?t|do\s+not|cancel|stop|never\s*mind|forget\s+it|not\s+now)\b/;
	return 1 if $t =~ /\b(?:yes|yeah|yep|yup|sure|ok|okay|record|confirm|go\s+ahead|do\s+it|please)\b/;
	return 0;
}

# A confirmation pending: the parsed feeling was held on the last turn and this
# turn's words answer it. A yes writes the held feelings (with the clip's own
# prosody); a no spends the pending and records nothing.
sub _feel_confirm_apply {
	my ($opts, $pending, $question) = @_;
	my $conversation = _feel_text($opts->{'conversation'} // '', 120);
	$conversation = 'guide' unless length $conversation;
	my $surface = _feel_text($opts->{'surface'} // 'act', 25);
	my $source = lc _feel_text($opts->{'source'} // 'guide', 20);
	$source = 'guide' unless length $source;
	my $notes_prefix = defined $opts->{'notes_prefix'} && !ref $opts->{'notes_prefix'}
		? "$opts->{'notes_prefix'}" : 'said to the Guide: ';
	unless (&_feel_confirm_yes($question)) {
		return { ok => 0, consumed => 1, skipped => 'declined', feelings => [] };
	}
	my $notes = _feel_text($pending->{'context'} // '', 500);
	my $stored = ref $pending->{'feelings'} eq 'ARRAY' ? $pending->{'feelings'} : [];
	my $now = &subs::rightNow();
	$now = time * 1000 unless defined $now && "$now" =~ /^\d+$/;
	my $day = _guide_feel_day_key($now);
	my $extra = {};
	$extra->{'prosody'} = $pending->{'prosody'} if ref $pending->{'prosody'} eq 'HASH';
	$extra->{'prosody_source'} = $pending->{'prosody_source'}
		if defined $pending->{'prosody_source'} && !ref $pending->{'prosody_source'} && length "$pending->{'prosody_source'}";
	my @written;
	foreach my $f ( @{$stored} ) {
		next unless ref $f eq 'HASH';
		my $feeling = _feel_slug($f->{'feeling'} // $f->{'kind'} // '');
		next unless length $feeling;
		next if &_guide_feel_day_taken($conversation, $day, $feeling);
		my %write = (%{$extra}, %{$f});
		$write{'feeling'} = $feeling;
		$write{'notes'} = $notes_prefix . $notes;
		$write{'source'} = $source;
		$write{'signals'} = { basis => 'words', surface => $surface, confirmed => 1 };
		my $r = eval { &health_feel_write(&subs::controller_builder(), \%write) };
		next unless ref $r eq 'HASH' && $r->{'ok'};
		&_guide_feel_day_mark($conversation, $day, $feeling, $now);
		push @written, $feeling;
	}
	return { ok => @written ? 1 : 0, feelings => \@written, consumed => 1,
		skipped => @written ? '' : 'already' };
}

# The one reader behind a typed Guide turn and a spoken voice turn: the same
# parser splits the words, the same merge puts a follow-up answer back beside the
# description that raised it, and a vague description gets the same one short
# question. `pending` carries that question's stored context, so the answer is
# parsed against it and the reader never asks twice. Clear feelings are written
# here through the one writer, one row per feeling per conversation per day; the
# words the person said stay in the row's notes.
# $opts: question, conversation, surface, pending, source, notes_prefix, write
# (extra fields for the writer, such as a spoken turn's prosody), claim (default
# 1), fallback_rules (default 1). Returns { ok, feelings, skipped } and, when a
# question is needed, { ask, pending => { context, ask, asked_at, conversation } }.
sub _feel_turn_read {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $question = _feel_text($opts->{'question'} // '', 1000);
	return { ok => 0, skipped => 'empty' } unless length $question;
	my $conversation = _feel_text($opts->{'conversation'} // '', 120);
	$conversation = 'guide' unless length $conversation;
	my $surface = _feel_text($opts->{'surface'} // 'act', 25);
	my $source = lc _feel_text($opts->{'source'} // 'guide', 20);
	$source = 'guide' unless length $source;
	my $notes_prefix = defined $opts->{'notes_prefix'} && !ref $opts->{'notes_prefix'}
		? "$opts->{'notes_prefix'}" : 'said to the Guide: ';
	my $pending = ref $opts->{'pending'} eq 'HASH' ? $opts->{'pending'} : undef;
	# A confirmation waiting for a yes: the parsed feeling was held on the last
	# turn and this turn's words answer it. It runs before the word gate, because
	# "yes" names no feeling itself.
	if ($pending && $pending->{'confirm'}) {
		return _feel_confirm_apply($opts, $pending, $question);
	}
	my $confirm = $opts->{'confirm'} ? 1 : 0;
	# A stored follow-up owns this turn's words: the answer only means something
	# against the description that raised the question. Every other turn must
	# pass the cheap word gate before any model is called.
	return { ok => 0, skipped => 'neutral' } unless $pending || &_guide_feel_words($question);
	&_guide_feel_claim_set($conversation, $question) if ($opts->{'claim'} // 1);
	my $context = $pending ? _feel_text($pending->{'context'} // '', 500) : '';
	my $notes = $question;
	if (length $context) {
		my $merged = eval { &Manager::health_feel_merge_for_guide($context, $question) };
		$notes = _feel_text($merged, 500) if defined $merged && !ref $merged && length $merged;
	}
	my $parse = eval { &Manager::health_feel_parse_for_guide($question, $context) };
	# The parser is the window's model read, so it may be missing (a narrow load)
	# or fail (no model, a bad reply). The rules are the Guide's fallback and never
	# ask; a surface that has no switch-gated rule read (voice) reports the miss so
	# its own existing path can carry the turn instead.
	if (ref $parse ne 'HASH') {
		return { ok => 0, skipped => 'parser' } unless ($opts->{'fallback_rules'} // 1);
		my $rules = &health_guide_feel({
			question => $notes,
			conversation => $conversation,
			surface => $surface,
			force => 1,
		});
		$rules->{'consumed'} = 1 if $pending;
		return $rules;
	}
	my $feelings = ref $parse->{'feelings'} eq 'ARRAY' ? $parse->{'feelings'} : [];
	my $ask = _feel_text($parse->{'ask'} // '', 160);
	my $extra = ref $opts->{'write'} eq 'HASH' ? $opts->{'write'} : {};
	my $now = &subs::rightNow();
	$now = time * 1000 unless defined $now && "$now" =~ /^\d+$/;
	my $day = _guide_feel_day_key($now);
	my @pending_writes;
	foreach my $f ( @{$feelings} ) {
		next unless ref $f eq 'HASH';
		my $feeling = _feel_slug($f->{'feeling'} // $f->{'kind'} // '');
		next unless length $feeling;
		next if &_guide_feel_day_taken($conversation, $day, $feeling);
		my %payload = ( feeling => $feeling );
		foreach my $key (qw(subtype state kind zone symptom custom part surface extent quote
			pattern onset trend evidence certainty care treatment treatment_response
			severity_word zone_raw onset_text duration_text)) {
			$payload{$key} = $f->{$key}
				if defined $f->{$key} && !ref $f->{$key} && length $f->{$key};
		}
		foreach my $key (qw(intensity polarity started_at duration_ms)) {
			$payload{$key} = 0 + $f->{$key}
				if defined $f->{$key} && !ref $f->{$key} && "$f->{$key}" =~ /^\d+$/;
		}
		push @pending_writes, \%payload;
	}
	# When the person asked to confirm a spoken feeling, hold the parsed feeling
	# and ask one short yes/no question instead of writing it now. The next turn
	# answers it; the pending carries only the parsed fields and the clip's
	# prosody, never more of the raw words than the notes already keep.
	if ($confirm && @pending_writes) {
		my @names = map { ($_subs_provides->('format_name') ? &subs::format_name($_->{'feeling'}) : $_->{'feeling'}) } @pending_writes;
		my $confirm_ask = 'Record ' . join(' and ', @names) . '?';
		my $confirm_pending = {
			confirm => 1,
			context => $notes,
			ask => $confirm_ask,
			asked_at => $now,
			conversation => $conversation,
			feelings => \@pending_writes,
		};
		$confirm_pending->{'prosody'} = $extra->{'prosody'} if ref $extra->{'prosody'} eq 'HASH';
		$confirm_pending->{'prosody_source'} = $extra->{'prosody_source'}
			if defined $extra->{'prosody_source'} && !ref $extra->{'prosody_source'};
		return { ok => 0, feelings => [], ask => $confirm_ask, pending => $confirm_pending };
	}
	my @written;
	foreach my $payload ( @pending_writes ) {
		my %write = (%{$extra}, %{$payload});
		$write{'notes'} = $notes_prefix . $notes;
		$write{'source'} = $source;
		$write{'signals'} = { basis => 'words', surface => $surface };
		my $r = eval { &health_feel_write(&subs::controller_builder(), \%write) };
		next unless ref $r eq 'HASH' && $r->{'ok'};
		&_guide_feel_day_mark($conversation, $day, $payload->{'feeling'}, $now);
		push @written, $payload->{'feeling'};
	}
	my $out = { ok => @written ? 1 : 0, feelings => \@written,
		skipped => @written ? '' : (@{$feelings} ? 'already' : 'none') };
	if ($pending) {
		$out->{'consumed'} = 1;
	}
	elsif (length $ask) {
		$out->{'ask'} = $ask;
		$out->{'pending'} = {
			context => $notes,
			ask => $ask,
			asked_at => $now,
			conversation => $conversation,
		};
	}
	return $out;
}

# One acting Guide turn's feeling, read the way the Health window reads one.
# The window's switch governs this read; the voice wrapper below deliberately
# keeps its own behaviour. Returns the shape documented on _feel_turn_read.
sub health_guide_feel_turn {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $question = _feel_text($opts->{'question'} // '', 1000);
	return { ok => 0, skipped => 'empty' } unless length $question;
	return { ok => 0, skipped => 'off' } unless &health_guide_feel_on();
	return _feel_turn_read({
		%{$opts},
		question => $question,
		source => 'guide',
		surface => ($opts->{'surface'} // 'act'),
		notes_prefix => 'said to the Guide: ',
	});
}

# One spoken turn's feeling, read by the same parser, merge and writer as the
# Guide's text turn, so a vague description spoken to a watch or the deck gets
# the same one short follow-up. The Health window's `health/guide_feel` switch is
# deliberately not read here: that switch governs the Guide window's own read,
# and a spoken feeling was recorded by this path before the switch existed. Its
# own `health/voice_feel` switch gates the automatic read (the parser follow-up
# and the rule fallback behind it) and starts on; the explicit health/feel
# command is a direct write and is never gated by it. The house padlock is
# upstream in voice_ingest, so a locked house never reaches this. The caller
# supplies the stored follow-up (keyed to the speaker, not the five-minute
# conversation) and the whole clip's prosody through `write`.
sub health_voice_feel_turn {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return { ok => 0, skipped => 'off' } unless &health_voice_feel_on();
	return _feel_turn_read({
		%{$opts},
		source => 'voice',
		surface => ($opts->{'surface'} // 'voice'),
		notes_prefix => ($opts->{'notes_prefix'} // 'said out loud: '),
		claim => 0,
		fallback_rules => 0,
		confirm => &health_voice_feel_confirm_on(),
	});
}

my $PROSODY_LOG_MAX = 240;

# Resolving a chip id reads the devices and paired_devices tables. A watch sends
# many clips from the same chip, so a resolved chip -> person is remembered for
# one minute; a miss is remembered for the same short span, so a pairing made
# after the first unknown clip still lands. The minute is deliberately short: a
# re-pairing that hands the chip to a different person is picked up within it,
# while a burst of clips from the old pairing still collapses to one lookup. The
# memo is a process cache, not a record.
our %PROSODY_PERSON_MEMO;
my $PROSODY_PERSON_TTL = 60;

# The person a device belongs to, as the Health subject names them (the
# people row's app slug). A voice frame carries a chip id, not necessarily the
# roster uuid, so resolve it against what the house already knows. Guarded: a
# turn with no chip id, an unknown device, or a test with no database simply
# has no person.
sub _prosody_log_person {
	my ($meta, $now) = @_;
	# A screened call has no chip: its clip already matched a living person by
	# name, so that direct person is trusted before any device lookup.
	my $direct = (ref $meta eq 'HASH') ? ($meta->{'person'} // '') : '';
	$direct = '' if ref $direct;
	if (length $direct) {
		my $app = eval { health_person_app($direct) } || '';
		return $app if length $app;
	}
	my $chip = (ref $meta eq 'HASH') ? ($meta->{'chip_id'} // '') : '';
	return '' unless length $chip;

	# The clock is injectable so a test can watch the memo expire without
	# waiting a minute.
	$now = time() unless defined $now;
	if (my $memo = $PROSODY_PERSON_MEMO{$chip}) {
		return $memo->{'person'} // '' if ($now - ($memo->{'at'} // 0)) < $PROSODY_PERSON_TTL;
	}
	my $remember = sub {
		my ($value) = @_;
		$value = '' if !defined $value || ref $value;
		$PROSODY_PERSON_MEMO{$chip} = { at => $now, person => $value };
		return $value;
	};

	my $app_from = sub {
		my ($person) = @_;
		return '' unless ref $person eq 'HASH';
		my $app = $person->{'app'} // '';
		return '' if ref $app;
		return length "$app" ? "$app" : '';
	};

	# 1. The common case: the chip id is the paired device's own uuid.
	my $app = $app_from->(eval { &subs::person_for_device($chip) });
	return $remember->($app) if length $app;

	# 2. A real watch chip id is a sighting inside a machine's devices row;
	#    that row's uuid (then hostname/name) may be what the roster paired.
	my @keys;
	my $scan_devices = sub {
		my ($result) = @_;
		my $rows = $result ? eval { $result->hashes } : [];
		foreach my $row ( ref $rows eq 'ARRAY' ? @{$rows} : () ) {
			next unless ref $row eq 'HASH' && defined $row->{'chip_ids'} && length $row->{'chip_ids'};
			my $chips = eval { decode_json $row->{'chip_ids'} } || [];
			next unless ref $chips eq 'ARRAY';
			next unless grep { ref $_ eq 'HASH' && (($_->{'id'} // '') eq $chip) } @{$chips};
			push @keys, grep { defined $_ && !ref $_ && length $_ } map { $row->{$_} } qw(uuid hostname name);
			last;
		}
	};
	eval {
		# Narrow the read to the rows whose chip_ids JSON names this chip. The
		# bound like matches the encoded form; the decode below still verifies
		# the id. A miss falls back to the full scan once for an older/odd shape.
		my $like = '%"id":"' . $chip . '"%';
		$scan_devices->(&subs::db_select('devices', undef, { chip_ids => { -like => $like } }));
	};
	eval { $scan_devices->(&subs::db_select('devices')) } unless @keys;
	foreach my $key ( @keys ) {
		next if $key eq $chip;
		$app = $app_from->(eval { &subs::person_for_device($key) });
		return $remember->($app) if length $app;
	}

	# 3. A paired_devices row may name the chip in its uuid, agent or name;
	#    its person_uuid then looks up the living person.
	my $person_uuid = eval {
		my $result = &subs::db_select(
			'paired_devices',
			['person_uuid'],
			{ -or => [ { uuid => $chip }, { agent => $chip }, { name => $chip } ] },
		);
		my $row = $result ? eval { $result->hash } : undef;
		(ref $row eq 'HASH') ? ($row->{'person_uuid'} // '') : '';
	} || '';
	if (length $person_uuid && !ref $person_uuid) {
		my $person = eval {
			my $result = &subs::db_select('people', undef, { uuid => $person_uuid, status => 'active' });
			$result ? $result->hash : undef;
		};
		$app = $app_from->($person);
		return $remember->($app) if length $app;
	}

	return $remember->('');
}

# Append one reading to the log and keep the newest $PROSODY_LOG_MAX. Pure:
# the caller reads the list and writes the result under the lock.
sub _prosody_log_append {
	my ($list, $p, $meta, $person, $ts) = @_;
	$meta ||= {};
	my @rows = ref $list eq 'ARRAY' ? grep { ref $_ eq 'HASH' } @{$list} : ();
	my %row = (
		ts => 0 + ($ts || 0),
		rms => 0 + ($p->{'rms'} || 0),
		peak => 0 + ($p->{'peak'} || 0),
		zcr => 0 + ($p->{'zcr'} || 0),
		seconds => 0 + ($p->{'seconds'} || 0),
		format => 0 + ($p->{'format'} || 0),
		pitch_hz => 0 + ($p->{'pitch_hz'} || 0),
		speaking_rate => 0 + ($p->{'speaking_rate'} || 0),
		voiced => 0 + ($p->{'voiced'} || 0),
	);
	$row{'chip'} = $meta->{'chip_id'} if ($meta->{'chip_id'} // '') ne '';
	$row{'person'} = $person if defined $person && !ref $person && length $person;
	push @rows, \%row;
	splice(@rows, 0, @rows - $PROSODY_LOG_MAX) if @rows > $PROSODY_LOG_MAX;
	return \@rows;
}

# Every whole-clip voice turn appends its energy here, so a mood the person
# did not put into words still leaves a trail for the anticipatory layer to
# read. Forked voice children share this setting, so the read, append, splice
# and write happen under one cross-process lock; otherwise two turns landing
# together can drop an entry.
sub health_prosody_log {
	my ($p, $meta) = @_;
	$meta ||= {};
	return 0 unless ref $p eq 'HASH' && $p->{'ok'} && defined $p->{'rms'};
	# A source the person turned off keeps its turn out of the log entirely; the
	# source defaults to the catch-all when a producer names none.
	return 0 unless $prosody_source_allowed->($meta->{'prosody_source'} // 'other');
	my $person = _prosody_log_person($meta);
	my $ts = 0 + ($meta->{'ts'} || &subs::rightNow());
	my $dir = eval { &subs::runtime_dir() };
	$dir = File::Spec->tmpdir() unless defined $dir && length $dir;
	unless (-d $dir) { eval { make_path($dir) } }
	my $lock = $dir . '/health_prosody.lock';
	my $stored = eval {
		sysopen(my $fh, $lock, O_CREAT | O_RDWR, 0600) or die "cannot open $lock: $!";
		flock($fh, LOCK_EX) or die "cannot lock $lock: $!";
		my $list = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'voice_prosody' }) } || [];
		$list = [] unless ref $list eq 'ARRAY';
		$list = _prosody_log_append($list, $p, $meta, $person, $ts);
		&subs::setting_setter({ app => 'health', setting => 'voice_prosody', value => encode_json($list) });
		close $fh;
		1;
	};
	return $stored ? 1 : 0;
}

# Whose voice a kept recording is, looked up by call id in the kept index. The
# name clip and the voicemail clip of one screened call share a call_id, but
# only the name row names the person, so a voicemail row asks here. Read-only
# and fully guarded: a missing file, a malformed line, a non-name row or no
# match reads as no person. The last matching name row wins.
sub health_call_person_from_index {
	my ($index_path, $call_id) = @_;
	return '' unless defined $index_path && !ref $index_path && length $index_path;
	return '' unless defined $call_id && !ref $call_id && length $call_id;
	my $person = eval {
		open(my $fh, '<', $index_path) or die "open: $!";
		my $found = '';
		while (my $line = <$fh>) {
			next unless length $line;
			my $row = eval { decode_json($line) };
			next unless ref $row eq 'HASH';
			next unless ($row->{'kind'} // '') eq 'name';
			next unless ($row->{'call_id'} // '') eq $call_id;
			my $who = $row->{'person'} // '';
			next if ref $who;
			next unless length $who;
			$found = $who;
		}
		close $fh;
		$found;
	};
	return '' unless defined $person && !ref $person && length $person;
	return $person;
}

# The caller's own voice, kept from a screened call. A name recording is the
# caller speaking their name, so its acoustic half is the `call` source. Only a
# living person the house knows is recorded: an unknown caller, a voicemail
# whose call never matched a name, or a clip that is not audio leaves no row.
# Conversion and analysis both live in eval so a bad clip never reaches the log.
sub health_call_prosody {
	my ($bytes, $meta) = @_;
	return 0 unless defined $bytes && !ref $bytes && length $bytes;
	$meta = {} unless ref $meta eq 'HASH';
	my $wav = eval { &subs::voice_prosody_wav($bytes) } || '';
	return 0 unless defined $wav && !ref $wav && length $wav;
	my $p = eval { &subs::voice_prosody($wav) };
	return 0 unless ref $p eq 'HASH' && $p->{'ok'};
	my $person = $meta->{'person'} // '';
	$person = '' if ref $person;
	my $living = length $person ? (eval { health_person_app($person) } || '') : '';
	return 0 unless length $living;
	return eval {
		&subs::health_prosody_log($p, {
			ts => (defined $meta->{'ts'} ? $meta->{'ts'} : &subs::rightNow()),
			person => $living,
			prosody_source => 'call',
		});
	} || 0;
}

# The turns since a moment, oldest first, capped to the newest $limit.
sub health_prosody_recent {
	my ($since, $limit) = @_;
	$since = 0 + ($since || 0);
	$limit = 0 + ($limit || 0);
	my $list = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'voice_prosody' }) } || [];
	$list = [] unless ref $list eq 'ARRAY';
	my @out = grep { ref $_ eq 'HASH' && (0 + ($_->{'ts'} || 0)) >= $since } @{$list};
	@out = @out[-$limit .. -1] if $limit > 0 && @out > $limit;
	return \@out;
}

# A plain summary for the anticipatory layer: how many turns, how loud and how
# long on average. `low` is a hint, not a claim: the recent energy against the
# same person's own baseline before the window (or the house's, when no person
# is given). The window's Mood panel asks house-wide; the Health derivation
# asks for its subject.
sub health_prosody_summary {
	my ($since, $person) = @_;
	$since = 0 + ($since || 0);
	my $who = (defined $person && !ref $person && length $person) ? "$person" : '';
	my $rows = health_prosody_recent($since);
	if (length $who) {
		# An older log row has no person; a screened caller's row names the
		# caller. When this person has no rows, fall back only to the legacy
		# unpersoned rows, never to another person's turns.
		my @mine = grep { (($_->{'person'} // '') eq $who) } @{$rows};
		if (@mine) { $rows = \@mine; }
		else {
			$rows = [ grep { !defined $_->{'person'} || !length $_->{'person'} } @{$rows} ];
		}
	}
	my $n = scalar @{$rows};
	return { n => 0, mean_rms => 0, mean_zcr => 0, seconds => 0, mean_seconds => 0,
		mean_pitch => 0, mean_speaking_rate => 0, low => 0, energy => '' } unless $n;
	my ($sum_rms, $sum_zcr, $sum_sec, $sum_pitch, $sum_rate, $n_pitch, $n_rate) = (0, 0, 0, 0, 0, 0, 0);
	foreach my $r (@{$rows}) {
		$sum_rms += 0 + ($r->{'rms'} || 0);
		$sum_zcr += 0 + ($r->{'zcr'} || 0);
		$sum_sec += 0 + ($r->{'seconds'} || 0);
		my $pitch = 0 + ($r->{'pitch_hz'} || 0);
		if ($pitch > 0) { $sum_pitch += $pitch; $n_pitch++; }
		my $rate = 0 + ($r->{'speaking_rate'} || 0);
		if ($rate > 0) { $sum_rate += $rate; $n_rate++; }
	}
	my $mean_rms = $sum_rms / $n;
	my $prior = health_prosody_recent($since - 7 * 24 * 3600 * 1000);
	if (length $who) {
		my @mine = grep { (($_->{'person'} // '') eq $who) } @{$prior};
		if (@mine) { $prior = \@mine; }
		else {
			$prior = [ grep { !defined $_->{'person'} || !length $_->{'person'} } @{$prior} ];
		}
	}
	my @before = grep { (0 + ($_->{'ts'} || 0)) < $since } @{$prior};
	my $baseline = 0;
	if (@before) {
		my $sum = 0;
		$sum += 0 + ($_->{'rms'} || 0) for @before;
		$baseline = $sum / scalar @before;
	}
	return {
		n => $n,
		mean_rms => 0 + sprintf('%.4f', $mean_rms),
		mean_zcr => 0 + sprintf('%.4f', $sum_zcr / $n),
		seconds => 0 + sprintf('%.1f', $sum_sec),
		mean_seconds => 0 + sprintf('%.3f', $sum_sec / $n),
		mean_pitch => $n_pitch ? 0 + sprintf('%.1f', $sum_pitch / $n_pitch) : 0,
		mean_speaking_rate => $n_rate ? 0 + sprintf('%.2f', $sum_rate / $n_rate) : 0,
		low => ($baseline > 0 && $mean_rms < $baseline * 0.6) ? 1 : 0,
		# Arousal: the same energy against the person's own prior week. Kept
		# apart from `low`, which is the valence hint the mirror already reads.
		energy => ($baseline > 0 && $mean_rms > $baseline * 1.25) ? 'high'
			: ($baseline > 0 && $mean_rms < $baseline * 0.75) ? 'low' : '',
	};
}

# --- is the person's week low, normal or bright? -------------------------------
# The mirror reads the person's own week, never the persona's mood. Valence comes
# from the words they logged (the feel rows); a low week also accepts the voice's
# flat hint, because energy is real even when it says nothing about valence. A
# short memo keeps a burst of Guide or voice turns from re-reading the
# appointments. Guarded: a missing table or database is neither low nor bright.

our %PERSON_READING_MEMO;
my $PERSON_READING_TTL = 60_000;
my $PERSON_READING_WINDOW_MS = 7 * 24 * 3600 * 1000;
my $PERSON_READING_LOW = 42;
my $PERSON_READING_HIGH = 58;
my $PERSON_READING_MIN_ROWS = 3;

sub _feel_mean_polarity {
	my ($rows) = @_;
	my ($sum, $n) = (0, 0);
	for my $row ( @{ ref $rows eq 'ARRAY' ? $rows : [] } ) {
		next unless ref $row eq 'HASH';
		my $p = $row->{'polarity'};
		next unless defined $p && !ref $p && "$p" =~ /^\d+(?:\.\d+)?$/;
		$sum += 0 + $p;
		$n++;
	}
	return { n => $n, mean => $n ? $sum / $n : 50 };
}

# The pure read: { low => 0/1, high => 0/1 }. A low voice hint is enough for low;
# a bright week needs the words, because a loud voice is not a happy one. Fewer
# than three rows is a moment, not a week.
sub _health_person_reading_from {
	my ($mean, $prosody_low, $energy) = @_;
	$mean = {} unless ref $mean eq 'HASH';
	my $n = $mean->{'n'} || 0;
	my $avg = defined $mean->{'mean'} ? $mean->{'mean'} : 50;
	my $low = ($prosody_low || ($n >= $PERSON_READING_MIN_ROWS && $avg < $PERSON_READING_LOW)) ? 1 : 0;
	my $high = (!$low && $n >= $PERSON_READING_MIN_ROWS && $avg > $PERSON_READING_HIGH) ? 1 : 0;
	$energy = (defined $energy && !ref $energy && ($energy eq 'high' || $energy eq 'low')) ? $energy : '';
	return { low => $low, high => $high, mean => $avg, n => $n, energy => $energy };
}

sub health_person_reading {
	my ($person, $now) = @_;
	my $who = (defined $person && !ref $person) ? "$person" : '';
	$who =~ s/[^a-z0-9_]//g;
	$now = &subs::rightNow() unless defined $now && "$now" =~ /^\d+$/;
	my $key = length $who ? $who : '*';
	my $memo = $PERSON_READING_MEMO{$key};
	return $memo->{'reading'} if $memo && $memo->{'at'} > $now - $PERSON_READING_TTL;
	my $since = $now - $PERSON_READING_WINDOW_MS;
	my $sql = "select measures from appointments where pos = 'feel' and cast(timestamp as integer) >= ?";
	my @bind = ($since);
	if (length $who) {
		$sql .= " and coalesce(data, '') like ?";
		push @bind, '%"person":"' . $who . '"%';
	}
	$sql .= " order by cast(timestamp as integer) desc limit 200";
	my $rows = eval { &subs::db_raw($sql, @bind) } || [];
	my @polarity;
	for my $row ( @$rows ) {
		next unless ref $row eq 'HASH';
		my $measures = eval { decode_json($row->{'measures'} // '') } || [];
		next unless ref $measures eq 'ARRAY' && ref $measures->[0] eq 'HASH';
		push @polarity, { polarity => $measures->[0]{'polarity'} };
	}
	my $mean = _feel_mean_polarity(\@polarity);
	my $prosody_low = 0;
	my $energy = '';
	if (length $who) {
		my $summary = eval { health_prosody_summary($since, $who) };
		if (ref $summary eq 'HASH') {
			$prosody_low = $summary->{'low'} ? 1 : 0;
			$energy = $summary->{'energy'} // '';
		}
	}
	my $reading = _health_person_reading_from($mean, $prosody_low, $energy);
	$PERSON_READING_MEMO{$key} = { at => $now, reading => $reading };
	return $reading;
}

1;
