package Manager;

# manager_health_app: the Health app's routes. The app is filed as `health`
# everywhere else (the start menu icon, the window, the media padlock), and it is
# named Health on screen; its page is /manager/wellness because /manager/health
# is the supervisor's health probe and must keep answering that.
#
# The window is fingerprint-locked exactly like Gallery, Music and Folders: the
# page renders the padlock until media_unlock_open() sees a live grant for this
# screen. The body profile, the recorded experiences, the appointment-to-zone
# map, the wardrobe and the appointment sessions are JSON in `settings` under app
# `health`, so the app never rewrites the appointments log: it only starts and
# stops the sessions a designation asks for.
use strict;
use warnings;
use utf8;
use Mojo::JSON qw(decode_json encode_json);

# The body zones, the ailments and the old-zone aliases live in Domain::Feel
# (subs::health_zone_names / health_kind_names / health_zone_alias), asked for
# at the point of use so the window and the voice writer share one list.
# The garments the outline can wear. A wardrobe article names one of these kinds;
# the body draws one garment for the kind, however many articles share it.
our @health_clothing_ids = qw(
	hat glasses scarf shirt sweater jacket gloves
	underwear bra trousers jeans shorts socks boots shoes
);
our %health_clothing_names = map { $_ => 1 } @health_clothing_ids;

# What a profile field may be called in the Me app's measurements. The first name
# that has a value wins. A key ending _cm/_in/_kg/_lb carries its own unit.
our %health_measure_alias = (
	sex        => [qw(sex gender)],
	age        => [qw(age years)],
	height_cm  => [qw(height height_cm height_in height_ft stature body_height)],
	weight_kg  => [qw(weight body_weight mass weight_kg weight_lb weight_lbs)],
	shoulders  => [qw(shoulders shoulder shoulder_width shoulders_cm shoulders_in)],
	hips       => [qw(hips hip hip_width hips_cm hips_in)],
	pant_length => [qw(pant_length pants_length inseam leg_length pant_length_cm pant_length_in)],
);

# The acoustic sources the Mood panel may keep, in the order the window shows
# them. This is the same closed list Domain::Feel gates on; t/753 pins the two.
# `none` and `always` are window-only specials and are never stored.
our @health_prosody_source_ids = qw(keyboard guide recording call other);

# The stored `health/prosody_sources` as the actual keys only, or undef when the
# setting is absent (which means every source, today's behaviour).
sub _health_prosody_sources_stored {
	# The selector is house data: read the house row, then a legacy per-device row.
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'prosody_sources', device => 'all' }) };
	$raw = eval { &subs::setting_grabber({ app => 'health', setting => 'prosody_sources' }) }
		unless defined $raw && !ref $raw && length $raw;
	return undef unless defined $raw && !ref $raw && length $raw;
	my $list = eval { decode_json $raw };
	return undef unless ref $list eq 'ARRAY';
	my %known = map { $_ => 1 } @health_prosody_source_ids;
	return [ grep { !ref $_ && $known{$_} } @{$list} ];
}

# What the window shows: absent -> every actual key (Always); a stored list is
# taken as-is, so an empty list draws None.
sub _health_prosody_sources_current {
	my $stored = _health_prosody_sources_stored();
	return defined $stored ? $stored : [ @health_prosody_source_ids ];
}

# Save normalisation: None wins, then Always, otherwise the selected actual
# keys in the canonical order (an unknown key is dropped).
sub _health_prosody_sources_normalise {
	my ($selected) = @_;
	$selected = [] unless ref $selected eq 'ARRAY';
	my %picked;
	foreach my $s ( @{$selected} ) {
		next if ref $s || !defined $s;
		$picked{"$s"} = 1;
	}
	return [] if $picked{'none'};
	return [ @health_prosody_source_ids ] if $picked{'always'};
	my %known = map { $_ => 1 } @health_prosody_source_ids;
	return [ grep { $known{$_} && $picked{$_} } @health_prosody_source_ids ];
}

# The once-a-day spoken rest hint is opt-in: off until the person turns it on.
# The switch is house data, so a tick on another machine sees it. The chosen
# machine is house data too (see _health_initiative_machines_map).
sub _health_initiative_voice_on {
	my $value = eval { &subs::setting_grabber({ app => 'health', setting => 'initiative_voice', device => 'all' }) };
	$value = eval { &subs::setting_grabber({ app => 'health', setting => 'initiative_voice' }) }
		unless defined $value && length $value;
	return (defined $value && $value eq 'on') ? 1 : 0;
}

# The automatic reads' keys, in the order the Sources group shows them. This is
# the same closed list Domain::Feel gates on; t/1352 pins the two. The group is
# saved as one `health/feel_sources` list, so the window and every reader agree.
our @health_feel_source_ids = qw(guide voice coding);

# Save normalisation: the selected keys in the canonical order, unknown keys and
# duplicates dropped. An empty selection is kept (every automatic read off).
sub _health_feel_sources_normalise {
	my ($selected) = @_;
	$selected = [] unless ref $selected eq 'ARRAY';
	my %picked;
	foreach my $key ( @{$selected} ) {
		next if !defined $key || ref $key;
		$picked{"$key"} = 1;
	}
	return [ grep { $picked{$_} } @health_feel_source_ids ];
}

# The three switches the Sources group shows. Each reader asks the same domain
# gate, so the panel and the readers cannot drift: the saved list decides when
# it exists, and an older house keeps its per-source rows.
sub _health_coding_feel_on { return &subs::health_coding_feel_on(); }
sub _health_guide_feel_on { return &subs::health_guide_feel_on(); }
sub _health_voice_feel_on { return &subs::health_voice_feel_on(); }

# The coding lane on the Mood chart: the polarity of each source=coding feeling
# in the window, oldest first, as [epoch_ms, polarity]. Read from the same feel
# rows the valence track uses, so the two agree.
sub _health_feel_coding {
	my ($since) = @_;
	$since = 0 + ($since || 0);
	my $rows = eval {
		&subs::db_query(
			"select timestamp, measures, data from appointments where pos = 'feel'"
				. " and coalesce(data, '') like ? and cast(timestamp as integer) >= ?"
				. " order by cast(timestamp as integer) asc limit 500",
			'%"source":"coding"%', $since,
		)->hashes->to_array;
	} || [];
	my @out;
	for my $row ( @$rows ) {
		next unless ref $row eq 'HASH';
		my $ts = $row->{'timestamp'};
		next unless defined $ts && "$ts" =~ /^\d+$/;
		my $measures = eval { decode_json($row->{'measures'} // '') } || [];
		next unless ref $measures eq 'ARRAY' && ref $measures->[0] eq 'HASH';
		my $polarity = $measures->[0]{'polarity'};
		next unless defined $polarity && "$polarity" =~ /^\d+(?:\.\d+)?$/;
		push @out, [ 0 + $ts, 0 + $polarity ];
	}
	return \@out;
}

# The draggable Jawn on the desktop is opt-in like the spoken hint: off until
# the person turns it on in the Guide pill. The switch is this machine's own, so a
# desktop and a phone can differ; the manager shell reads it on render and the
# toggle updates the tab it was pressed in at once. A house-wide row from before
# the split is read as the fallback until this machine writes its own.
sub _health_thejawn_companion_on {
	my $value = eval { &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion' }) };
	$value = eval { &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion', device => 'all' }) }
		unless defined $value && !ref $value && length $value;
	return (defined $value && !ref $value && $value eq 'on') ? 1 : 0;
}

# How big the desktop companion is drawn: a closed set of sizes, medium the
# default every older screen already has. Per machine like the switch itself;
# a house-wide row is the fallback for a machine that has not chosen yet.
sub _health_thejawn_companion_size {
	my $value = eval { &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion_size' }) };
	$value = eval { &subs::setting_grabber({ app => 'health', setting => 'thejawn_companion_size', device => 'all' }) }
		unless defined $value && !ref $value && length $value;
	$value = 'medium' unless defined $value && !ref $value
		&& ($value eq 'small' || $value eq 'medium' || $value eq 'large' || $value eq 'xl'
			|| $value eq 'gigantic' || $value eq 'humungous');
	return "$value";
}

# Which avatar the Guide wears: a house-wide choice from the make-believe cast.
# Jawn is the default and the hand-written rig; the others render from their
# data file. An unknown or unreadable id falls back to Jawn.
sub _health_guide_character {
	my $value = &subs::guide_character_setting('guide_character');
	return &subs::guide_character_normalize($value);
}

# The Guide's weather wardrobe is house-wide: every face and the desktop
# companion wear the same raincoat, parka or sun hat. The fallback row keeps a
# machine that wrote a local copy before the switch became house data.
sub _health_guide_weather_clothes_on {
	my $value = eval { &subs::setting_grabber({ app => 'health', setting => 'guide_weather_clothes', device => 'all' }) };
	$value = eval { &subs::setting_grabber({ app => 'health', setting => 'guide_weather_clothes' }) }
		unless defined $value && !ref $value && length $value;
	return (defined $value && !ref $value && $value eq 'on') ? 1 : 0;
}

# A pad - a chair, a table or a window - in each character's first place. The
# switch is house-wide like the weather one, so the stage says the same thing
# everywhere.
sub _health_guide_env_pad_on {
	my $value = eval { &subs::setting_grabber({ app => 'health', setting => 'guide_env_pad', device => 'all' }) };
	$value = eval { &subs::setting_grabber({ app => 'health', setting => 'guide_env_pad' }) }
		unless defined $value && !ref $value && length $value;
	return (defined $value && !ref $value && $value eq 'on') ? 1 : 0;
}

# The once-a-day hint's machine choice per person: a house-wide JSON map of
# person app -> machine name. Absent, or an empty entry, means any speaker
# machine. The save is house data, so read that row first and fall back to a
# legacy per-device one.
sub _health_initiative_machines_map {
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'initiative_voice_machines', device => 'all' }) };
	$raw = eval { &subs::setting_grabber({ app => 'health', setting => 'initiative_voice_machines' }) }
		unless defined $raw && !ref $raw && length $raw;
	return {} unless defined $raw && !ref $raw && length $raw;
	my $map = eval { decode_json $raw };
	return {} unless ref $map eq 'HASH';
	my %clean;
	foreach my $person ( keys %{$map} ) {
		next unless defined $person && $person =~ /^[a-z0-9_]{1,60}$/;
		my $machine = $map->{$person};
		next unless defined $machine && !ref $machine && length $machine;
		$clean{$person} = "$machine";
	}
	return \%clean;
}

# The machines the hint may be aimed at: this machine first, then every peer the
# house lists, by name, once each. An empty list is fine - the window still
# offers Any speaker machine.
sub _health_initiative_machines {
	my (%seen, @out);
	my $add = sub {
		my ($name) = @_;
		return unless defined $name && !ref $name;
		$name =~ s/^\s+|\s+$//g;
		return unless length $name;
		push @out, $name unless $seen{$name}++;
	};
	$add->(eval { &subs::machine_name() });
	my $nodes = eval { &subs::house_nodes_list() };
	foreach my $node ( ref $nodes eq 'ARRAY' ? @{$nodes} : () ) {
		next unless ref $node eq 'HASH';
		$add->($node->{'name'});
	}
	return \@out;
}

# ---- the Guide pill: the persona as a person -------------------------------

# The line under the portrait: the first agenda item, else the self description.
# Nothing here is required to be present; a blank persona still renders.
sub _health_persona_doing {
	my ($persona) = @_;
	if (ref $persona eq 'HASH' && ref $persona->{'agenda'} eq 'ARRAY') {
		for my $line ( @{ $persona->{'agenda'} } ) {
			next unless defined $line && !ref $line && length "$line";
			return "$line";
		}
	}
	return (ref $persona eq 'HASH' && defined $persona->{'self_description'} && !ref $persona->{'self_description'})
		? "$persona->{'self_description'}" : '';
}

# The persona's current mood name, falling back to calm when the bounded mood has
# no row or cannot be read. The portrait and the panel both use this one word.
sub _health_persona_mood {
	my $state = eval { &subs::the_jawn_mood_read() };
	my $name = eval { &subs::the_jawn_mood_name($state) };
	return (defined $name && !ref $name && length $name) ? $name : 'calm';
}

# The read-only monitor over the existing Guide ledger. No new telemetry: the
# recent turns are grouped by surface into count, successes, mean latency and the
# newest model. Absent rows answer an empty list rather than an error.
sub _health_guide_monitor {
	my $turns = eval { &subs::guide_turn_recent({ limit => 200 }) };
	$turns = [] unless ref $turns eq 'ARRAY';
	my (%surface, $total, $total_rated, $total_liked);
	$total = 0;
	$total_rated = 0;
	$total_liked = 0;
	for my $row ( @{$turns} ) {
		next unless ref $row eq 'HASH';
		my $name = (defined $row->{'surface'} && !ref $row->{'surface'} && length $row->{'surface'}) ? "$row->{'surface'}" : 'guide';
		my $s = $surface{$name} ||= { surface => $name, turns => 0, ok => 0, rated => 0, liked => 0, latency => 0, latency_n => 0, model => '' };
		$s->{'turns'}++;
		$total++;
		my $verdict = $row->{'verdict'};
		# The person's own thumbs, counted apart from landed: rated is every
		# turn somebody judged, liked is the good ones among them.
		if (defined $verdict && !ref $verdict && ($verdict eq '0' || $verdict eq '1')) {
			$s->{'rated'}++;
			$total_rated++;
			if ($verdict eq '1') { $s->{'liked'}++; $total_liked++; }
		}
		my $outcome = $row->{'outcome'};
		$s->{'ok'}++ if (defined $verdict && $verdict eq '1')
			|| (defined $outcome && ($outcome eq 'confirmed' || $outcome eq 'verified'));
		my $lat = $row->{'latency_ms'};
		if (defined $lat && !ref $lat && $lat =~ /^\d+(?:\.\d+)?$/) {
			$s->{'latency'} += $lat + 0;
			$s->{'latency_n'}++;
		}
		my $model = $row->{'model'};
		$s->{'model'} = "$model" if defined $model && !ref $model && length $model;
	}
	my @rows = map {
		my $s = $surface{$_};
		{
			surface => $s->{'surface'},
			turns => $s->{'turns'},
			ok => $s->{'ok'},
			rated => $s->{'rated'},
			liked => $s->{'liked'},
			latency_ms => $s->{'latency_n'} ? int($s->{'latency'} / $s->{'latency_n'}) : undef,
			model => $s->{'model'},
		}
	} sort keys %surface;
	return { turns => $total, rated => $total_rated, liked => $total_liked, surfaces => \@rows };
}

# Whether this machine can make a voice profile at all, and why not when it
# cannot. The embedder is a separate binary and its model is a download, so a
# bare house answers honestly instead of offering a button that cannot work.
sub _health_voice_ready {
	my $bin = eval { &subs::voice_speaker_bin() } || '';
	my $model = eval { &subs::voice_speaker_model() } || '';
	return (0, 'A voice profile needs the speaker recorder, which is not staged on this machine.')
		unless length $bin && -x $bin;
	return (0, 'A voice profile needs a speaker model, which is not installed on this machine.')
		unless length $model && -s $model;
	return (1, '');
}

# The enrolled profiles as the pill draws them: the list without vectors, plus
# the day in words for the row. `created` rides along for the script, which
# rebuilds the same row after an enrol or a forget.
sub _health_voice_profiles {
	my $list = eval { &subs::voice_print_list() } || [];
	my @out;
	for my $row ( @{$list} ) {
		next unless ref $row eq 'HASH';
		my $when = '';
		if (($row->{'created'} || '') =~ /^\d{10,16}$/) {
			$when = eval { &subs::formatted_time($row->{'created'}) } || '';
		}
		push @out, { %{$row}, when => $when };
	}
	return \@out;
}

# The Guide pill's voice profile: whether it can be recorded here, why not when
# it cannot, who is enrolled, and whether the hint is switched on. Read-only; the
# write is action_92355.
sub _health_voice_state {
	my ($ready, $why) = _health_voice_ready();
	return {
		ready    => $ready,
		why      => $why,
		look     => (eval { &subs::voice_speaker_look_on() } ? 1 : 0),
		profiles => _health_voice_profiles(),
	};
}

# The persona, its versions, the active uuid, the mood and the doing line, with
# every read guarded: a persona failure must never take the Health page down.
sub _health_persona_state {
	my $persona = eval { &subs::the_jawn_persona({}) };
	$persona = eval { &subs::the_jawn_defaults() } unless ref $persona eq 'HASH';
	$persona = {} unless ref $persona eq 'HASH';
	my $versions = eval { &subs::the_jawn_persona_versions() };
	$versions = [] unless ref $versions eq 'ARRAY';
	my $active_uuid = '';
	for my $version ( @{$versions} ) {
		next unless ref $version eq 'HASH';
		if (($version->{'status'} // '') eq 'active') {
			$active_uuid = $version->{'uuid'} // '';
			last;
		}
	}
	return {
		persona => $persona,
		versions => $versions,
		active_uuid => $active_uuid,
		mood => _health_persona_mood(),
		doing => _health_persona_doing($persona),
	};
}

# Who is acting in the Health window: the person paired to this device (the
# browser posts its device_uuid), else the principal (the machine's own face),
# else the device label. It is both the access actor and the attribution label on
# a version; the grant check below is the boundary, not this label.
sub _health_persona_who {
	my ($c) = @_;
	my $uuid = (ref $c && eval { $c->param('device_uuid') }) || '';
	my $person = eval { &subs::person_for_device($uuid) };
	my $app = (ref $person eq 'HASH' && defined $person->{'app'} && !ref $person->{'app'}) ? "$person->{'app'}" : '';
	return $app if length $app;
	my $principal = _health_persona_principal();
	return $principal if length $principal;
	my $device = eval { &subs::device_setter() };
	return defined $device && !ref $device ? "$device" : '';
}

# The principal whose character this is: the house's own "me", not the person
# picked for feelings. A helper is a paired person who is not the "me"; an
# unpaired device is the house's own face and answers as the principal.
sub _health_persona_principal {
	my $me = eval { &subs::voice_funnel_self_app() } || '';
	$me = eval { _health_subject() } unless defined $me && !ref $me && length $me;
	return (defined $me && !ref $me) ? "$me" : '';
}

# The access decision for one persona action, with the actor and principal it
# resolved so the caller attributes the write the same way.
sub _health_persona_may {
	my ($c, $op) = @_;
	my $principal = _health_persona_principal();
	my $actor = _health_persona_who($c);
	my $may = eval { &subs::the_jawn_may($op, { principal => $principal, actor => $actor }) };
	$may = { ok => 0, error => 'the persona could not be checked' } unless ref $may eq 'HASH';
	return { %{$may}, principal => $principal, actor => $actor };
}

# The active grants for this principal, with each grantee's display name.
sub _health_persona_grants_view {
	my ($principal) = @_;
	my $list = eval { &subs::the_jawn_grants_read() };
	$list = [] unless ref $list eq 'ARRAY';
	my %name;
	for my $s ( @{ _health_subjects() } ) {
		next unless ref $s eq 'HASH';
		$name{ $s->{'app'} // '' } = $s->{'name'} // '';
	}
	my @out;
	for my $g ( @$list ) {
		next unless ref $g eq 'HASH';
		next unless ($g->{'principal'} // '') eq ($principal // '');
		next if length($g->{'revoked_at'} // '');
		my $grantee = $g->{'grantee'} // '';
		push @out, {
			uuid => $g->{'uuid'} || '',
			grantee => $grantee,
			name => $name{$grantee} || $grantee,
			role => $g->{'role'} || '',
		};
	}
	return \@out;
}

# Newline-separated form text into a bounded list of lines (charter, agenda).
sub _health_persona_lines {
	my ($raw) = @_;
	return [] unless defined $raw && !ref $raw && length $raw;
	my @lines;
	for my $line ( split /\r?\n/, $raw ) {
		$line =~ s/^\s+|\s+$//g;
		next unless length $line;
		push @lines, substr($line, 0, 400);
		last if @lines >= 30;
	}
	return \@lines;
}

# The editor's form as the field hash the domain helpers normalise.
sub _health_persona_fields {
	my ($c) = @_;
	my %axes;
	for my $axis ( qw(warmth directness humor formality verbosity initiative) ) {
		my $value = $c->param('axis_' . $axis);
		next unless defined $value && $value =~ /^\s*-?\d+(?:\.\d+)?\s*$/;
		$value += 0;
		$value = 0 if $value < 0;
		$value = 1 if $value > 1;
		$axes{$axis} = $value;
	}
	my $examples = [];
	my $given = eval { decode_json($c->param('examples') || '[]') };
	if (ref $given eq 'ARRAY') {
		for my $pair ( @{$given} ) {
			next unless ref $pair eq 'HASH';
			my $yes = _health_text($pair->{'yes'}, 400);
			my $no = _health_text($pair->{'no'}, 400);
			next unless length $yes && length $no;
			push @{$examples}, { yes => $yes, no => $no };
		}
	}
	return {
		name => _health_text($c->param('name'), 120),
		self_description => _health_text($c->param('self_description'), 1000),
		temperament => _health_text($c->param('temperament'), 2000),
		axes => \%axes,
		examples => $examples,
		charter => _health_persona_lines($c->param('charter')),
		agenda => _health_persona_lines($c->param('agenda')),
	};
}

# The reply a character swap sends back: the rendered rig plus the speaking
# persona (name, part and self line) the client writes into the hidden greeting
# spans. Shuffle's slot turning uses the same reply, so the bubble's "Ask ..."
# and the associate's greeting follow the character on the glass, not the one
# the page was rendered with. `minutes` rides along only for a cadence change.
sub _health_guide_character_reply {
	my ($c, $value, $minutes) = @_;
	my $style = &subs::guide_character_style();
	my $partial = &subs::guide_character_partial($value, $style);
	my $data = &subs::guide_character_data($value, $style);
	my $html = $c->render_to_string(
		template => $partial,
		($data && $partial eq 'persona/character') ? (character => $data) : ()
	);
	my $speaking = eval { &subs::the_jawn_speaking_persona({ character => $value }) } || {};
	my $name = (ref $speaking eq 'HASH' && defined $speaking->{'name'} && !ref $speaking->{'name'}) ? $speaking->{'name'} : &subs::guide_character_name($value);
	my $role = (ref $speaking eq 'HASH' && defined $speaking->{'role'} && !ref $speaking->{'role'}) ? $speaking->{'role'} : '';
	my $self = (ref $speaking eq 'HASH' && defined $speaking->{'self_description'} && !ref $speaking->{'self_description'}) ? $speaking->{'self_description'} : '';
	my $agenda = (ref $speaking eq 'HASH' && ref $speaking->{'agenda'} eq 'ARRAY') ? $speaking->{'agenda'} : [];
	my %reply = (
		ok => 1, value => $value, id => &subs::_guide_character_resolved($value),
		style => $style, art_style => &subs::guide_character_style_effective($value, $style),
		html => $html, name => $name, role => $role,
		self_description => $self, agenda => $agenda
	);
	$reply{'minutes'} = $minutes if defined $minutes;
	return \%reply;
}

# The app host reply: the house choice (which the desktop companion keeps), the
# character in charge of the app in front, and the rendered rig and speaking
# persona for it. `source` says which one won, so the client knows whether an
# app swap or the house choice put the face on the glass.
sub _health_guide_app_host_reply {
	my ($c, $app) = @_;
	my $enabled = &subs::guide_app_hosts_enabled() ? 1 : 0;
	my $asked = (defined $app && !ref $app) ? "$app" : '';
	$asked =~ s/^\s+|\s+$//g;
	my $normalized = &subs::guide_app_host_normalize_app($asked);
	my $app_id = length $normalized ? $normalized : $asked;
	my $host = '';
	if ($enabled && length $app_id) {
		$host = &subs::guide_app_host_for($app_id);
	}
	$host = '' unless defined $host && !ref $host && length $host;
	my $house = &subs::guide_character_normalize(&subs::guide_character_setting('guide_character'));
	my $house_character = &subs::_guide_character_resolved($house);
	my $value = length($host) ? $host : $house;
	my $character = length($host) ? $host : $house_character;
	my $reply = _health_guide_character_reply($c, $value);
	$reply->{'enabled'} = $enabled;
	$reply->{'app'} = $app_id;
	$reply->{'host'} = $host;
	$reply->{'character'} = $character;
	$reply->{'value'} = $value;
	$reply->{'house'} = $house;
	$reply->{'house_character'} = $house_character;
	$reply->{'source'} = length($host) ? 'app' : 'house';
	$reply->{'minutes'} = &subs::guide_character_shuffle_minutes();
	return $reply;
}

# GET /manager/wellness
sub action_92311 {
	my $c = shift;
	# A read-only rig render for live character swaps (Shuffle's slot
	# turning, transition effects): the cast art is code, not a private
	# record, so this needs no unlock. `shuffle` resolves server-side to
	# this slot's character, exactly as the page render below resolves it.
	if (defined $c->param('render_character')) {
		my $value = &subs::guide_character_normalize($c->param('render_character'));
		$c->render(json => _health_guide_character_reply($c, $value));
		return;
	}
	# The character in front for an app: the desktop companion asks on every
	# window change. An empty app means the desktop, so the house choice answers.
	# It is cast data, not a private record, so it needs no unlock, like the rig
	# render above.
	if (defined $c->param('app_host')) {
		$c->render(json => _health_guide_app_host_reply($c, $c->param('app_host')));
		return;
	}
	my $permissive = media_unlock_open($c, 'health') ? 1 : 0;
	my $unlock = $permissive ? ($c->param('unlock') || '') : '';
	# Private records need the window's own fingerprint lock AND the separate
	# private grant: a private place, no lockdown, and a live reveal. The hard
	# rule is that a private row is never returned while this is false.
	my $private_open = ($permissive && &subs::private_reachable_now() && &subs::private_revealed()) ? 1 : 0;
	my $zones = $permissive ? _health_appointment_zones() : {};
	my $wardrobe = $permissive ? _health_wardrobe() : { articles => [], worn => [] };
	# The mood chart reads the voice-prosody log over the last week. It is a
	# reading, not a diagnosis: the words say what, the voice says how loud.
	my $mood_since = &subs::rightNow() - 7 * 24 * 60 * 60 * 1000;
	my $subject = $permissive ? _health_subject() : '';
	my $initiative_machines = $permissive ? _health_initiative_machines() : [];
	my $initiative_map = $permissive ? _health_initiative_machines_map() : {};
	my $initiative_machine = ($permissive && length $subject) ? ($initiative_map->{$subject} || '') : '';
	# The Guide pill's person, its version list, mood and doing line. Every read is
	# guarded inside the helper, so a persona failure never breaks the page.
	my $persona_state = $permissive
		? _health_persona_state()
		: { persona => {}, versions => [], active_uuid => '', mood => 'calm', doing => '' };
	my $guide_monitor = $permissive ? _health_guide_monitor() : { turns => 0, surfaces => [] };
	# The Guide pill's voice profile: whether this machine can record one, who is
	# enrolled and whether the hint is on. Locked, the section draws nothing.
	my $voice_state = $permissive
		? _health_voice_state()
		: { ready => 0, why => '', look => 1, profiles => [] };
	# The avatar chosen in Health -> Guide -> Guide character. Jawn keeps the
	# hand-written face partial; the make-believe cast renders from its data
	# file. One rendered markup goes to both Guide faces.
	my $guide_character = $permissive ? _health_guide_character() : 'jawn';
	my $guide_character_style = &subs::guide_character_style();
	my $guide_partial = &subs::guide_character_partial($guide_character, $guide_character_style);
	my $guide_data = &subs::guide_character_data($guide_character, $guide_character_style);
	my $guide_face_html = $c->render_to_string(
		template => $guide_partial,
		($guide_data && $guide_partial eq 'persona/character') ? (character => $guide_data) : ()
	);
	my $guide_speaking = eval { &subs::the_jawn_speaking_persona({ character => $guide_character }) } || {};
	my $health_logic = $permissive
		? &subs::health_logic_derive({ since => $mood_since, now => &subs::rightNow() })
		: { ok => 0, error => 'locked' };
	my @health_experiences = $permissive ? @{ _health_experiences() } : ();
	my $checkin = $permissive ? _health_checkin_questions($health_logic, \@health_experiences) : [];
	my $content = $c->render_to_string(
		template => 'apps/health',
		locked => ($permissive ? 0 : 1),
		unlock => $unlock,
		profile => _health_profile(),
		experiences => ($permissive ? \@health_experiences : []),
		private_open => $private_open,
		subjects => ($permissive ? _health_subjects() : []),
		subject => $subject,
		appointments => ($permissive ? _health_appointments($private_open, $zones) : []),
		appointment_zones => $zones,
		clothing => ($permissive ? _health_worn_kinds($wardrobe) : []),
		wardrobe => $wardrobe,
		prosody => ($permissive ? &subs::health_prosody_recent($mood_since) : []),
		prosody_summary => ($permissive ? &subs::health_prosody_summary($mood_since) : {}),
		# The Mood panel's source selector and the once-a-day spoken hint switch.
		prosody_sources => ($permissive ? _health_prosody_sources_current() : [ @health_prosody_source_ids ]),
		initiative_voice => ($permissive ? _health_initiative_voice_on() : 1),
		coding_feel => ($permissive ? _health_coding_feel_on() : 0),
		guide_feel => ($permissive ? _health_guide_feel_on() : 0),
		voice_feel => ($permissive ? _health_voice_feel_on() : 1),
		feel_coding => ($permissive ? _health_feel_coding($mood_since) : []),
		health_vocabulary => ($permissive ? &subs::health_emotions() : []),
		health_zone_symptoms => ($permissive ? _health_zone_symptoms() : { zones => {}, parts => {} }),
		health_checkin => $checkin,
		feeling_actions => ($permissive ? &subs::health_feeling_action_map() : {}),
		thejawn_companion => ($permissive ? _health_thejawn_companion_on() : 0),
		thejawn_companion_size => ($permissive ? _health_thejawn_companion_size() : 'medium'),
		guide_character => $guide_character,
		guide_weather_clothes => ($permissive ? _health_guide_weather_clothes_on() : 0),
		guide_env_pad => ($permissive ? _health_guide_env_pad_on() : 0),
		guide_characters => &subs::guide_characters_list(),
		guide_character_style => $guide_character_style,
		guide_character_styles => &subs::guide_character_styles_list(),
		guide_shuffle_minutes => &subs::guide_character_shuffle_minutes_list(),
		guide_shuffle_minutes_value => &subs::guide_character_shuffle_minutes(),
		guide_face_html => $guide_face_html,
		guide_speaking_name => (ref $guide_speaking eq 'HASH' && defined $guide_speaking->{'name'} && !ref $guide_speaking->{'name'}) ? $guide_speaking->{'name'} : undef,
		guide_character_role => (ref $guide_speaking eq 'HASH' && defined $guide_speaking->{'role'} && !ref $guide_speaking->{'role'}) ? $guide_speaking->{'role'} : '',
		initiative_budget => ($permissive ? &subs::health_initiative_budget(&subs::rightNow()) : { daily => 1, until => 0, accepts => 0, dismissals => 0, active => 0 }),
		initiative_machines => $initiative_machines,
		initiative_machine => $initiative_machine,
		dictate_mic => ($permissive ? &subs::health_dictate_mic() : 'auto'),
		health_logic => $health_logic,
		persona => $persona_state->{'persona'},
		persona_versions => $persona_state->{'versions'},
		persona_active_uuid => $persona_state->{'active_uuid'},
		persona_mood => $persona_state->{'mood'},
		persona_doing => $persona_state->{'doing'},
		persona_grants => ($permissive ? _health_persona_grants_view(_health_persona_principal()) : []),
		persona_principal => _health_persona_principal(),
		guide_monitor => $guide_monitor,
		voice_ready => $voice_state->{'ready'},
		voice_why => $voice_state->{'why'},
		voice_look => $voice_state->{'look'},
		voice_profiles => $voice_state->{'profiles'},
		now => &subs::rightNow(),
	);
	my $contents = &window_maker({
		user_agent => $c->param('user_agent'),
		app => 'health',
		title => &subs::ui('Health'),
		contents => $content,
	}, $c->param('timestamp'));
	$c->render(text => $contents);
}

# GET /manager/wellness/persona
# The Guide pill's read: the resolved persona, every stored version, the active
# uuid, the mood, the doing line and the Guide monitor. Read-only.
sub action_92335 {
	my $c = shift;
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	my $state = _health_persona_state();
	$c->render(json => {
		ok => 1,
		state => $state,
		monitor => _health_guide_monitor(),
	});
}

# POST /manager/wellness/persona/save
# Save the editor's fields as a new draft version. The name is required; the
# domain helper normalises and bounds the rest.
sub action_92339 {
	my $c = shift;
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	my $fields = _health_persona_fields($c);
	my $may = _health_persona_may($c, 'draft');
	unless ($may->{'ok'}) {
		$c->render(json => { ok => 0, error => $may->{'error'} });
		return;
	}
	my $result = eval { &subs::the_jawn_persona_save_draft($fields, $may->{'actor'}) };
	$result = { ok => 0, error => 'the draft could not be saved' } unless ref $result eq 'HASH';
	$c->render(json => { %{$result}, state => _health_persona_state() });
}

# POST /manager/wellness/persona/preview
# Compose the persona block for each surface from an unsaved draft. No provider
# call: the preview is the exact text the prompt would receive.
sub action_92343 {
	my $c = shift;
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	my $may = _health_persona_may($c, 'draft');
	unless ($may->{'ok'}) {
		$c->render(json => { ok => 0, error => $may->{'error'} });
		return;
	}
	my $fields = _health_persona_fields($c);
	my $surfaces = eval { &subs::the_jawn_persona_preview($fields) };
	$surfaces = {} unless ref $surfaces eq 'HASH';
	$c->render(json => { ok => 1, surfaces => $surfaces });
}

# POST /manager/wellness/persona/promote
# Make a stored version active: the previous active row is retired, this one is
# activated, and its agenda reaches __president/the_jawn_agenda.
sub action_92347 {
	my $c = shift;
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	my $may = _health_persona_may($c, 'promote');
	unless ($may->{'ok'}) {
		$c->render(json => { ok => 0, error => $may->{'error'} });
		return;
	}
	my $uuid = $c->param('uuid') || '';
	my $result = eval { &subs::the_jawn_persona_promote($uuid, $may->{'actor'}) };
	$result = { ok => 0, error => 'the version could not be promoted' } unless ref $result eq 'HASH';
	$c->render(json => { %{$result}, state => _health_persona_state() });
}

# POST /manager/wellness/persona/revert
# Activate an earlier version (the named one, or the newest retired). Same swap.
sub action_92351 {
	my $c = shift;
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	my $may = _health_persona_may($c, 'promote');
	unless ($may->{'ok'}) {
		$c->render(json => { ok => 0, error => $may->{'error'} });
		return;
	}
	my $uuid = $c->param('uuid') || '';
	my $result = eval { &subs::the_jawn_persona_revert($uuid, $may->{'actor'}) };
	$result = { ok => 0, error => 'no version could be reverted to' } unless ref $result eq 'HASH';
	$c->render(json => { %{$result}, state => _health_persona_state() });
}

# POST /manager/wellness/voice
# The Guide pill's voice profile. `enroll` takes the recorded clip as the body,
# turns it into one mono WAV and one embedding in the off-request child (the
# model load must not hold this worker), and writes one sealed profile for the
# chosen person with the microphone's label. `forget` removes one profile, which
# is the way back out of a biometric template. `look` is the switch that stops
# naming anybody without throwing the profile away. Enrolling is the opt-in, and
# the clip is never kept; docs/voice-speaker.md.
sub action_92355 {
	my $c = shift;
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	my $op = $c->param('op') || '';
	if ($op eq 'look') {
		my $value = ($c->param('value') || '') eq 'off' ? 'off' : 'on';
		&subs::setting_setter({ app => 'voice', setting => 'speaker_id', value => $value });
		$c->render(json => { ok => 1, value => $value, look => ($value eq 'on' ? 1 : 0) });
		return;
	}
	if ($op eq 'forget') {
		my $uuid = $c->param('uuid') || '';
		unless ($uuid =~ /^[A-Za-z0-9_-]{1,80}$/) {
			$c->render(json => { ok => 0, error => 'no such voice profile' });
			return;
		}
		my $gone = eval { &subs::voice_print_delete({ uuid => $uuid }) };
		$gone = { ok => 0, error => 'the profile could not be removed' } unless ref $gone eq 'HASH';
		$c->render(json => { %{$gone}, profiles => _health_voice_profiles() });
		return;
	}
	if ($op ne 'enroll') {
		$c->render(json => { ok => 0, error => 'bad op' });
		return;
	}
	my $person = _health_person_app($c->param('person') || '');
	my $person_row = length $person
		? eval { (&subs::db_select('people', undef, { app => $person, status => 'active' }))->hash }
		: undef;
	unless (ref $person_row eq 'HASH') {
		$c->render(json => { ok => 0, error => 'no such person' });
		return;
	}
	# The alternate spelling and the legacy "me" are the same person: enrol the
	# profile under the canonical row so a voice match names one identity.
	$person_row = eval { &subs::self_person_for_session($person_row) }
		if ref $person_row eq 'HASH';
	my ($ready, $why) = _health_voice_ready();
	unless ($ready) {
		$c->render(json => { ok => 0, missing => 1, error => $why });
		return;
	}
	my $mic = _health_text($c->param('mic'), 40);
	my $raw = $c->req->body;
	$raw = $raw->slurp if ref $raw;
	unless (defined $raw && length $raw) {
		$c->render(json => { ok => 0, error => 'no-audio' });
		return;
	}
	my $bin = &subs::voice_speaker_bin();
	my $model = &subs::voice_speaker_model();
	&subs::render_in_subprocess($c, sub {
		my $wav = &subs::voice_clip_wav_file($raw);
		return $wav unless $wav->{'ok'};
		my $embedded = eval { &subs::voice_speaker_embed($wav->{'path'}, { bin => $bin, model => $model }) };
		# The clip lived only long enough to be measured.
		unlink $wav->{'path'};
		return $embedded if ref $embedded eq 'HASH';
		return { ok => 0, error => 'the speaker embedder could not be run' };
	}, sub {
		my ($c, $r) = @_;
		$r = { ok => 0, error => 'the recording could not be measured' } unless ref $r eq 'HASH';
		unless ($r->{'ok'} && ref $r->{'embedding'} eq 'ARRAY') {
			$c->render(json => {
				ok => 0,
				missing => ($r->{'missing'} ? 1 : 0),
				error => $r->{'error'} || 'the recording could not be measured',
			});
			return;
		}
		# The profile is written here, in the parent, because it needs the house's
		# key and a database handle the child must not hold.
		my $saved = eval {
			&subs::voice_print_enroll({
				embedding   => $r->{'embedding'},
				person_uuid => $person_row->{'uuid'},
				model       => $model,
				mic         => $mic,
				source      => 'health',
			});
		};
		$saved = { ok => 0, error => 'the profile could not be saved' } unless ref $saved eq 'HASH';
		$c->render(json => {
			%{$saved},
			profiles => _health_voice_profiles(),
		});
	});
}

# POST /manager/wellness/experiences
# Replace the whole list. The Designate tab hands back every experience it wants
# kept, rather than a delta, so a failed render cannot leave a half-saved set.
# Two things follow the list: an entry whose uuid is `start_uuid` starts a Self
# session now, and an entry that vanished stops the session it owned. That is
# what makes a feeling a running part of the day and lets Now remove one.
sub action_92315 {
	my $c = shift;
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	my $raw = $c->param('experiences') || '[]';
	my $list = eval { decode_json $raw } || [];
	$list = [] unless ref $list eq 'ARRAY';
	my $start_uuid = $c->param('start_uuid') || '';
	$start_uuid = '' unless $start_uuid =~ /^[A-Za-z0-9_-]{1,80}$/;
	my $old = _health_experiences();
	my %old = map { ($_->{'uuid'} || '') => $_ } grep { length($_->{'uuid'} || '') } @{$old};
	my @clean;
	foreach my $e ( @{$list} ) {
		next unless ref $e eq 'HASH';
		my $zone = $e->{'zone'} // '';
		my $kind = $e->{'kind'} // '';
		my $symptom = lc(_health_text($e->{'symptom'} // '', 40));
		$symptom =~ s/[^a-z0-9_]+/_/g;
		$symptom = '' unless subs::health_symptom_meta($symptom);
		if (!$kind && $symptom) {
			my $meta = subs::health_symptom_meta($symptom) || {};
			$kind = $meta->{'kind'} // '';
		}
		$zone = subs::health_zone_alias()->{$zone} if exists subs::health_zone_alias()->{$zone};
		next unless subs::health_zone_names()->{$zone} && subs::health_kind_names()->{$kind};
		my $sev = $e->{'severity'};
		$sev = 0.6 unless (defined $sev && $sev =~ /^[0-9]+(?:\.[0-9]+)?$/);
		$sev = 1 if $sev > 1;
		$sev = 0.1 if $sev < 0.1;
		my $ts = $e->{'ts'} // &subs::rightNow();
		$ts = &subs::rightNow() unless (defined $ts && $ts =~ /^[0-9]{10,16}$/);
		my $uuid = $e->{'uuid'} // '';
		$uuid = &subs::random_string_creator(18) unless $uuid =~ /^[A-Za-z0-9_-]{1,80}$/;
		# A close-up names the finer part (a finger, a knuckle) beside its body
		# zone. It is only a label: the zone is what the record and the sessions
		# use, so an unknown or damaged part is simply not kept.
		my $part = $e->{'part'} // '';
		$part = '' unless (!ref $part && $part =~ /^[A-Za-z0-9_]{1,40}$/);
		my %extra;
		$extra{'symptom'} = $symptom if $symptom;
		# A descriptor outside the shelf keeps the person's own short words; it
		# is text beside the closed symptom id, never a replacement for it.
		my $custom = _health_text($e->{'custom'} // '', 80);
		$custom =~ s/[\x00-\x1f\x7f]+/ /g;
		$custom =~ s/^\s+|\s+$//g;
		$extra{'custom'} = $custom if length $custom;
		foreach my $field (qw(pattern onset trend evidence certainty care treatment_response)) {
			my $value = lc(_health_text($e->{$field} // '', 30));
			next unless length $value;
			my $check = subs->can('health_symptom_' . $field . '_ok');
			my $ok = $check ? eval { $check->($value) } : 0;
			$extra{$field} = $value if $ok;
		}
		foreach my $field (qw(surface extent severity_word treatment)) {
			my $value = _health_text($e->{$field} // '', $field eq 'treatment' ? 120 : 60);
			$extra{$field} = $value if length $value;
		}
		my $feel_slug = lc(_health_text($e->{'feeling'} // '', 80));
		$feel_slug =~ s/[^a-z0-9]+/_/g;
		$feel_slug =~ s/^_+|_+$//g;
		$extra{'feeling'} = substr($feel_slug, 0, 60) if length $feel_slug;
		my $appt_uuid = $e->{'appt_uuid'} // '';
		$appt_uuid = '' unless $appt_uuid =~ /^[A-Za-z0-9_-]{1,90}$/;
		# The stored entry keeps its session when the client did not echo it.
		if (!length $appt_uuid && ref $old{$uuid} eq 'HASH') {
			my $was = $old{$uuid}->{'appt_uuid'} // '';
			$appt_uuid = $was if $was =~ /^[A-Za-z0-9_-]{1,90}$/;
		}
		if (!length $appt_uuid && length $start_uuid && $start_uuid eq $uuid) {
			my $label = length $custom ? $custom
				: ($symptom && subs::health_symptom_meta($symptom)
					? subs::health_symptom_meta($symptom)->{'label'}
					: &subs::format_name($kind));
			my $place = $part ? &subs::format_name($part) . ' - ' . &subs::format_name($zone)
				: &subs::format_name($zone);
			my @bits = ($label . ' - ' . $place);
			push @bits, $extra{'pattern'} if $extra{'pattern'};
			push @bits, $extra{'onset'} if $extra{'onset'};
			push @bits, $extra{'trend'} if $extra{'trend'};
			my $appt = eval {
				&appointment_writer($c, {
					app => 'health',
					type => 'start',
					timestamp => &subs::rightNow(),
					notes => join(', ', @bits),
					data => encode_json({
						source => 'self_experience',
						kind => $kind,
						zone => $zone,
						(%extra),
					}),
				});
			};
			$appt_uuid = $appt->{'uuid'} if ref $appt eq 'HASH' && ($appt->{'uuid'} || '') =~ /^[A-Za-z0-9_-]{1,90}$/;
		}
		push @clean, {
			zone => $zone, kind => $kind, severity => 0 + $sev, ts => 0 + $ts,
			uuid => $uuid,
			($part ? (part => $part) : ()),
			($appt_uuid ? (appt_uuid => $appt_uuid) : ()),
			(%extra),
		};
	}
	# A custom phrase used three times joins the shelf. Only a genuinely new row
	# counts; the whole-list save is not a second use. The note keeps its own
	# record, and the promoted id is applied to every matching row, old and new,
	# so the Datalog recurrence can see the phrase too.
	eval { require JawnOS::Domain::HealthSymptom; 1 }
		unless defined &subs::health_symptom_custom_note;
	my @promoted;
	for my $e ( @clean ) {
		next unless length($e->{'custom'} // '') && !length($e->{'symptom'} // '');
		next if ref $old{ $e->{'uuid'} // '' } eq 'HASH';
		my $r = eval {
			&subs::health_symptom_custom_note({
				custom => $e->{'custom'}, kind => $e->{'kind'},
				zone => $e->{'zone'}, part => $e->{'part'}, now => $e->{'ts'},
			});
		};
		next unless ref $r eq 'HASH' && $r->{'ok'} && length($r->{'id'} // '');
		next unless $r->{'promoted'} || $r->{'changed'};
		push @promoted, { id => $r->{'id'}, label => $r->{'label'}, kind => $r->{'kind'} };
	}
	for my $e ( @clean ) {
		next unless length($e->{'custom'} // '') && !length($e->{'symptom'} // '');
		my $id = eval { &subs::health_symptom_promoted_id($e->{'custom'}) } || '';
		$e->{'symptom'} = $id if length $id;
	}

	# An experience the person took away takes its session with it.
	my %keep = map { $_->{'uuid'} => 1 } @clean;
	foreach my $uuid ( keys %old ) {
		next if $keep{$uuid};
		my $appt_uuid = $old{$uuid}->{'appt_uuid'} // '';
		next unless $appt_uuid =~ /^[A-Za-z0-9_-]{1,90}$/;
		eval {
			&appointment_writer($c, {
				app => 'health',
				type => 'stop',
				uuid => $appt_uuid,
				timestamp => &subs::rightNow(),
			});
		};
	}
	&subs::setting_setter({ app => 'health', setting => 'experiences', value => encode_json(\@clean) });
	$c->render(json => {
		ok => 1, experiences => \@clean,
		(@promoted ? (promoted => \@promoted) : ()),
	});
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
		my @clean = grep { defined $_ && $health_clothing_names{$_} } @{$list};
		&subs::setting_setter({ app => 'health', setting => 'clothing', value => encode_json(\@clean) });
		$c->render(json => { ok => 1, clothing => \@clean });
		return;
	}
	if ($kind eq 'profile') {
		my $saved = _health_parse_profile({
			sex => $c->param('sex'),
			age => $c->param('age'),
			height => $c->param('height'),
			weight => $c->param('weight'),
			shoulders => $c->param('shoulders'),
			hips => $c->param('hips'),
			pant_length => $c->param('pant_length'),
			height_cm => $c->param('height_cm'),
			weight_kg => $c->param('weight_kg'),
			shoulders_cm => $c->param('shoulders_cm'),
			hips_cm => $c->param('hips_cm'),
			pant_length_cm => $c->param('pant_length_cm'),
			units => {
				height => $c->param('height_unit'),
				weight => $c->param('weight_unit'),
				length => $c->param('length_unit'),
			},
		});
		&subs::setting_setter({ app => 'health', setting => 'body', value => encode_json($saved) });
		$c->render(json => { ok => 1, profile => _health_profile() });
		return;
	}
	if ($kind eq 'zone') {
		my $uuid = $c->param('uuid') || '';
		my $zone = $c->param('zone') || '';
		unless ($uuid =~ /^[A-Za-z0-9_-]{1,80}$/) {
			$c->render(json => { ok => 0, error => 'bad appointment' });
			return;
		}
		my $row = _health_appointment_row($uuid);
		unless (ref $row eq 'HASH') {
			$c->render(json => { ok => 0, error => 'no such appointment' });
			return;
		}
		$zone = '' unless subs::health_zone_names()->{$zone};
		my $map = _health_appointment_zones();
		if (length $zone) { $map->{$uuid} = $zone; }
		else { delete $map->{$uuid}; }
		&subs::setting_setter({ app => 'health', setting => 'appointment_zones', value => encode_json($map) });
		$c->render(json => { ok => 1, zones => $map });
		return;
	}
	$c->render(json => { ok => 0, error => 'bad kind' });
}

# POST /manager/wellness/wardrobe
# One garment article at a time. A wear starts a Self session and counts one
# wear on the article; taking it off stops that session. The count and the first
# and last dates are the garment's lifespan.
sub action_92323 {
	my $c = shift;
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	my $op = $c->param('op') || '';
	my $wardrobe = _health_wardrobe();
	if ($op eq 'add') {
		my $name = _health_text($c->param('name'), 80);
		unless (length $name) {
			$c->render(json => { ok => 0, error => 'a garment needs a name' });
			return;
		}
		my $kind = $c->param('kind') || 'shirt';
		$kind = 'shirt' unless $health_clothing_names{$kind};
		my $article = {
			id => &subs::random_string_creator(18),
			name => $name,
			kind => $kind,
			acquired => _health_text($c->param('acquired'), 20),
			cost => _health_cost($c->param('cost')),
			wears => 0,
			first => 0,
			last => 0,
			active => 0,
		};
		push @{$wardrobe->{'articles'}}, $article;
		$wardrobe = _health_save_wardrobe($wardrobe);
		$c->render(json => { ok => 1, wardrobe => $wardrobe, article => $article });
		return;
	}
	my $id = $c->param('id') || '';
	my ($article) = grep { ($_->{'id'} // '') eq $id } @{$wardrobe->{'articles'}};
	unless (ref $article eq 'HASH') {
		$c->render(json => { ok => 0, error => 'no such garment' });
		return;
	}
	if ($op eq 'update') {
		my $name = _health_text($c->param('name'), 80);
		$article->{'name'} = $name if length $name;
		my $kind = $c->param('kind') || '';
		$article->{'kind'} = $kind if $health_clothing_names{$kind};
		$article->{'acquired'} = _health_text($c->param('acquired'), 20) if defined $c->param('acquired');
		$article->{'cost'} = _health_cost($c->param('cost')) if defined $c->param('cost');
	} elsif ($op eq 'remove') {
		if ($article->{'active'}) { _health_stop_session($c, $article->{'appt_uuid'}, 'health'); }
		$wardrobe->{'articles'} = [ grep { ($_->{'id'} // '') ne $id } @{$wardrobe->{'articles'}} ];
	} elsif ($op eq 'wear') {
		unless ($article->{'active'}) {
			my $now = &subs::rightNow();
			$article->{'active'} = 1;
			$article->{'wears'} = 0 + ($article->{'wears'} || 0) + 1;
			$article->{'first'} = $now unless $article->{'first'};
			$article->{'last'} = $now;
			my $appt = eval {
				&appointment_writer($c, {
					app => 'health',
					type => 'start',
					timestamp => $now,
					notes => $article->{'name'},
					data => encode_json({
						source => 'self_wardrobe',
						garment => $article->{'id'},
						name => $article->{'name'},
						kind => $article->{'kind'},
					}),
				});
			};
			$article->{'appt_uuid'} = $appt->{'uuid'} if ref $appt eq 'HASH' && ($appt->{'uuid'} || '') =~ /^[A-Za-z0-9_-]{1,90}$/;
		}
	} elsif ($op eq 'unwear') {
		if ($article->{'active'}) { _health_stop_session($c, $article->{'appt_uuid'}, 'health'); }
		$article->{'active'} = 0;
		$article->{'appt_uuid'} = '';
	} else {
		$c->render(json => { ok => 0, error => 'bad op' });
		return;
	}
	$wardrobe = _health_save_wardrobe($wardrobe);
	$c->render(json => { ok => 1, wardrobe => $wardrobe });
}

# GET /manager/wellness/search?q=...
# Type-ahead over the house's appointments, in every app. Private rows are only
# returned while the private grant is open. Nothing here writes.
sub action_92327 {
	my $c = shift;
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	my $q = _health_text($c->param('q'), 80);
	my $private_open = (&subs::private_reachable_now() && &subs::private_revealed()) ? 1 : 0;
	my $zones = _health_appointment_zones();
	my @out;
	if (length $q) {
		my $like = '%' . $q . '%';
		$like =~ s/([\\%_])/\\$1/g;
		my $rows = eval {
			&subs::db_raw(
				"select * from appointments where coalesce(type, '') <> 'measure' and (coalesce(data, '') like ? escape '\\' or coalesce(notes, '') like ? escape '\\' or coalesce(start_notes, '') like ? escape '\\' or coalesce(type, '') like ? escape '\\' or app like ? escape '\\') order by cast(timestamp as integer) desc limit 160",
				$like, $like, $like, $like, $like
			);
		} || [];
		my $now = int(&subs::rightNow() / 1000) * 1000;
		my (@up, @past);
		foreach my $row ( @{$rows} ) {
			next unless ref $row eq 'HASH';
			my $is_private = &subs::appointment_private_now($row) ? 1 : 0;
			next if ($is_private && !$private_open);
			my $safe = _health_safe_appointment($row, $zones);
			next unless $safe;
			if (($safe->{'timestamp'} || 0) >= $now) { push @up, $safe; }
			else { push @past, $safe; }
			last if scalar(@up) + scalar(@past) >= 60;
		}
		@up = sort { ($a->{'timestamp'} || 0) <=> ($b->{'timestamp'} || 0) } @up;
		@past = sort { ($b->{'timestamp'} || 0) <=> ($a->{'timestamp'} || 0) } @past;
		@out = (@up, @past);
		splice(@out, 25) if scalar @out > 25;
	}
	$c->render(json => { ok => 1, results => \@out, private_open => $private_open });
}

# POST /manager/wellness
# The base path the Guide and the companion write to. Every op is handled by the
# wellness dispatcher below; this row keeps the path the client already uses
# without a second copy of the branches.
sub action_92312 {
	my $c = shift;
	return action_92331($c);
}

# POST /manager/wellness/appointments
# Create one when the search found nothing, place one on a body part (and start
# the app's session), or take it off again (and stop that session).
sub action_92331 {
	my $c = shift;
	my $op = $c->param('op') || '';
	# The app host is house configuration the Guide changes by voice, not a
	# private Health record: the voice path calls the same domain writer with no
	# padlock, so the panel's write must not need one either. Both ops are
	# handled before the media gate below.
	if ($op eq 'app_host') {
		my $app = $c->param('app') // '';
		my $value = $c->param('value') // '';
		$value = '' unless defined $value && !ref $value;
		$value = &subs::guide_active_character({ app => $app }) unless length $value;
		my $saved = &subs::guide_app_host_assign({
			app => $app, character => $value, by => 'manager',
		});
		$saved = {} unless ref $saved eq 'HASH';
		unless ($saved->{'ok'}) {
			$c->render(json => {
				ok => 0,
				error => $saved->{'error'} || 'the app host could not be saved',
			});
			return;
		}
		my $reply = _health_guide_app_host_reply($c, $saved->{'app'});
		$reply->{'assigned'} = 1;
		$c->render(json => $reply);
		return;
	}
	# The switch that lets the face follow the app in front. On by default.
	if ($op eq 'app_hosts') {
		my $enabled = &subs::guide_app_host_set_enabled($c->param('value'));
		$c->render(json => {
			ok => 1, enabled => $enabled,
			value => $enabled ? 'on' : 'off',
		});
		return;
	}
	unless (media_unlock_open($c, 'health')) {
		$c->render(json => { ok => 0, error => 'locked' });
		return;
	}
	# The Mood panel's two switches. Both are settings, not appointments, so
	# they are handled before the appointment branches below.
	if ($op eq 'prosody_sources') {
		my $given = eval { decode_json($c->param('sources') || '[]') } || [];
		my $list = _health_prosody_sources_normalise($given);
		&subs::setting_setter({ app => 'health', setting => 'prosody_sources', value => encode_json($list), device => 'all' });
		$c->render(json => { ok => 1, sources => $list });
		return;
	}
	# The automatic feeling reads are one Sources group: one list, one write. It
	# replaces the three per-source rows for every reader; an older page that
	# still posts one of those ops writes its legacy row, which the new list
	# deliberately outranks once it exists.
	if ($op eq 'feel_sources') {
		my $given = eval { decode_json($c->param('sources') || '[]') } || [];
		my $list = _health_feel_sources_normalise($given);
		&subs::setting_setter({ app => 'health', setting => 'feel_sources', value => encode_json($list), device => 'all' });
		$c->render(json => { ok => 1, sources => $list });
		return;
	}
	if ($op eq 'initiative_voice') {
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'initiative_voice', value => $value, device => 'all' });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	# The coding agent's reading is opt-in like the spoken hint.
	if ($op eq 'coding_feel') {
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'coding_feel', value => $value, device => 'all' });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	# The Guide conversation's reading is on until the person turns it off.
	if ($op eq 'guide_feel') {
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'guide_feel', value => $value, device => 'all' });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	# The spoken turn's automatic read is on until the person turns it off; the
	# explicit health/feel command is a direct write and is not affected.
	if ($op eq 'voice_feel') {
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'voice_feel', value => $value, device => 'all' });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	# The Guide pill's desktop companion switch: same shape, this device's row.
	if ($op eq 'thejawn_companion') {
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'thejawn_companion', value => $value });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	# How big he is drawn on the desktop: a closed size set, medium default.
	if ($op eq 'thejawn_companion_size') {
		my $value = $c->param('value') || 'medium';
		$value = 'medium' unless $value eq 'small' || $value eq 'medium' || $value eq 'large' || $value eq 'xl'
			|| $value eq 'gigantic' || $value eq 'humungous';
		&subs::setting_setter({ app => 'health', setting => 'thejawn_companion_size', value => $value });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	# The Guide's clothes can follow the house's weather. House-wide, so the
	# companion and every Health face wear the same garment; persona_face.js
	# asks /manager/weather/guide for it once the switch is on.
	if ($op eq 'guide_weather_clothes') {
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'guide_weather_clothes', value => $value, device => 'all' });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	# A pad in each character's first place. House-wide; the stage draws it for
	# the first environment only, so it stays that character's own spot.
	if ($op eq 'guide_env_pad') {
		my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
		&subs::setting_setter({ app => 'health', setting => 'guide_env_pad', value => $value, device => 'all' });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	# Which avatar the Guide wears. House-wide: every face and the desktop
	# companion change together. The reply carries the rendered rig so this tab
	# can swap it without a reload.
	if ($op eq 'guide_character') {
		my $value = &subs::guide_character_normalize($c->param('value'));
		&subs::setting_setter({ app => 'health', setting => 'guide_character', value => $value, device => 'all' });
		$c->render(json => _health_guide_character_reply($c, $value));
		return;
	}
	# Which painted look the Guide wears: Cartoon (the storybook paintings) or
	# Semi-realistic. House-wide like the character choice; the reply re-renders
	# the same character in the chosen style for a no-reload swap, and a
	# character whose semi-realistic painting is not ready yet keeps its cartoon
	# art (art_style says which was really drawn).
	if ($op eq 'guide_character_style') {
		my $style = &subs::guide_character_style_normalize($c->param('value'));
		&subs::setting_setter({ app => 'health', setting => 'guide_character_style', value => $style, device => 'all' });
		my $value = _health_guide_character();
		$c->render(json => _health_guide_character_reply($c, $value));
		return;
	}
	# How often Shuffle changes character. House-wide like the choice itself;
	# the reply re-renders the current (possibly new-slot) character so this
	# tab can swap a face whose slot the new cadence has already moved.
	if ($op eq 'guide_character_shuffle_minutes') {
		my $minutes = &subs::guide_character_shuffle_minutes_normalize($c->param('value'));
		&subs::setting_setter({ app => 'health', setting => 'guide_character_shuffle_minutes', value => $minutes, device => 'all' });
		my $value = _health_guide_character();
		$c->render(json => _health_guide_character_reply($c, $value, $minutes));
		return;
	}
	# The learned budget: "More like this" raises the daily cap, "Less often"
	# lowers it, and the house-wide row it writes is read by the speaking tick.
	if ($op eq 'initiative_ack') {
		my $res = &subs::health_initiative_ack($c->param('value') || '', &subs::rightNow());
		$c->render(json => $res);
		return;
	}
	# The helper and guardian grants. Only the principal, or a guardian already
	# granted, may add or revoke one; the check runs before anything is written.
	if ($op eq 'persona_grant_add' || $op eq 'persona_grant_revoke') {
		my $may = _health_persona_may($c, 'grant');
		unless ($may->{'ok'}) {
			$c->render(json => { ok => 0, error => $may->{'error'} });
			return;
		}
		my $res;
		if ($op eq 'persona_grant_add') {
			my $grantee = _health_person_app(&subs::unformat_name($c->param('grantee') || ''));
			$res = length $grantee
				? &subs::the_jawn_grant_add({ principal => $may->{'principal'}, grantee => $grantee, role => $c->param('role'), by => $may->{'actor'} })
				: { ok => 0, error => 'no such person' };
		} else {
			$res = &subs::the_jawn_grant_revoke($c->param('uuid') || '', $may->{'actor'});
		}
		$res = { ok => 0, error => 'the grant could not be saved' } unless ref $res eq 'HASH';
		$c->render(json => { %{$res}, grants => _health_persona_grants_view($may->{'principal'}) });
		return;
	}
	if ($op eq 'initiative_voice_machine') {
		my $person = _health_person_app(&subs::unformat_name($c->param('person') || ''));
		$person = _health_subject() unless length $person;
		unless (length $person) {
			$c->render(json => { ok => 0, error => 'no such person' });
			return;
		}
		my $machine = $c->param('machine') || '';
		$machine = '' unless defined $machine && !ref $machine && length $machine;
		my %offered = map { $_ => 1 } @{ _health_initiative_machines() };
		$machine = '' unless length $machine && $offered{$machine};
		my $map = _health_initiative_machines_map();
		if (length $machine) { $map->{$person} = $machine; }
		else { delete $map->{$person}; }
		&subs::setting_setter({ app => 'health', setting => 'initiative_voice_machines', value => encode_json($map), device => 'all' });
		$c->render(json => { ok => 1, person => $person, machine => $machine, machines => $map });
		return;
	}
	if ($op eq 'dictate_mic') {
		my $value = &subs::health_dictate_mic($c->param('value') || '');
		&subs::setting_setter({ app => 'health', setting => 'dictate_mic', value => $value, device => 'all' });
		$c->render(json => { ok => 1, value => $value });
		return;
	}
	my $private_open = (&subs::private_reachable_now() && &subs::private_revealed()) ? 1 : 0;
	my $zones = _health_appointment_zones();
	my $sessions = _health_appointment_sessions();

	# One answer to a check-in question ("still there", "a little better",
	# "gone", "it is back"). It refreshes or clears the record it asks about
	# rather than adding a second glow, and still leaves a feeling row.
	if ($op eq 'checkin') {
		my $r = _health_checkin_answer($c, $c->param('id'), $c->param('answer'),
			$c->param('person'), $c->param('source'));
		$c->render(json => $r);
		return;
	}
	# A self-report of a feeling. A voice or Guide turn posts `feeling` without an
	# op, so infer it: the person's words become a pos=feel appointment and, when a
	# body kind and zone are named, a body-map experience too.
	$op = 'feel' if !length $op && length($c->param('feeling') // '');
	if ($op eq 'feel') {
		my $text = _health_text($c->param('feeling'), 500);
		# A follow-up answer arrives with the earlier description in `context`.
		# The words the person actually said are the two together, with the answer
		# not repeated when it is already part of the earlier description.
		my $context = _health_text($c->param('context'), 500);
		my $notes = _health_feel_merge($context, $text);
		# A description that says an ailment has eased is the end of a record,
		# not a new feeling. The deterministic read runs before the model, and
		# even when a Guide turn supplied a kind: "my eczema is a lot better"
		# must not become a second, fresh ailment. An explicit trend of worse or
		# same is not a resolution.
		my $trend = lc(_health_text($c->param('trend') // '', 30));
		# A new feeling app is a new condition, and a health condition is not
		# shown on the clothesline, the start menu and every other app unless the
		# person says so. Ask once, before writing; the answer sets the app's
		# visibility. An app with a record already keeps the choice it has.
		my $privacy = lc(_health_text($c->param('privacy') // '', 20));
		$privacy = '' unless $privacy =~ /^(?:private|public)$/;
		if ($trend !~ /^(?:worse|same)$/) {
			my $resolved = _health_feel_resolve($c, $notes, $c->param('person'), $c->param('source'), {
				symptom => $c->param('symptom'), kind => $c->param('kind'),
				zone => $c->param('zone'), trend => $trend,
			});
			if (ref $resolved eq 'HASH' && $resolved->{'ok'}) {
				$c->render(json => $resolved);
				return;
			}
		}
		# A free description ("tired and a bit anxious", or a Guide turn that
		# happens to carry a kind) is split into the observations it names. A
		# short single feeling with structure is written as it was posted; a
		# follow-up is always read with the model, because the answer only means
		# something against the earlier words.
		if (length $context || $text =~ /\s/ || length($text) > 24) {
			my $split = length $context
				? _health_feel_parse($text, $context)
				: _health_feel_parse($text);
			my $clean = ref $split eq 'HASH' ? ($split->{'feelings'} || [])
				: (ref $split eq 'ARRAY' ? $split : []);
			my $ask = ref $split eq 'HASH' ? _health_text($split->{'ask'} // '', 160) : '';
			if (ref $clean eq 'ARRAY' && @{$clean}) {
				my @new_apps = _health_new_feel_apps($clean);
				if (!length $privacy && @new_apps) {
					$c->render(json => {
						ok => 0, ask => &subs::ui('Should this stay private?'),
						privacy => 1, context => $notes,
					});
					return;
				}
				my @written;
				foreach my $f ( @{$clean} ) {
					my $r = _health_feel_write($c, {
						%{$f},
						person => $c->param('person'),
						source => ($c->param('source') || 'self'),
						notes => $notes,
					});
					push @written, $r->{'appointment'} if $r->{'ok'} && ref $r->{'appointment'} eq 'HASH';
				}
				_health_feel_set_privacy($_, $privacy) for $privacy ? @new_apps : ();
				if (@written) {
					$c->render(json => {
						ok => 1, feelings => \@written,
						(length $ask ? (ask => $ask, context => $notes) : ()),
					});
					return;
				}
			}
			# Nothing clear yet: ask one short question and write nothing. The
			# combined words go back as the context for the answer.
			if (length $ask) {
				$c->render(json => { ok => 0, ask => $ask, context => $notes });
				return;
			}
		}
		my $direct_app = _health_feel_app_name($text);
		my $direct_new = ($direct_app && !_health_feel_app_exists($direct_app)) ? 1 : 0;
		if ($direct_new && !length $privacy) {
			$c->render(json => {
				ok => 0, ask => &subs::ui('Should this stay private?'),
				privacy => 1, context => $notes,
			});
			return;
		}
		my $r = _health_feel_write($c, {
			feeling => $text, person => $c->param('person'),
			subtype => $c->param('subtype'), intensity => $c->param('intensity'),
			polarity => $c->param('polarity'), source => $c->param('source'),
			notes => (length $context ? $notes : $c->param('notes')), kind => $c->param('kind'),
			zone => $c->param('zone'), symptom => $c->param('symptom'),
			custom => $c->param('custom'),
			zone_raw => $c->param('zone_raw'), part => $c->param('part'),
			surface => $c->param('surface'), extent => $c->param('extent'),
			severity_word => $c->param('severity_word'), pattern => $c->param('pattern'),
			onset => $c->param('onset'), trend => $trend,
			evidence => $c->param('evidence'), certainty => $c->param('certainty'),
			care => $c->param('care'), treatment => $c->param('treatment'),
			treatment_response => $c->param('treatment_response'),
		});
		_health_feel_set_privacy($direct_app, $privacy) if $direct_new && length $privacy;
		$c->render(json => $r);
		return;
	}
	# Remember whose feelings this window is recording. An empty value clears the
	# choice, so the window falls back to the house's own "me" next time.
	if ($op eq 'subject') {
		my $person = &subs::unformat_name($c->param('person') || '');
		$person = '' unless _health_person_app($person);
		&subs::setting_setter({ app => 'health', setting => 'subject', value => $person });
		$c->render(json => { ok => 1, subject => $person });
		return;
	}

	if ($op eq 'create') {
		my $title = _health_text($c->param('title'), 120);
		unless (length $title) {
			$c->render(json => { ok => 0, error => 'an appointment needs a name' });
			return;
		}
		# A new appointment filed under Self keeps the record in the app that
		# asked for it; an existing app is honoured when it was named.
		my $app = $c->param('app') || 'health';
		$app = 'health' unless $app =~ /^[a-z0-9_]{1,60}$/ && $gb::known_appts->{$app};
		my $ts = $c->param('timestamp') || &subs::rightNow();
		$ts = &subs::rightNow() unless $ts =~ /^[0-9]{10,16}$/;
		my $appt = eval {
			&appointment_writer($c, {
				app => $app,
				type => 'note',
				timestamp => $ts,
				notes => $title,
				data => encode_json({ title => $title, source => 'self_designate' }),
			});
		};
		unless (ref $appt eq 'HASH' && ($appt->{'uuid'} || '') =~ /^[A-Za-z0-9_-]{1,90}$/) {
			$c->render(json => { ok => 0, error => 'the appointment could not be written' });
			return;
		}
		$c->render(json => {
			ok => 1,
			appointment => {
				uuid => $appt->{'uuid'},
				app => $app,
				title => $title,
				timestamp => 0 + $ts,
				private => 0,
			},
		});
		return;
	}

	my $uuid = $c->param('uuid') || '';
	unless ($uuid =~ /^[A-Za-z0-9_-]{1,80}$/) {
		$c->render(json => { ok => 0, error => 'bad appointment' });
		return;
	}
	my $row = _health_appointment_row($uuid);
	unless (ref $row eq 'HASH') {
		$c->render(json => { ok => 0, error => 'no such appointment' });
		return;
	}
	if (&subs::appointment_private_now($row) && !$private_open) {
		$c->render(json => { ok => 0, error => 'private' });
		return;
	}

	if ($op eq 'place') {
		my $zone = $c->param('zone') || '';
		$zone = '' unless subs::health_zone_names()->{$zone};
		if (length $zone) { $zones->{$uuid} = $zone; }
		else { delete $zones->{$uuid}; }
		&subs::setting_setter({ app => 'health', setting => 'appointment_zones', value => encode_json($zones) });
		if (length $zone && !($sessions->{$uuid} || '')) {
			my $safe = _health_safe_appointment($row, $zones);
			my $app = ($safe->{'app'} || '') =~ /^[a-z0-9_]{1,60}$/ ? $safe->{'app'} : 'health';
			my $appt = eval {
				&appointment_writer($c, {
					app => $app,
					type => 'start',
					timestamp => &subs::rightNow(),
					notes => $safe->{'title'} // '',
					data => encode_json({
						source => 'self_designate',
						appointment => $uuid,
						title => $safe->{'title'} // '',
					}),
				});
			};
			if (ref $appt eq 'HASH' && ($appt->{'uuid'} || '') =~ /^[A-Za-z0-9_-]{1,90}$/) {
				$sessions->{$uuid} = { app => $app, uuid => $appt->{'uuid'}, timestamp => &subs::rightNow() };
			}
		}
		if (!length $zone) {
			_health_stop_placement($c, $sessions, $uuid);
		}
		&subs::setting_setter({ app => 'health', setting => 'appointment_sessions', value => encode_json($sessions) });
		$c->render(json => { ok => 1, zones => $zones, sessions => $sessions });
		return;
	}
	if ($op eq 'unplace') {
		_health_stop_placement($c, $sessions, $uuid);
		delete $zones->{$uuid};
		&subs::setting_setter({ app => 'health', setting => 'appointment_zones', value => encode_json($zones) });
		&subs::setting_setter({ app => 'health', setting => 'appointment_sessions', value => encode_json($sessions) });
		$c->render(json => { ok => 1, zones => $zones, sessions => $sessions });
		return;
	}
	$c->render(json => { ok => 0, error => 'bad op' });
}

# ---- body profile ----------------------------------------------------------

# The body the outline is drawn from. A field the person set by hand wins; an
# empty field falls back to the Me app's own measurement; a measurement that is
# missing too falls back to a neutral adult, so the window always draws.
sub _health_profile {
	my $measurements = _health_measurements();
	my $base = _health_measurement_profile($measurements);
	my $stored = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'body' }) } || {};
	my $saved = _health_parse_profile($stored);
	my %values = map { $_ => $base->{$_} } qw(sex age height_cm weight_kg shoulders_cm hips_cm pant_length_cm);
	my %sources = %{ $base->{'sources'} || {} };
	my %units = %{ $base->{'units'} || {} };
	foreach my $field ( keys %{ $saved->{'values'} || {} } ) {
		$values{$field} = $saved->{'values'}->{$field};
		$sources{$field} = 'manual';
	}
	foreach my $family ( keys %{ $saved->{'units'} || {} } ) {
		$units{$family} = $saved->{'units'}->{$family} if length $saved->{'units'}->{$family};
	}
	my $profile = _health_finish_profile(\%values, \%units, \%sources);
	$profile->{'measurement_app'} = $measurements->{'app'} || '';
	$profile->{'measurement_name'} = $measurements->{'name'} || '';
	$profile->{'measurement_unit'} = $measurements->{'unit'} || '';
	return $profile;
}

# One source of truth for a body. Used by the profile test and by _health_profile.
sub _health_clean_profile {
	my ($body) = @_;
	my $saved = _health_parse_profile($body);
	my %values = %{ $saved->{'values'} || {} };
	my $profile = _health_finish_profile(\%values, $saved->{'units'} || {}, { map { $_ => 'manual' } keys %values });
	return {
		sex => $profile->{'sex'},
		age => $profile->{'age'},
		height_cm => $profile->{'height_cm'},
		weight_kg => $profile->{'weight_kg'},
		shoulders_cm => $profile->{'shoulders_cm'},
		hips_cm => $profile->{'hips_cm'},
		pant_length_cm => $profile->{'pant_length_cm'},
	};
}

# Read one submitted body. Only fields that were actually provided come back, so
# an empty form field falls through to the measurement instead of overwriting it.
sub _health_parse_profile {
	my ($body) = @_;
	$body = {} unless ref $body eq 'HASH';
	my %values;
	my %units;
	my $given_units = (ref $body->{'units'} eq 'HASH') ? $body->{'units'} : {};
	my $unit_pref = sub {
		my $family = shift;
		my $u = $given_units->{$family} || '';
		return ($u =~ /^(?:imperial|metric)$/) ? $u : '';
	};

	if (defined $body->{'sex'} && !ref $body->{'sex'} && length $body->{'sex'}) {
		my $sex = lc $body->{'sex'};
		$sex = 'male' if $sex =~ /^(?:m|man|male|boy)$/;
		$sex = 'female' if $sex =~ /^(?:f|woman|female|girl)$/;
		$sex = 'neutral' if $sex eq 'nonbinary' || $sex eq 'nb';
		$values{'sex'} = $sex if $sex =~ /^(?:male|female|neutral)$/;
	}
	if (defined $body->{'age'} && !ref $body->{'age'}) {
		my $age = _health_number($body->{'age'});
		$values{'age'} = int($age) if defined $age && $age >= 1 && $age <= 120;
	}

	my %dimension = (
		height_cm => ['height', 'height'],
		weight_kg => ['weight', 'weight'],
		shoulders_cm => ['shoulders', 'length'],
		hips_cm => ['hips', 'length'],
		pant_length_cm => ['pant_length', 'length'],
	);
	foreach my $field ( keys %dimension ) {
		my ($param, $kind) = @{ $dimension{$field} };
		# A canonical value is already in its native unit and is read directly.
		if (defined $body->{$field} && !ref $body->{$field} && length $body->{$field}) {
			my $v = _health_number($body->{$field});
			if (defined $v) {
				$values{$field} = $v;
				my $family = $kind eq 'weight' ? 'weight' : ($kind eq 'height' ? 'height' : 'length');
				$units{$family} = $given_units->{$family} if ($given_units->{$family} || '') =~ /^(?:imperial|metric)$/;
				next;
			}
		}
		my $text = $body->{$param};
		next if ref $text || !defined $text || !length $text;
		my ($value, $family) = _health_dimension($text, $kind, $unit_pref->($kind eq 'weight' ? 'weight' : ($kind eq 'height' ? 'height' : 'length')));
		next unless defined $value;
		$values{$field} = $value;
		$units{$kind eq 'weight' ? 'weight' : ($kind eq 'height' ? 'height' : 'length')} = $family;
	}
	return { values => \%values, units => \%units };
}

# Fill the missing fields with a neutral adult and add the display strings. The
# ranges are the same ones the outline can draw without turning into a cartoon.
sub _health_finish_profile {
	my ($values, $units, $sources) = @_;
	$values ||= {};
	$units ||= {};
	$sources ||= {};
	my $sex = $values->{'sex'} // 'neutral';
	$sex = 'neutral' unless $sex =~ /^(?:male|female|neutral)$/;
	my $age = _health_clamp_number($values->{'age'}, 1, 120, 40);
	my $height = _health_clamp_number($values->{'height_cm'}, 60, 250, 175);
	my $weight = _health_clamp_number($values->{'weight_kg'}, 20, 400, 75);
	my $shoulders = _health_clamp_number($values->{'shoulders_cm'}, 20, 90, _health_shoulder_default($height, $sex));
	my $hips = _health_clamp_number($values->{'hips_cm'}, 40, 200, _health_hip_default($height, $sex));
	my $pant = _health_clamp_number($values->{'pant_length_cm'}, 40, 140, _health_pant_default($height));
	my %unit = (
		height => (($units->{'height'} || '') eq 'metric' ? 'metric' : 'imperial'),
		weight => (($units->{'weight'} || '') eq 'metric' ? 'metric' : 'imperial'),
		length => (($units->{'length'} || '') eq 'metric' ? 'metric' : 'imperial'),
	);
	return {
		sex => $sex,
		age => 0 + $age,
		height_cm => 0 + $height,
		weight_kg => 0 + $weight,
		shoulders_cm => 0 + $shoulders,
		hips_cm => 0 + $hips,
		pant_length_cm => 0 + $pant,
		units => \%unit,
		display => {
			height => _health_format_dimension($height, 'height', $unit{'height'}),
			weight => _health_format_dimension($weight, 'weight', $unit{'weight'}),
			shoulders => _health_format_dimension($shoulders, 'length', $unit{'length'}),
			hips => _health_format_dimension($hips, 'length', $unit{'length'}),
			pant_length => _health_format_dimension($pant, 'length', $unit{'length'}),
		},
		sources => $sources,
	};
}

# The Me app's measurements, flattened to name => value. The definition is a
# hash carrying a value and sometimes a unit; an older row may be a bare value.
sub _health_measurements {
	my $app = eval { &subs::voice_funnel_self_app() } || '';
	return { app => '', name => '', unit => '', measures => {} } unless length $app;
	my $raw = eval { &subs::setting_grabber({ app => $app, setting => 'app_measures' }) } || '';
	my $decoded = eval { decode_json $raw } || {};
	$decoded = {} unless ref $decoded eq 'HASH';
	my %measures;
	foreach my $key ( keys %{$decoded} ) {
		my $entry = $decoded->{$key};
		if (ref $entry eq 'HASH') {
			$measures{$key} = $entry->{'value'} if defined $entry->{'value'};
			$measures{$key . '_unit'} = $entry->{'unit'} if defined $entry->{'unit'} && length $entry->{'unit'};
			$measures{$key . '_type'} = $entry->{'type'} if defined $entry->{'type'};
		}
		else {
			$measures{$key} = $entry;
		}
	}
	my $birthday = '';
	foreach my $key ( qw(birthday birth_date date_of_birth born) ) {
		my $v = eval { &subs::setting_grabber({ app => $app, setting => $key }) } || '';
		if (length $v) { $birthday = $v; last; }
	}
	return {
		app => $app,
		name => &subs::format_name($app),
		unit => (eval { &subs::setting_grabber({ app => $app, setting => 'unit' }) } || ''),
		measures => \%measures,
		birthday => $birthday,
	};
}

# Turn the Me measurements into a complete profile plus where each field came
# from. The unit the person already uses for weight decides the display family.
sub _health_measurement_profile {
	my ($m) = @_;
	$m ||= {};
	my $measures = (ref $m->{'measures'} eq 'HASH') ? $m->{'measures'} : {};
	my %values;
	my %sources;
	my $unit_text = lc($m->{'unit'} || '');
	my $unit_pref = ($unit_text =~ /^(?:lb|lbs|pound|pounds|oz)$/) ? 'imperial' : '';
	if (!$unit_pref) {
		my $w = _health_measure_value($measures, @{ $health_measure_alias{'weight_kg'} });
		$unit_pref = 'imperial' if defined $w && $w > 100;
	}
	$unit_pref ||= 'metric';
	my %units = (height => $unit_pref, weight => $unit_pref, length => $unit_pref);

	my $sex = _health_measure_value($measures, @{ $health_measure_alias{'sex'} });
	if (defined $sex && !ref $sex && length $sex) {
		my $s = lc $sex;
		$s = 'male' if $s =~ /^(?:m|man|male|boy)$/;
		$s = 'female' if $s =~ /^(?:f|woman|female|girl)$/;
		$s = 'neutral' if $s eq 'nonbinary' || $s eq 'nb';
		if ($s =~ /^(?:male|female|neutral)$/) { $values{'sex'} = $s; $sources{'sex'} = 'measurement'; }
	}
	my $age = _health_measure_value($measures, @{ $health_measure_alias{'age'} });
	if (defined $age && !ref $age) {
		my $n = _health_number($age);
		if (defined $n && $n >= 1 && $n <= 120) { $values{'age'} = int($n); $sources{'age'} = 'measurement'; }
	}
	if (!exists $values{'age'} && length($m->{'birthday'} || '')) {
		my $years = _health_age_from_birthday($m->{'birthday'});
		if (defined $years) { $values{'age'} = $years; $sources{'age'} = 'measurement'; }
	}

	my %dims = (
		height_cm => ['height', 'height', 'height_cm'],
		weight_kg => ['weight', 'weight', 'weight_kg'],
		shoulders_cm => ['shoulders', 'length', 'shoulders'],
		hips_cm => ['hips', 'length', 'hips'],
		pant_length_cm => ['pant_length', 'length', 'pant_length'],
	);
	foreach my $field ( keys %dims ) {
		my ($kind, $family, $alias) = @{ $dims{$field} };
		my $key = '';
		my $value;
		foreach my $candidate ( @{ $health_measure_alias{$alias} } ) {
			next unless defined $measures->{$candidate} && !ref $measures->{$candidate} && length $measures->{$candidate};
			$key = $candidate;
			$value = $measures->{$candidate};
			last;
		}
		next unless defined $value;
		# The key names its unit when the definition did not carry one.
		my $unit = $measures->{$key . '_unit'} || '';
		if (!length $unit) {
			$unit = 'cm' if $key =~ /_cm$/;
			$unit = 'in' if $key =~ /_in$/;
			$unit = 'ft' if $key =~ /_ft$/;
			$unit = 'kg' if $key =~ /_kg$/;
			$unit = 'lb' if $key =~ /_lb(?:s)?$/;
		}
		my ($parsed, $used) = _health_dimension($value . (length($unit) ? ' ' . $unit : ''), $kind, $unit_pref);
		next unless defined $parsed;
		$values{$field} = $parsed;
		$sources{$field} = 'measurement';
		$units{$family} = $used if defined $used;
	}
	my $profile = _health_finish_profile(\%values, \%units, \%sources);
	foreach my $field ( keys %dims ) {
		next if $sources{$field};
		$profile->{'sources'}->{$field} = 'derived';
	}
	return $profile;
}

sub _health_measure_value {
	my ($measures, @keys) = @_;
	foreach my $key ( @keys ) {
		next if $key =~ /_(?:unit|type)$/;
		return $measures->{$key} if defined $measures->{$key};
	}
	return undef;
}

sub _health_shoulder_default {
	my ($height, $sex) = @_;
	my $ratio = ($sex eq 'male') ? 0.245 : ($sex eq 'female' ? 0.225 : 0.235);
	return $height * $ratio;
}

sub _health_hip_default {
	my ($height, $sex) = @_;
	my $ratio = ($sex eq 'female') ? 0.205 : 0.19;
	# The field is the tailor's hip measurement (a circumference), while the
	# outline needs a width: the drawing divides anything over 70 cm by pi. A
	# default written as a width read as an implausibly small 13 inches.
	return $height * $ratio * 3.14159265358979;
}

sub _health_pant_default {
	my ($height) = @_;
	return $height * 0.45;
}

sub _health_age_from_birthday {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	my ($y, $mo, $d);
	if ($text =~ /^(\d{4})-(\d{1,2})-(\d{1,2})/) { ($y, $mo, $d) = ($1, $2, $3); }
	elsif ($text =~ /^(\d{1,2})[\/.](\d{1,2})[\/.](\d{4})/) { ($mo, $d, $y) = ($1, $2, $3); }
	elsif ($text =~ /^\d{12,16}$/) {
		my $ms = $text + 0;
		$ms *= 1000 if $ms < 1_000_000_000_000;
		my @t = localtime($ms / 1000);
		($y, $mo, $d) = ($t[5] + 1900, $t[4] + 1, $t[3]);
	}
	return undef unless defined $y && $y > 1900 && $y <= 2200 && $mo >= 1 && $mo <= 12 && $d >= 1 && $d <= 31;
	my @now = localtime();
	my $age = $now[5] + 1900 - $y;
	$age-- if (($now[4] + 1) < $mo || (($now[4] + 1) == $mo && $now[3] < $d));
	return ($age >= 1 && $age <= 120) ? $age : undef;
}

# Read a person's measurement in whatever units they wrote it: cm, m, inches,
# feet and inches, kg, pounds, stone. A bare number follows the person's own
# unit family, with a height of 4-8 treated as feet and one over 100 as cm.
sub _health_dimension {
	my ($text, $kind, $pref) = @_;
	$kind = 'length' unless $kind =~ /^(?:height|weight|length)$/;
	$pref = 'metric' unless $pref =~ /^(?:imperial|metric)$/;
	return (undef, undef) unless defined $text && !ref $text;
	my $s = lc $text;
	$s =~ s/\x{2032}/'/g;
	$s =~ s/\x{2033}/"/g;
	$s =~ s/,/./g if $kind ne 'height' || $s =~ /^\s*\d+,\d+\s*(?:m|cm)\b/;
	$s =~ s/^\s+|\s+$//g;
	return (undef, undef) unless length $s;

	if ($kind eq 'weight') {
		if ($s =~ /([0-9]+(?:\.[0-9]+)?)\s*(?:kg|kilos?|kilograms?)\b/) {
			return (_health_round($1, 1), 'metric');
		}
		if ($s =~ /([0-9]+(?:\.[0-9]+)?)\s*(?:lbs?|pounds?)\b/) {
			return (_health_round($1 * 0.45359237, 1), 'imperial');
		}
		if ($s =~ /([0-9]+(?:\.[0-9]+)?)\s*(?:st|stone)\b/) {
			return (_health_round($1 * 6.35029318, 1), 'imperial');
		}
		my $n = _health_number($s);
		return (undef, undef) unless defined $n && $n > 0;
		my $family = ($pref eq 'imperial' || $n > 100) ? 'imperial' : 'metric';
		return ($family eq 'imperial' ? _health_round($n * 0.45359237, 1) : _health_round($n, 1), $family);
	}

	# Height and body lengths share the metric units; only the bare-number
	# fallback differs.
	if ($s =~ /([0-9]+(?:\.[0-9]+)?)\s*(?:m|metres?|meters?)\b/) {
		return (_health_round($1 * 100, ($kind eq 'height' ? 1 : 1)), 'metric');
	}
	if ($s =~ /([0-9]+(?:\.[0-9]+)?)\s*(?:cm|centimetres?|centimeters?)\b/) {
		return (_health_round($1, 1), 'metric');
	}
	if ($s =~ /([0-9]+(?:\.[0-9]+)?)\s*(?:ft|feet|foot)\s*(?:([0-9]+(?:\.[0-9]+)?)\s*(?:in|inch|inches)?)?/) {
		my $inches = $1 * 12 + ($2 || 0);
		return (_health_round($inches * 2.54, 1), 'imperial');
	}
	if ($s =~ /([0-9]+)\s*'\s*([0-9]+(?:\.[0-9]+)?)?\s*"?/) {
		my $inches = $1 * 12 + ($2 || 0);
		return (_health_round($inches * 2.54, 1), 'imperial');
	}
	if ($s =~ /([0-9]+(?:\.[0-9]+)?)\s*(?:in|inch|inches|")/) {
		return (_health_round($1 * 2.54, 1), 'imperial');
	}
	my $n = _health_number($s);
	return (undef, undef) unless defined $n && $n > 0;
	if ($kind eq 'height') {
		if ($n >= 100) { return (_health_round($n, 1), 'metric'); }
		if ($pref eq 'imperial') {
			# 4-8 is a shorthand for feet; anything else is inches.
			if ($n >= 3 && $n <= 8) { return (_health_round($n * 12 * 2.54, 1), 'imperial'); }
			return (_health_round($n * 2.54, 1), 'imperial');
		}
		return (_health_round($n, 1), 'metric');
	}
	if ($pref eq 'imperial' && $n <= 60) { return (_health_round($n * 2.54, 1), 'imperial'); }
	return (_health_round($n, 1), 'metric');
}

sub _health_format_dimension {
	my ($value, $kind, $unit) = @_;
	return '' unless defined $value;
	if ($kind eq 'weight') {
		return ($unit eq 'metric')
			? sprintf('%.1f kg', $value)
			: sprintf('%.1f lb', $value / 0.45359237);
	}
	if ($kind eq 'height') {
		if ($unit eq 'metric') { return sprintf('%d cm', int($value + 0.5)); }
		my $inches = $value / 2.54;
		my $feet = int($inches / 12);
		my $rest = int($inches - $feet * 12 + 0.5);
		if ($rest >= 12) { $feet++; $rest -= 12; }
		return "$feet ft $rest in";
	}
	return ($unit eq 'metric')
		? sprintf('%.1f cm', $value)
		: sprintf('%.1f in', $value / 2.54);
}

sub _health_number {
	my ($text) = @_;
	return undef unless defined $text && !ref $text;
	my $s = "$text";
	$s =~ s/[^0-9.,\-+]//g;
	$s =~ s/,/./g;
	return undef unless $s =~ /^[+\-]?(?:\d+(?:\.\d+)?|\.\d+)$/;
	return 0 + $s;
}

sub _health_clamp_number {
	my ($value, $lo, $hi, $fallback) = @_;
	$value = _health_number($value) if defined $value && !ref $value && $value !~ /^[+\-]?(?:\d+(?:\.\d+)?|\.\d+)$/;
	return $fallback unless defined $value;
	return $fallback if $value < $lo || $value > $hi;
	return $value;
}

sub _health_round {
	my ($value, $places) = @_;
	my $f = 10 ** ($places || 0);
	return int($value * $f + 0.5) / $f;
}

sub _health_text {
	my ($value, $max) = @_;
	return '' if !defined $value || ref $value;
	my $s = "$value";
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/\s+/ /g;
	$max ||= 80;
	$s = substr($s, 0, $max) if length $s > $max;
	return $s;
}

sub _health_cost {
	my ($value) = @_;
	my $n = _health_number($value);
	return 0 unless defined $n;
	return 0 if $n < 0;
	return 1_000_000_000 if $n > 1_000_000_000;
	return _health_round($n, 2);
}

# ---- wardrobe --------------------------------------------------------------

sub _health_wardrobe {
	my $raw = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'wardrobe' }) } || {};
	$raw = {} unless ref $raw eq 'HASH';
	my %articles;
	my @order;
	foreach my $a ( ref $raw->{'articles'} eq 'ARRAY' ? @{ $raw->{'articles'} } : () ) {
		next unless ref $a eq 'HASH';
		my $id = $a->{'id'} // '';
		next unless $id =~ /^[A-Za-z0-9_-]{1,80}$/;
		next if $articles{$id};
		my $kind = $a->{'kind'} // '';
		$kind = 'shirt' unless $health_clothing_names{$kind};
		my $name = _health_text($a->{'name'}, 80);
		$name = &subs::format_name($kind) unless length $name;
		my $wears = _health_number($a->{'wears'});
		$wears = 0 unless defined $wears && $wears >= 0;
		my $first = ($a->{'first'} || '') =~ /^[0-9]{10,16}$/ ? 0 + $a->{'first'} : 0;
		my $last = ($a->{'last'} || '') =~ /^[0-9]{10,16}$/ ? 0 + $a->{'last'} : 0;
		$first = $last if !$first && $last;
		my $active = $a->{'active'} ? 1 : 0;
		my $appt_uuid = ($a->{'appt_uuid'} || '') =~ /^[A-Za-z0-9_-]{1,90}$/ ? "$a->{'appt_uuid'}" : '';
		$articles{$id} = {
			id => $id,
			name => $name,
			kind => $kind,
			acquired => _health_text($a->{'acquired'}, 20),
			cost => _health_cost($a->{'cost'}),
			wears => int($wears),
			first => $first,
			last => $last,
			active => $active,
			($appt_uuid ? (appt_uuid => $appt_uuid) : ()),
		};
		push @order, $id;
	}
	# The first slice stored a plain list of garment kinds. Show it as articles
	# with no wear history rather than losing what the outline is wearing.
	if (!@order) {
		my @legacy = @{ _health_clothing() };
		my %seen;
		foreach my $kind ( @legacy ) {
			next if $seen{$kind}++;
			my $id = 'legacy_' . $kind;
			$articles{$id} = {
				id => $id, name => &subs::format_name($kind), kind => $kind,
				acquired => '', cost => 0, wears => 0, first => 0, last => 0,
				active => 1, legacy => 1,
			};
			push @order, $id;
		}
	}
	my @list = map { $articles{$_} } @order;
	@list = sort { lc($a->{'name'}) cmp lc($b->{'name'}) } @list;
	my @worn = map { $_->{'id'} } grep { $_->{'active'} } @list;
	return { articles => \@list, worn => \@worn };
}

sub _health_save_wardrobe {
	my ($wardrobe) = @_;
	my @clean;
	foreach my $a ( @{ $wardrobe->{'articles'} || [] } ) {
		next unless ref $a eq 'HASH';
		my %keep = %{$a};
		$keep{'appt_uuid'} = '' unless ($keep{'appt_uuid'} || '') =~ /^[A-Za-z0-9_-]{1,90}$/;
		push @clean, \%keep;
	}
	my $w = {
		articles => \@clean,
		worn => [ map { $_->{'id'} } grep { $_->{'active'} } @clean ],
	};
	&subs::setting_setter({ app => 'health', setting => 'wardrobe', value => encode_json($w) });
	# The legacy drawing list follows the articles, so both readers agree.
	&subs::setting_setter({ app => 'health', setting => 'clothing', value => encode_json([ _health_worn_kinds($w) ]) });
	return { articles => \@clean, worn => [ map { $_->{'id'} } grep { $_->{'active'} } @clean ] };
}

sub _health_worn_kinds {
	my ($wardrobe) = @_;
	$wardrobe ||= _health_wardrobe();
	my %seen;
	my @kinds;
	foreach my $a ( @{ $wardrobe->{'articles'} || [] } ) {
		next unless ref $a eq 'HASH' && $a->{'active'};
		next if $seen{ $a->{'kind'} }++;
		push @kinds, $a->{'kind'};
	}
	return \@kinds;
}

sub _health_stop_session {
	my ($c, $uuid, $app) = @_;
	return unless defined $uuid && $uuid =~ /^[A-Za-z0-9_-]{1,90}$/;
	$app = 'health' unless defined $app && $app =~ /^[a-z0-9_]{1,60}$/;
	eval {
		&appointment_writer($c, {
			app => $app,
			type => 'stop',
			uuid => $uuid,
			timestamp => &subs::rightNow(),
		});
	};
	return;
}

# ---- the record ------------------------------------------------------------

sub _health_experiences {
	my $list = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'experiences' }) } || [];
	return [] unless ref $list eq 'ARRAY';
	my @keep;
	foreach my $e ( @{$list} ) {
		next unless ref $e eq 'HASH';
		my $zone = $e->{'zone'} // '';
		$zone = subs::health_zone_alias()->{$zone} if exists subs::health_zone_alias()->{$zone};
		next unless subs::health_zone_names()->{$zone} && subs::health_kind_names()->{ $e->{'kind'} // '' };
		my %row = ( %{$e}, zone => $zone );
		$row{'uuid'} = &subs::random_string_creator(18) unless ($row{'uuid'} || '') =~ /^[A-Za-z0-9_-]{1,80}$/;
		delete $row{'appt_uuid'} unless ($row{'appt_uuid'} || '') =~ /^[A-Za-z0-9_-]{1,90}$/;
		push @keep, \%row;
	}
	return \@keep;
}

# The per-part shelf the page embeds: every zone's qualified descriptors, and
# every close-up part's extra descriptors. The client merges a tapped part's
# rows with its zone's and the general shelf, so one map serves both layers.
my $HEALTH_ZONE_SYMPTOMS;
my $HEALTH_ZONE_SYMPTOMS_STAMP = '';
sub _health_zone_symptoms {
	my $stamp = eval { &subs::health_symptom_catalog_stamp() } || '';
	return $HEALTH_ZONE_SYMPTOMS
		if $HEALTH_ZONE_SYMPTOMS && $HEALTH_ZONE_SYMPTOMS_STAMP eq $stamp;
	my %zones;
	for my $zone ( sort keys %{ subs::health_zone_names() } ) {
		$zones{$zone} = subs::health_symptom_candidates($zone, '');
	}
	my %parts;
	for my $part ( @{ subs::health_symptom_part_ids() } ) {
		$parts{$part} = subs::health_symptom_candidates('', $part);
	}
	$HEALTH_ZONE_SYMPTOMS = { zones => \%zones, parts => \%parts };
	$HEALTH_ZONE_SYMPTOMS_STAMP = $stamp;
	return $HEALTH_ZONE_SYMPTOMS;
}

# A short, data-grounded check-in: what is still on the record, and what keeps
# coming back. One question at a time; the client advances. Every question names
# its answer texts so the reply is the same everyday phrase the window already
# understands. Read-only.
sub _health_checkin_questions {
	my ($derived, $experiences) = @_;
	$derived = {} unless ref $derived eq 'HASH';
	my $list = ref $experiences eq 'ARRAY' ? $experiences : _health_experiences();
	my %by_slot;
	my @out;
	for my $e ( reverse @{$list} ) {
		next unless ref $e eq 'HASH';
		next if $e->{'historical'};
		my $symptom = $e->{'symptom'} // '';
		my $custom = $e->{'custom'} // '';
		$custom = '' if ref $custom;
		my $meta = $symptom ? (subs::health_symptom_meta($symptom) || {}) : {};
		my $label = length $custom ? $custom
			: ($meta->{'label'} || &subs::format_name($e->{'kind'} // ''));
		my $place = &subs::format_name($e->{'part'} || $e->{'zone'} || '');
		next unless length $label && length $place;
		$by_slot{ join('|', $e->{'zone'} // '', $e->{'kind'} // '') } = 1 if length($e->{'kind'} // '');
		$by_slot{ join('|', $e->{'zone'} // '', $symptom) } = 1 if length $symptom;
		push @out, {
			id => 'exp:' . ($e->{'uuid'} // ''),
			kind => 'experience', zone => ($e->{'zone'} // ''), part => ($e->{'part'} // ''),
			feeling => ($e->{'feeling'} // ''), symptom => $symptom,
			body_kind => ($e->{'kind'} // ''),
			question => &subs::ui('You noted') . ' ' . lc($label) . ' ' . &subs::ui('at the')
				. ' ' . lc($place) . '. ' . &subs::ui('Is it still there?'),
			options => [
				{ answer => 'still',  label => &subs::ui('Still there') },
				{ answer => 'better', label => &subs::ui('A little better') },
				{ answer => 'gone',   label => &subs::ui('Gone') },
			],
			say => {
				still => 'my ' . lc($place) . ' is still there: ' . lc($label),
				better => 'my ' . lc($place) . ' is a little better: ' . lc($label),
				gone => 'my ' . lc($place) . ' is gone: ' . lc($label),
			},
		};
		last if @out >= 4;
	}
	# A recurrence the record already glows is not asked twice.
	my @recur = @{ $derived->{'recur_symptom'} || [] };
	push @recur, @{ $derived->{'recur'} || [] } unless @recur;
	my %asked;
	for my $fact ( @recur ) {
		next unless ref $fact eq 'ARRAY' && @{$fact} >= 4;
		my $zone = $fact->[2] // '';
		my $key = $fact->[3] // '';
		next unless length $zone && length $key;
		next if $by_slot{ join('|', $zone, $key) };
		next if $asked{ join('|', $zone, $key) }++;
		my $symptom = subs::health_symptom_meta($key) ? $key : '';
		my $meta = $symptom ? (subs::health_symptom_meta($symptom) || {}) : {};
		my $label = $meta->{'label'} || &subs::format_name($key);
		my $place = &subs::format_name($zone);
		push @out, {
			id => 'recur:' . $zone . ':' . $key,
			kind => 'recur', zone => $zone, symptom => $symptom,
			body_kind => $key,
			question => &subs::ui('You noted') . ' ' . lc($label) . ' ' . &subs::ui('at the')
				. ' ' . lc($place) . ' ' . &subs::ui('three times in three days. Is it back now?'),
			options => [
				{ answer => 'back',    label => &subs::ui('It is back') },
				{ answer => 'not_now', label => &subs::ui('Not right now') },
			],
			say => {
				back => 'my ' . lc($place) . ' is back: ' . lc($label),
				not_now => 'it has not come back',
			},
		};
		last if @out >= 6;
	}
	return \@out;
}

# One answer to a check-in question. Unlike a fresh feeling, "still there"
# refreshes the row it asks about instead of adding a duplicate glow; "better"
# keeps it and lowers the severity; "gone" removes it and stops its session.
sub _health_checkin_answer {
	my ($c, $id, $answer, $person, $source) = @_;
	$id = _health_text($id, 160);
	$answer = lc(_health_text($answer, 20));
	return { ok => 0, error => 'bad question' } unless $id =~ /^(?:exp:[A-Za-z0-9_-]{1,80}|recur:[A-Za-z0-9_]{1,40}:[A-Za-z0-9_]{1,40})$/;
	return { ok => 0, error => 'bad answer' } unless $answer =~ /^(?:still|better|gone|back|not_now)$/;
	my $list = _health_experiences();
	my $sessions = _health_appointment_sessions();
	my $now = &subs::rightNow();
	# "Not right now" is a real answer to a recurrence question and writes
	# nothing, so the conversation can move on without inventing a record.
	return { ok => 1, answer => $answer, id => $id, experiences => $list }
		if $answer eq 'not_now';
	my ($zone, $kind, $symptom, $part, $feeling, $severity, $custom) = ('', '', '', '', '', 0.6, '');
	my $changed = 0;
	if ($id =~ /^exp:([A-Za-z0-9_-]{1,80})$/) {
		my $uuid = $1;
		my @kept;
		for my $e ( @{$list} ) {
			if (($e->{'uuid'} // '') ne $uuid) { push @kept, $e; next; }
			$zone = $e->{'zone'} // '';
			$kind = $e->{'kind'} // '';
			$symptom = $e->{'symptom'} // '';
			$custom = $e->{'custom'} // '';
			$custom = '' if ref $custom;
			$part = $e->{'part'} // '';
			$feeling = $e->{'feeling'} // '';
			$severity = $e->{'severity'} || 0.6;
			$changed = 1;
			if ($answer eq 'gone') {
				my $appt = $e->{'appt_uuid'} // '';
				_health_stop_session($c, $appt, 'health') if $appt =~ /^[A-Za-z0-9_-]{1,90}$/;
				my $session = ref $sessions->{$uuid} eq 'HASH' ? $sessions->{$uuid} : undef;
				_health_stop_session($c, $session->{'uuid'}, $session->{'app'}) if $session;
				delete $sessions->{$uuid};
				next;
			}
			if ($answer eq 'better') {
				$e->{'severity'} = 0 + sprintf('%.2f', $severity * 0.6);
				$e->{'severity'} = 0.1 if $e->{'severity'} < 0.1;
				$e->{'trend'} = 'better';
				$severity = $e->{'severity'};
			} elsif ($answer eq 'still') {
				$e->{'trend'} = 'same';
			}
			$e->{'ts'} = 0 + $now;
			push @kept, $e;
		}
		$list = \@kept;
	} elsif ($id =~ /^recur:([A-Za-z0-9_]{1,40}):([A-Za-z0-9_]{1,40})$/) {
		$zone = $1;
		$kind = $2;
		$symptom = subs::health_symptom_meta($kind) ? $kind : '';
		if ($answer eq 'back') {
			my $meta = $symptom ? (subs::health_symptom_meta($symptom) || {}) : {};
			$kind = $meta->{'kind'} if !length($kind) || !subs::health_kind_names()->{$kind};
			$kind = $meta->{'kind'} if $symptom && subs::health_kind_names()->{ $meta->{'kind'} // '' };
			$severity = 0.6;
			my %entry = (zone => $zone, kind => $kind, severity => $severity, ts => 0 + $now,
				uuid => &subs::random_string_creator(18));
			$entry{'symptom'} = $symptom if $symptom;
			$entry{'feeling'} = $symptom || $kind;
			push @{$list}, \%entry;
			$changed = 1;
		}
	}
	return { ok => 0, error => 'no such record' } unless $changed;
	&subs::setting_setter({ app => 'health', setting => 'experiences', value => encode_json($list) });
	&subs::setting_setter({ app => 'health', setting => 'appointment_sessions', value => encode_json($sessions) });

	my $meta = $symptom ? (subs::health_symptom_meta($symptom) || {}) : {};
	my $label = length $custom ? $custom
		: ($meta->{'label'} || &subs::format_name($kind || 'feeling'));
	my $place = &subs::format_name($part || $zone);
	my $trend = $answer eq 'gone' ? 'cleared' : ($answer eq 'better' ? 'better' : ($answer eq 'back' ? 'worse' : 'same'));
	my $feel = $answer eq 'gone' ? 'better' : ($answer eq 'better' ? 'improving' : ($answer eq 'back' ? 'worse' : 'still_there'));
	# The experience list is already the authority for this answer, so the feel
	# row carries the words without re-adding a second glow of its own.
	my $r = _health_feel_write($c, {
		feeling => $feel, subtype => 'physical',
		intensity => $answer eq 'gone' ? 30 : ($answer eq 'better' ? 40 : 55),
		polarity => $answer eq 'gone' ? 72 : ($answer eq 'better' ? 65 : 35),
		notes => 'check-in: ' . lc($label) . ' at the ' . lc($place) . ' - ' . $answer,
		source => $source, person => $person,
		started_at => $now, duration_ms => 0, session => 0, trend => $trend,
	});
	return {
		ok => 1, answer => $answer, id => $id,
		experiences => $list,
		((ref $r eq 'HASH' && $r->{'ok'} && ref $r->{'appointment'} eq 'HASH')
			? (feelings => [ $r->{'appointment'} ]) : ()),
	};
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
		next unless subs::health_zone_names()->{$zone};
		$clean{$uuid} = $zone;
	}
	return \%clean;
}

sub _health_appointment_sessions {
	my $map = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'appointment_sessions' }) } || {};
	$map = {} unless ref $map eq 'HASH';
	my %clean;
	foreach my $uuid ( keys %{$map} ) {
		next unless (defined $uuid && $uuid =~ /^[A-Za-z0-9_-]{1,80}$/);
		my $s = $map->{$uuid};
		next unless ref $s eq 'HASH';
		my $session = $s->{'uuid'} // '';
		next unless $session =~ /^[A-Za-z0-9_-]{1,90}$/;
		my $app = $s->{'app'} // 'health';
		$app = 'health' unless $app =~ /^[a-z0-9_]{1,60}$/;
		$clean{$uuid} = { app => $app, uuid => $session, timestamp => 0 + ($s->{'timestamp'} || 0) };
	}
	return \%clean;
}

sub _health_stop_placement {
	my ($c, $sessions, $uuid) = @_;
	return unless ref $sessions eq 'HASH' && ($uuid || '') =~ /^[A-Za-z0-9_-]{1,80}$/;
	my $session = $sessions->{$uuid};
	return unless ref $session eq 'HASH';
	_health_stop_session($c, $session->{'uuid'}, $session->{'app'});
	delete $sessions->{$uuid};
	return;
}

# What the outline is wearing, filtered to the garments this version knows.
sub _health_clothing {
	my $list = eval { decode_json &subs::setting_grabber({ app => 'health', setting => 'clothing' }) } || [];
	return [] unless ref $list eq 'ARRAY';
	return [ grep { defined $_ && $health_clothing_names{$_} } @{$list} ];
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
		my $safe = _health_safe_appointment($row, $zones);
		next unless $safe;
		push @safe, $safe;
		last if scalar @safe >= 60;
	}
	return \@safe;
}

# One appointment row, reduced to what this window may display. The title comes
# from the row's data, then its type, then the app's name, so an older row with
# no data still reads.
sub _health_safe_appointment {
	my ($row, $zones) = @_;
	return undef unless ref $row eq 'HASH';
	my $uuid = $row->{'uuid'} // '';
	return undef unless $uuid =~ /^[A-Za-z0-9_-]{1,80}$/;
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
	$notes = '' if ref $notes;
	my $zone = $zones->{$uuid} // $data->{'zone'} // '';
	$zone = '' if ref $zone;
	$zone = '' unless (defined $zone && subs::health_zone_names()->{$zone});
	my $ts = $row->{'timestamp'} // '';
	$ts = 0 unless $ts =~ /^[0-9]+$/;
	return {
		uuid => "$uuid",
		app => $row->{'app'} // '',
		title => "$title",
		timestamp => 0 + $ts,
		duration => $row->{'duration'} // '',
		notes => "$notes",
		private => &subs::appointment_private_now($row) ? 1 : 0,
		($zone ? (zone => $zone) : ()),
	};
}

sub _health_appointment_row {
	my ($uuid) = @_;
	return undef unless defined $uuid && $uuid =~ /^[A-Za-z0-9_-]{1,80}$/;
	my $row = eval { (&subs::db_raw('select * from appointments where uuid = ? limit 1', $uuid))->[0] };
	return (ref $row eq 'HASH') ? $row : undef;
}

# One active person by app, or '' when the app is not a living person. The
# feelings a window records are attributed to a person app; only a real one is
# honoured, so a mistyped or retired name cannot own a record.
sub _health_person_app {
	my ($app) = @_;
	return '' unless defined $app && $app =~ /^[a-z0-9_]{1,60}$/;
	my $row = eval { (&subs::db_select('people', undef, { app => $app, status => 'active' }))->hashes->[0] };
	return (ref $row eq 'HASH') ? $app : '';
}

# Whose feelings the window is recording: the remembered choice, else the house's
# own "me", else ''. The remembered value is re-checked against the living
# people every render, so a retired person falls back rather than sticking.
sub _health_subject {
	my $remembered = &subs::unformat_name(eval { &subs::setting_grabber({ app => 'health', setting => 'subject' }) } || '');
	my $picked = _health_person_app($remembered);
	return $picked if length $picked;
	my $me = eval { &subs::voice_funnel_self_app() } || '';
	return _health_person_app($me);
}

# The people a feeling may be recorded for, "me" first, then by name. A person
# app is the only identity; a row without one cannot be chosen.
sub _health_subjects {
	my $rs = eval { &subs::db_select('people', undef, { status => 'active' }) };
	my @rows = $rs ? @{ $rs->hashes } : ();
	my $me = eval { &subs::voice_funnel_self_app() } || '';
	my %seen;
	my @out;
	foreach my $row ( sort {
		(($a->{'app'} // '') eq $me ? 0 : 1) <=> (($b->{'app'} // '') eq $me ? 0 : 1)
			|| lc($a->{'name'} // '') cmp lc($b->{'name'} // '')
	} @rows ) {
		my $settled = eval { &subs::self_person_for_session($row) };
		$row = $settled if ref $settled eq 'HASH';
		my $app = $row->{'app'} // '';
		next unless $app =~ /^[a-z0-9_]{1,60}$/ && !$seen{$app}++;
		push @out, {
			app => $app,
			name => ($row->{'name'} // &subs::format_name($app)),
			me => ($app eq $me ? 1 : 0),
		};
	}
	return \@out;
}

# Record one feeling. Its own app carries pos=feel, the measures carry intensity
# and polarity, and the subject person rides in the row's data. When the caller
# names a real body kind and zone the feeling is also drawn on the body map, the
# way Weather writes both the reading and the weather station appointment.
sub _health_feel_write {
	return &subs::health_feel_write(@_);
}

# The app a direct feeling would be filed under, using the same slug the writer
# uses. '' when the words name no app.
sub _health_feel_app_name {
	my ($text) = @_;
	return '' unless defined $text && !ref $text && length $text;
	my $app = eval { &subs::_feel_slug(&subs::_feel_text($text, 80)) } || '';
	return $app =~ /^[a-z0-9_]{1,60}$/ ? $app : '';
}

# A condition's app exists once the house holds a record filed under it. The
# first record of a new condition is the moment to ask whether it stays private.
sub _health_feel_app_exists {
	my ($app) = @_;
	return 0 unless defined $app && $app =~ /^[a-z0-9_]{1,60}$/;
	my $row = eval { (&subs::db_raw('select uuid from appointments where app = ? limit 1', $app))->[0] };
	return ref $row eq 'HASH' ? 1 : 0;
}

# The new apps among a parse's observations, in first-seen order.
sub _health_new_feel_apps {
	my ($clean) = @_;
	return () unless ref $clean eq 'ARRAY';
	my (%seen, @out);
	foreach my $f ( @{$clean} ) {
		next unless ref $f eq 'HASH';
		my $app = $f->{'feeling'} // '';
		next unless $app =~ /^[a-z0-9_]{1,60}$/ && !$seen{$app}++;
		push @out, $app unless _health_feel_app_exists($app);
	}
	return @out;
}

# Set a new feeling app's visibility. Private is the house lock: the app's
# records are hidden everywhere until the private fingerprint grant is open.
sub _health_feel_set_privacy {
	my ($app, $privacy) = @_;
	return 0 unless defined $app && $app =~ /^[a-z0-9_]{1,60}$/;
	return 0 unless defined $privacy && $privacy =~ /^(?:private|public)$/;
	my $ok = eval {
		&subs::setting_setter({ app => $app, setting => 'visible', value => $privacy, device => 'all' });
		1;
	};
	return $ok ? 1 : 0;
}

# Reduce the model's feelings to the closed vocabulary the write accepts: an
# unknown kind or zone is dropped, the numbers are clamped, and each feeling is
# slugged. The model only names what it read; this is the gate that trusts none
# of it.
sub _health_feel_clean {
	my ($raw) = @_;
	my $list = (ref $raw eq 'ARRAY') ? $raw
		: (ref $raw eq 'HASH' && ref $raw->{'observations'} eq 'ARRAY') ? $raw->{'observations'}
		: (ref $raw eq 'HASH' && ref $raw->{'feelings'} eq 'ARRAY') ? $raw->{'feelings'}
		: [];
	my @out;
	my %severity = (mild => 30, slight => 30, moderate => 55, bad => 75,
		severe => 90, awful => 90, 'pretty bad' => 78, 'a little' => 25);
	foreach my $row ( @{$list} ) {
		next unless ref $row eq 'HASH';
		my $symptom_in = lc(_health_text($row->{'symptom'} // '', 40));
		$symptom_in =~ s/[^a-z0-9_]+/_/g;
		my $symptom = subs::health_symptom_meta($symptom_in) ? $symptom_in : '';
		# A descriptor the closed shelf does not know is kept as the person's own
		# short words, not dropped. The broad kind still carries the glow.
		my $custom = _health_text($row->{'custom'} // '', 80);
		$custom =~ s/[\x00-\x1f\x7f]+/ /g;
		$custom =~ s/^\s+|\s+$//g;
		$custom = _health_text($row->{'symptom'} // '', 80) if !length $custom && length $symptom_in && !$symptom;
		$custom =~ s/[\x00-\x1f\x7f]+/ /g;
		$custom =~ s/^\s+|\s+$//g;
		my $feeling = lc(_health_text($row->{'feeling'} // $row->{'kind'} // $symptom // $custom // '', 80));
		$feeling =~ s/[^a-z0-9]+/_/g;
		$feeling =~ s/^_+|_+$//g;
		$feeling = substr($feeling, 0, 60);
		$feeling =~ s/_+$//;
		next unless length $feeling;
		my $subtype = lc(_health_text($row->{'subtype'} // '', 20));
		$subtype = '' unless $subtype =~ /^(?:physical|emotional|psychological)$/;
		my $state = lc(_health_text($row->{'state'} // '', 20));
		$state = '' unless $state =~ /^(?:current|historical)$/;
		my $kind = lc(_health_text($row->{'kind'} // '', 40));
		$kind = '' unless subs::health_kind_names()->{$kind};
		if (!$kind && $symptom) {
			my $meta = subs::health_symptom_meta($symptom) || {};
			$kind = $meta->{'kind'} if subs::health_kind_names()->{ $meta->{'kind'} // '' };
		}
		my $zone_in = _health_text($row->{'zone'} // '', 80);
		my $zone = $zone_in;
		$zone = subs::health_zone_alias()->{$zone} if exists subs::health_zone_alias()->{$zone};
		$zone = '' unless subs::health_zone_names()->{$zone};
		my $zone_raw = _health_text($row->{'zone_raw'} // '', 80);
		$zone_raw = $zone_in if !length $zone_raw && !length $zone && length $zone_in;
		my $part = lc(_health_text($row->{'part'} // '', 40));
		$part =~ s/[^a-z0-9_]+/_/g;
		$part = '' unless $part =~ /^[a-z0-9_]{1,40}$/;
		if (!length $zone && length $part) {
			my $code = subs->can('health_part_default_zone');
			$zone = $code ? eval { $code->($part) } || '' : '';
		}
		my $severity_word = lc(_health_text($row->{'severity_word'} // '', 40));
		my $intensity = _health_clamp_number($row->{'intensity'}, 0, 100, undef);
		if (!defined $intensity && length $severity_word && defined $severity{$severity_word}) {
			$intensity = $severity{$severity_word};
		}
		my %obs;
		foreach my $field (qw(pattern onset trend evidence certainty care treatment_response)) {
			my $value = lc(_health_text($row->{$field} // '', 30));
			next unless length $value;
			my $check = subs->can('health_symptom_' . $field . '_ok');
			my $ok = $check ? eval { $check->($value) } : 0;
			$obs{$field} = $value if $ok;
		}
		my $treatment = _health_text($row->{'treatment'} // '', 120);
		$obs{'treatment'} = $treatment if length $treatment;
		my $surface = _health_text($row->{'surface'} // '', 60);
		$obs{'surface'} = $surface if length $surface;
		my $extent = _health_text($row->{'extent'} // '', 60);
		$obs{'extent'} = $extent if length $extent;
		my $quote = _health_text($row->{'quote'} // '', 300);
		$obs{'quote'} = $quote if length $quote;
		$obs{'severity_word'} = $severity_word if length $severity_word;
		$obs{'zone_raw'} = $zone_raw if length $zone_raw && !length $zone;
		# The observation's own words carry the time it began and how long it
		# lasted. Read them here so two observations in one sentence can sit at
		# their own moments, and let the shared writer fall back to the whole
		# description when the quote named no time.
		my $timing = length($quote)
			? $quote
			: _health_text($row->{'started'} // $row->{'when'} // '', 120);
		my $physical = ($subtype eq 'physical') || length($zone) || length($symptom);
		my $started = ($physical && length $timing)
			? eval { &subs::health_symptom_onset_moment($timing) }
			: undef;
		my $lasting = ($physical && length $timing)
			? eval { &subs::health_symptom_duration($timing) }
			: undef;
		push @out, {
			feeling => $feeling,
			($subtype ? (subtype => $subtype) : ()),
			($state ? (state => $state) : ()),
			($kind ? (kind => $kind) : ()),
			($zone ? (zone => $zone) : ()),
			($symptom ? (symptom => $symptom) : ()),
			($custom ? (custom => $custom) : ()),
			($part ? (part => $part) : ()),
			intensity => defined $intensity ? $intensity : 60,
			polarity => _health_clamp_number($row->{'polarity'}, 0, 100, 50),
			%obs,
			(ref $started eq 'HASH' && $started->{'at'}
				? (started_at => 0 + $started->{'at'},
					(length($started->{'text'} // '') ? (onset_text => $started->{'text'}) : ()))
				: ()),
			(ref $lasting eq 'HASH' && $lasting->{'ms'}
				? (duration_ms => 0 + $lasting->{'ms'},
					(length($lasting->{'text'} // '') ? (duration_text => $lasting->{'text'}) : ()))
				: ()),
		};
		last if @out >= 8;
	}
	return \@out;
}

# Put the earlier description and a follow-up answer into the one string the
# window keeps as the person's words. An answer that is already part of the
# earlier description is not repeated.
sub _health_feel_merge {
	my ($context, $text) = @_;
	$context = _health_text($context, 500);
	$text = _health_text($text, 500);
	return $text unless length $context;
	return $context unless length $text;
	my $lc_context = lc $context;
	my $lc_text = lc $text;
	return $context if index($lc_context, $lc_text) >= 0;
	return $text if index($lc_text, $lc_context) >= 0;
	return $context . ' ' . $text;
}

# The acting Guide reads a feeling with this window's own parser and merge, so
# the two surfaces split a description the same way and ask the same one short
# follow-up. The pair above stays private to the window; these two names are its
# public face for the domain layer (Domain::Feel asks for them only when they are
# defined, and falls back to its rule list when the window is not loaded).
sub health_feel_merge_for_guide {
	my ($context, $text) = @_;
	return _health_feel_merge($context, $text);
}

sub health_feel_parse_for_guide {
	my ($text, $context) = @_;
	return _health_feel_parse($text, $context);
}

# Split one description into the feelings it names. The model proposes; the
# cleaning above is what decides what is written. The words may be too vague to
# name a feeling (or the body part they point at), so the model may ask one short
# follow-up instead; `$context` carries the earlier description into that turn.
# A failed or empty read returns [], and the caller records the whole phrase as
# one feeling instead.
sub _health_feel_parse {
	my ($text, $context) = @_;
	$text = _health_text($text, 500);
	$context = _health_text($context, 500);
	return [] unless length $text || length $context;
	my $zones = join(', ', sort keys %{ subs::health_zone_names() });
	my $kinds = join(', ', sort keys %{ subs::health_kind_names() });
	my $symptoms = join(', ', map { $_->{'id'} } @{ subs::health_symptom_terms() });
	my $system = 'You read one description of how a person feels and split it into separate observations. '
		. 'Reply with exactly one JSON object and nothing else. '
		. 'Shape: {"observations":[{"feeling":"a short snake_case name",'
		. '"subtype":"physical|emotional|psychological","intensity":0-100,"polarity":0-100,'
		. '"kind":"' . $kinds . ' or empty",'
		. '"symptom":"one of ' . $symptoms . ' or empty",'
		. '"custom":"the person\'s own short words when the descriptor is not on that list, or empty",'
		. '"zone":"' . $zones . ' or empty","zone_raw":"the body word the person used when it is not on the zone list",'
		. '"part":"a close-up part id such as tongue, knuckle, wrist, palm, nostril, eyelid, or empty",'
		. '"surface":"dorsal|palmar|front|back|side or empty","extent":"dot|patch|area|whole|little|many or empty",'
		. '"severity_word":"mild|moderate|bad|severe or empty",'
		. '"pattern":"constant|intermittent|once or empty","onset":"now|today|days|weeks|longer or empty",'
		. '"trend":"worse|same|better|cleared or empty",'
		. '"evidence":"sign|sensation|worry|unknown or empty",'
		. '"certainty":"stated|hedged|unknown or empty","care":"none|check|urgent or empty",'
		. '"treatment":"the cream, pill or other thing they used, or empty",'
		. '"treatment_response":"better|same|worse or empty","quote":"the words that named this observation",'
		. '"started":"the words in the person\'s own text that say when it began or how long it lasted (for example 20 minutes, around 10am, since this morning), or empty",'
		. '"state":"current|historical"}],'
		. '"ask":[{"text":"one short question","field":"zone|symptom|onset|pattern|side or empty"}]}. '
		. 'One observation per body part and per symptom. A sentence that names two sides, two parts or two symptoms '
		. 'is several observations. "My tongue stings and I can\'t taste anything" is two observations on the same part. '
		. '"My right hand has eczema ... my left hand has one small dot" is two observations, one per side, each with its own '
		. 'extent and severity. A treatment and its response ("I put on a cream yesterday and it is a lot better") belong on '
		. 'the observation they describe, with trend better; "not totally clear" is better, not cleared. '
		. 'state is historical when the words say the feeling happened and ended - past tense ("I had", "it was", "yesterday", '
		. '"this morning for 20 minutes") - and current when it is still going ("I have", "still", "since", "right now"). '
		. 'evidence is sign for something that can be seen or felt from outside (a rash, a mole, a swelling), sensation for '
		. 'something only the person can feel (a sting, an itch, a pop), worry for a concern with no sign or sensation, and '
		. 'unknown when the words do not say. certainty is hedged for "I think", "maybe", "probably"; never guess. '
		. 'care is check when the person wants it looked at ("should get this checked out"), urgent only when they say it is urgent. '
		. 'Do not diagnose and do not name a condition as a fact; record the descriptor the words support. '
		. 'intensity is how strong; polarity is how pleasant (0 unpleasant, 100 pleasant). '
		. 'Never invent a body part, symptom or severity the words do not support. '
		. 'If the descriptor is not on the symptom list, put the person\'s own short words in custom and leave symptom empty. '
		. 'If a body word is not on the zone list, put it in zone_raw and leave zone empty rather than asking where. '
		. 'Only ask when the words name no body part at all and the symptom cannot name one; never ask for something already said. '
		. 'Ask at most one question, and still return every observation that is already clear. '
		. 'Everyday words map onto the zone list: knuckles and fingers to hand_left or hand_right, '
		. 'blurred or blurry vision to eye_left or eye_right, back to upper_back or lower_back, '
		. 'belly to abdomen, crotch or groin to pelvis, and a side word (left, right) picks the matching side. '
		. 'Emotional states (excited, discouraged, giddy, nervous, ecstatic, horny) use an emotional subtype and no kind or zone.';
	my $user = '';
	$user .= 'EARLIER: ' . $context . "\n\n" if length $context;
	$user .= 'USER: ' . $text . "\n\nReply with the JSON object.";
	my ($out) = eval {
		&subs::evaluation_model_call_role('help_assistant', $system,
			$user,
			&subs::ai_role_thinking_effective('help_assistant'), { json => 1 });
	};
	my $raw = eval { &subs::json_from_model($out) } || {};
	my $clean = _health_feel_clean($raw);
	my $ask = _health_text((ref $raw eq 'HASH' ? $raw->{'ask'} : ''), 160);
	if (ref $raw eq 'HASH' && ref $raw->{'ask'} eq 'ARRAY' && @{ $raw->{'ask'} }) {
		my $first = $raw->{'ask'}[0];
		$ask = _health_text(ref $first eq 'HASH' ? $first->{'text'} : $first, 160) unless length $ask;
	}
	return { feelings => $clean, ask => $ask };
}

# ---- a resolution ("my headache went away") --------------------------------
# A description that says an ailment or a place has eased is the end of a
# feeling, not a new one. This read is deterministic so the common phrase works
# even when the model names nothing; anything else still goes to the model.

my $health_resolve_re = qr{
	\b(?:
		went\s+away | gone | cleared\s+up | cleared | stopped | no\s+longer |
		subsided | eased | easing | improved | improving | resolved |
		back\s+to\s+normal |
		(?:feels?|feeling|is|are|got|getting)\s+
			(?:a\s+(?:lot|bit)\s+|much\s+|so\s+much\s+)?better |
		(?:it'?s|that'?s)\s+(?:a\s+(?:lot|bit)\s+|much\s+|so\s+much\s+)?better |
		(?:a\s+lot\s+|much\s+|so\s+much\s+)?better\s+now |
		less\s+(?:sore|painful|pain|stiff|tight|numb|swollen|achy) |
		not\s+(?:sore|hurting|painful|achy) | pain[- ]free | symptom[- ]free
	)\b
}xi;

# The words come from the one health vocabulary (Domain::HealthVocabulary); this
# file keeps only the resolution phrase. Default zones are off: a resolution
# must match the zones the person actually said, so "my headache went away"
# still clears a headache recorded at any zone.
sub _health_resolve_kind {
	my ($text) = @_;
	my $hit = eval { &subs::health_vocabulary_lookup($text, { defaults => 0 }) } || {};
	my $kinds = ref $hit->{'kinds'} eq 'ARRAY' ? $hit->{'kinds'} : [];
	return $kinds->[0]{'kind'} if @{$kinds};
	return undef;
}

sub _health_resolve_zones {
	my ($text) = @_;
	my $hit = eval { &subs::health_vocabulary_lookup($text, { defaults => 0 }) } || {};
	my $zones = ref $hit->{'zones'} eq 'ARRAY' ? $hit->{'zones'} : [];
	return map { $_->{'zone'} } @{$zones};
}

sub _health_feel_resolve {
	my ($c, $text, $person, $source, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return undef unless defined $text && length $text;
	my $lc = lc $text;
	$lc =~ s/\s+/ /g;
	return undef unless $lc =~ $health_resolve_re;
	# "better" and "not totally clear" are an improvement, not a clearance. The
	# glow stays and its severity falls; only the clearance words remove it.
	my $cleared = $lc =~ /\b(?:went away|gone|cleared up|cleared|stopped|no longer|not (?:sore|hurting|painful|achy|itchy)(?: anymore)?|back to normal|resolved|pain[- ]free|symptom[- ]free)\b/ ? 1 : 0;
	my $mods = eval { &subs::health_symptom_modifiers($lc) } || {};
	my $symptom = _health_text($opts->{'symptom'} // '', 40);
	$symptom = '' unless subs::health_symptom_meta($symptom);
	if (!length $symptom) {
		my $hit = eval { &subs::health_symptom_lookup($lc) } || [];
		$symptom = $hit->[0]{'symptom'} if ref $hit eq 'ARRAY' && @{$hit};
	}
	my $kind = _health_text($opts->{'kind'} // '', 40);
	$kind = '' unless subs::health_kind_names()->{$kind};
	$kind = _health_resolve_kind($lc) unless length $kind;
	if (!length $kind && length $symptom) {
		my $meta = subs::health_symptom_meta($symptom) || {};
		$kind = $meta->{'kind'} if subs::health_kind_names()->{ $meta->{'kind'} // '' };
	}
	my @zones = _health_resolve_zones($lc);
	@zones = (_health_text($opts->{'zone'} // '', 40)) if !@zones && length($opts->{'zone'} // '');
	return undef unless defined $kind || $symptom || @zones;
	my %zone = map { $_ => 1 } @zones;
	my $symptom_meta = length $symptom ? (subs::health_symptom_meta($symptom) || {}) : {};
	my $symptom_kind = $symptom_meta->{'kind'} // '';
	my $list = _health_experiences();
	my (@kept, @gone, @improved);
	my $now = &subs::rightNow();
	for my $e ( @{$list} ) {
		if ($e->{'historical'}) { push @kept, $e; next; }
		my $matches = 1;
		if (length $symptom) {
			my $e_sym = $e->{'symptom'} // '';
			my $e_kind = $e->{'kind'} // '';
			# A descriptor the record names is the precise match. A legacy row
			# with no symptom is matched by the descriptor's broad family, so an
			# old "rash" row still answers "my eczema is better".
			$matches = 0 unless ($e_sym eq $symptom)
				|| (!length $e_sym && length $symptom_kind && $e_kind eq $symptom_kind);
		} elsif (length $kind) {
			$matches = 0 unless (($e->{'kind'} // '') eq $kind);
		}
		if (@zones && !$zone{ $e->{'zone'} // '' }) { $matches = 0; }
		if (!$matches) { push @kept, $e; next; }
		if ($cleared) { push @gone, $e; }
		else {
			$e->{'severity'} = 0 + sprintf('%.2f', ($e->{'severity'} || 0.6) * 0.6);
			$e->{'severity'} = 0.1 if $e->{'severity'} < 0.1;
			$e->{'trend'} = 'better';
			$e->{'ts'} = 0 + $now;
			push @improved, $e;
			push @kept, $e;
		}
	}
	my $sessions = _health_appointment_sessions();
	my %stopped;
	for my $e ( @gone ) {
		my $appt = $e->{'appt_uuid'} // '';
		if ($appt =~ /^[A-Za-z0-9_-]{1,90}$/ && !$stopped{$appt}++) {
			_health_stop_session($c, $appt, 'health');
		}
		my $sid = $e->{'uuid'} // '';
		my $session = ($sid && ref $sessions->{$sid} eq 'HASH') ? $sessions->{$sid} : undef;
		if ($session && !$stopped{ $session->{'uuid'} }++) {
			_health_stop_session($c, $session->{'uuid'}, $session->{'app'});
		}
		delete $sessions->{$sid} if $sid;
	}
	# A named body or ailment with a resolution phrase is a relief even when no
	# record matches it (the first time it is said, or after the glow was taken
	# away by hand). Writing the improvement keeps the phrase out of the model,
	# which would otherwise read "my headache went away" as a current headache.
	if (@gone || @improved) {
		&subs::setting_setter({ app => 'health', setting => 'experiences', value => encode_json(\@kept) });
		&subs::setting_setter({ app => 'health', setting => 'appointment_sessions', value => encode_json($sessions) });
	}

	# The improvement is a feeling of its own: gentle, pleasant, and carrying the
	# words the person used. It keeps the change on the Mood chart and lets the
	# body's weather settle after the ailment's experience is gone.
	my $relief = _health_feel_write($c, {
		feeling => $cleared ? 'better' : 'improving', subtype => 'physical',
		intensity => $cleared ? 30 : 40, polarity => $cleared ? 72 : 65,
		notes => $text, source => $source, person => $person,
		started_at => $now, duration_ms => 0, session => 0,
		($symptom ? (symptom => $symptom) : ()),
		($symptom_kind ? (kind => $symptom_kind) : ()),
		(($opts->{'zone'} // '') ? (zone => $opts->{'zone'}) : ()),
		(($mods->{'treatment'} // '') ? (treatment => $mods->{'treatment'}) : ()),
		(($mods->{'treatment_response'} // '') ? (treatment_response => $mods->{'treatment_response'}) : ()),
		trend => $cleared ? 'cleared' : 'better',
	});
	my $appointment = (ref $relief eq 'HASH' && $relief->{'ok'} && ref $relief->{'appointment'} eq 'HASH')
		? $relief->{'appointment'} : undef;
	return {
		ok => 1,
		resolved => [ map { { kind => $_->{'kind'}, zone => $_->{'zone'}, ($_->{'symptom'} ? (symptom => $_->{'symptom'}) : ()) } } @gone ],
		improved => [ map { { kind => $_->{'kind'}, zone => $_->{'zone'}, severity => $_->{'severity'}, ($_->{'symptom'} ? (symptom => $_->{'symptom'}) : ()) } } @improved ],
		experiences => \@kept,
		($appointment ? (feelings => [ $appointment ]) : ()),
	};
}

1;
