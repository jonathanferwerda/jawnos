package subs;

# HealthVocabulary: the one vocabulary for a feeling, a body part and a kind.
#
# The Health window validates against Domain::Feel's 46 zones and 13 kinds.
# This module adds the words a person actually uses for them, and the canonical
# emotions the Guide, the semantic index and the body's weather share.
#
# Two rules keep it one source:
#   * a manually added feeling is a pos=feel app; health_emotions() merges every
#     such app on read, so a new word seeds the weather list without an edit;
#   * the static emotion table carries the weather and polarity the stage and
#     the Mood chart use, and the aliases the Guide hears.
#
# The module is pure except for the one bounded settings read in
# health_emotions(); a missing database returns the static list. It never
# writes.
use strict;
use warnings;
use utf8;

# Canonical emotions: the feeling a person names, the weather it makes on the
# stage, the pleasantness the Mood chart gives it, and the words that mean it.
# A word that names a physical state is still an emotion entry when it is how
# the person said they feel ("exhausted", "sick"); the body-map kind is a
# separate match and can accompany it.
my @HEALTH_EMOTIONS = (
	{ id => 'happy',      label => 'Happy',      weather => 'bright', polarity => 80,
		aliases => [qw(happy happiness glad joyful joy cheerful good)] },
	{ id => 'excited',    label => 'Excited',    weather => 'bright', polarity => 82,
		aliases => [qw(excited exciting excitement eager thrilled stoked buzzing)] },
	{ id => 'ecstatic',   label => 'Ecstatic',   weather => 'bright', polarity => 90,
		aliases => [qw(ecstatic elated euphoric overjoyed blissful)] },
	{ id => 'giddy',      label => 'Giddy',      weather => 'bright', polarity => 78,
		aliases => [qw(giddy silly goofy)] },
	{ id => 'proud',      label => 'Proud',      weather => 'bright', polarity => 70,
		aliases => [qw(proud)] },
	{ id => 'grateful',   label => 'Grateful',   weather => 'bright', polarity => 72,
		aliases => [qw(grateful thankful appreciative)] },
	{ id => 'hopeful',    label => 'Hopeful',    weather => 'bright', polarity => 68,
		aliases => [qw(hopeful optimistic)] },
	{ id => 'overwhelmed_with_happiness', label => 'Overwhelmed with happiness', weather => 'bright', polarity => 85,
		aliases => ['overwhelmed with happiness', 'overwhelmed with joy', 'bursting with joy'] },
	{ id => 'calm',       label => 'Calm',       weather => 'calm',   polarity => 62,
		aliases => [qw(calm peaceful relaxed fine okay ok content centered grounded serene steady safe)] },
	{ id => 'relieved',   label => 'Relieved',   weather => 'calm',   polarity => 68,
		aliases => [qw(relieved relief better improved settled comfortable)] },
	{ id => 'tender',     label => 'Tender',     weather => 'tender', polarity => 65,
		aliases => [qw(affectionate loving romantic intimate cuddly)] },
	{ id => 'horny',      label => 'Horny',      weather => 'tender', polarity => 70,
		aliases => [qw(horny aroused sexy lustful passionate turned)] },
	{ id => 'discouraged', label => 'Discouraged', weather => 'low', polarity => 28,
		aliases => [qw(discouraged disheartened dejected down blue unhappy sad low bummed defeated depressed miserable gloomy)] },
	{ id => 'lonely',     label => 'Lonely',     weather => 'low',    polarity => 25,
		aliases => [qw(lonely isolated alone homesick)] },
	{ id => 'disappointed', label => 'Disappointed', weather => 'low', polarity => 30,
		aliases => [qw(disappointed let)] },
	{ id => 'heartbroken', label => 'Heartbroken', weather => 'low',  polarity => 15,
		aliases => [qw(heartbroken grief grieving mourning)] },
	{ id => 'hopeless',   label => 'Hopeless',   weather => 'low',    polarity => 15,
		aliases => [qw(hopeless despair despondent worthless)] },
	{ id => 'withdrawn',  label => 'Withdrawn',  weather => 'low',    polarity => 30,
		aliases => ['withdrawn', 'antisocial', 'unmotivated', 'not up for anything', 'not seeing anyone', 'not seeing anybody'] },
	{ id => 'exhausted',  label => 'Exhausted',  weather => 'tired',  polarity => 30,
		aliases => ['exhausted', 'exhaustion', 'drained', 'worn out', 'spent', 'knackered', 'burnout', 'no energy'] },
	{ id => 'tired',      label => 'Tired',      weather => 'tired',  polarity => 35,
		aliases => [qw(tired sleepy fatigued fatigue weary)] },
	{ id => 'anxious',    label => 'Anxious',    weather => 'anxious', polarity => 32,
		aliases => [qw(anxious anxiety nervous worried worry stressed stress uneasy tense jittery restless)] },
	{ id => 'overwhelmed', label => 'Overwhelmed', weather => 'anxious', polarity => 25,
		aliases => ['overwhelmed', 'panicky', 'panic', 'on edge', 'dreading', 'overloaded'] },
	{ id => 'scared',     label => 'Scared',     weather => 'anxious', polarity => 22,
		aliases => [qw(scared afraid fear fearful frightened)] },
	{ id => 'angry',      label => 'Angry',      weather => 'angry',  polarity => 20,
		aliases => [qw(angry anger mad furious rage livid seething)] },
	{ id => 'irritated',  label => 'Irritated',  weather => 'angry',  polarity => 30,
		aliases => [qw(irritated irritable annoyed frustrated frustration grumpy)] },
	{ id => 'resentful',  label => 'Resentful',  weather => 'angry',  polarity => 28,
		aliases => [qw(resentful bitter)] },
	{ id => 'sick',       label => 'Sick',       weather => 'unwell', polarity => 25,
		aliases => [qw(sick ill unwell queasy nauseous nausea)] },
	{ id => 'dizzy',      label => 'Dizzy',      weather => 'unwell', polarity => 30,
		aliases => [qw(dizzy faint lightheaded)] },
	{ id => 'blurred_vision', label => 'Blurred vision', weather => 'unwell', polarity => 30,
		aliases => ['blurred vision', 'blurry vision', 'vision changes', 'blurred', 'blurry', 'vision is blurry', 'vision is blurred', 'vision blurry'] },
	{ id => 'in_pain',    label => 'In pain',    weather => 'unwell', polarity => 25,
		aliases => [qw(pain painful sore ache aching hurt hurts hurting throbbing)] },
);

# The weather's pleasantness, used when a manually added feeling has no static
# entry and no known word.
my %HEALTH_WEATHER_POLARITY = (
	bright => 78, calm => 62, tender => 65, low => 28,
	anxious => 30, angry => 24, tired => 32, unwell => 28,
);

# The body zones a person names, and the everyday words for them. A generic
# word appears on both sides; a side word in the sentence narrows it in
# health_vocabulary_lookup(). The ids are Domain::Feel's zones.
my %HEALTH_ZONE_WORDS = (
	head => [qw(head noggin cranium scalp)] ,
	face => [qw(face)] ,
	jaw => [qw(jaw chin)] ,
	throat => [qw(throat)] ,
	neck => [qw(neck nape)] ,
	chest => [qw(chest ribcage ribs)] ,
	stomach => [qw(stomach)] ,
	upper_back => ['upper back', 'between the shoulder blades', 'thoracic back'] ,
	lower_back => ['lower back', 'lumbar', 'lumbago'] ,
	abdomen => [qw(abdomen belly tummy)] ,
	buttocks => [qw(buttocks butt rear)] ,
	pelvis => [qw(pelvis groin)] ,
	hip_left => ['left hip'] ,
	hip_right => ['right hip'] ,
	shoulder_left => ['left shoulder'] ,
	shoulder_right => ['right shoulder'] ,
	upper_arm_left => ['left upper arm', 'left arm'] ,
	upper_arm_right => ['right upper arm', 'right arm'] ,
	forearm_left => ['left forearm', 'left arm'] ,
	forearm_right => ['right forearm', 'right arm'] ,
	elbow_left => ['left elbow'] ,
	elbow_right => ['right elbow'] ,
	wrist_left => ['left wrist'] ,
	wrist_right => ['right wrist'] ,
	hand_left => ['left hand', 'left palm', 'left knuckles', 'left knuckle'] ,
	hand_right => ['right hand', 'right palm', 'right knuckles', 'right knuckle'] ,
	finger_left => ['left finger', 'left fingers', 'left knuckles', 'left knuckle'] ,
	finger_right => ['right finger', 'right fingers', 'right knuckles', 'right knuckle'] ,
	thigh_left => ['left thigh'] ,
	thigh_right => ['right thigh'] ,
	knee_left => ['left knee'] ,
	knee_right => ['right knee'] ,
	shin_left => ['left shin', 'left calf'] ,
	shin_right => ['right shin', 'right calf'] ,
	ankle_left => ['left ankle'] ,
	ankle_right => ['right ankle'] ,
	foot_left => ['left foot'] ,
	foot_right => ['right foot'] ,
	toe_left => ['left toe', 'left toes'] ,
	toe_right => ['right toe', 'right toes'] ,
	eye_left => ['left eye', 'left vision'] ,
	eye_right => ['right eye', 'right vision'] ,
	ear_left => ['left ear'] ,
	ear_right => ['right ear'] ,
	mind => [qw(mind mental headspace)] ,
);

# The words with no side. They are added to both sides of a paired zone.
my %HEALTH_ZONE_BOTH = (
	hip => [qw(hip hips)] ,
	shoulder => [qw(shoulder shoulders)] ,
	arm => ['arm', 'arms'] ,
	upper_arm => ['upper arm', 'upper arms'] ,
	forearm => ['forearm', 'forearms'] ,
	elbow => [qw(elbow elbows)] ,
	wrist => [qw(wrist wrists)] ,
	hand => [qw(hand hands palm palms knuckle knuckles)] ,
	finger => [qw(finger fingers knuckle knuckles)] ,
	thigh => [qw(thigh thighs)] ,
	knee => [qw(knee knees)] ,
	shin => [qw(shin shins calf calves)] ,
	ankle => [qw(ankle ankles)] ,
	foot => [qw(foot feet)] ,
	toe => [qw(toe toes)] ,
	eye => [qw(eye eyes vision)] ,
	ear => [qw(ear ears)] ,
	back => ['back'] ,
);

my %HEALTH_ZONE_BOTH_TARGETS = (
	hip => [qw(hip_left hip_right)] ,
	shoulder => [qw(shoulder_left shoulder_right)] ,
	arm => [qw(upper_arm_left upper_arm_right forearm_left forearm_right)] ,
	upper_arm => [qw(upper_arm_left upper_arm_right)] ,
	forearm => [qw(forearm_left forearm_right)] ,
	elbow => [qw(elbow_left elbow_right)] ,
	wrist => [qw(wrist_left wrist_right)] ,
	hand => [qw(hand_left hand_right)] ,
	finger => [qw(finger_left finger_right)] ,
	thigh => [qw(thigh_left thigh_right)] ,
	knee => [qw(knee_left knee_right)] ,
	shin => [qw(shin_left shin_right)] ,
	ankle => [qw(ankle_left ankle_right)] ,
	foot => [qw(foot_left foot_right)] ,
	toe => [qw(toe_left toe_right)] ,
	eye => [qw(eye_left eye_right)] ,
	ear => [qw(ear_left ear_right)] ,
	back => [qw(upper_back lower_back)] ,
);

# A kind names a place without a separate body word: a headache is at the head,
# a sore throat at the throat, and the emotional kinds at the mind. The body
# map needs a zone to glow, so the lookup adds the default when the words name
# none.
my %HEALTH_KIND_DEFAULT_ZONE = (
	headache => 'head',
	sore_throat => 'throat',
	fatigue => 'mind',
	anxiety => 'mind',
	low_mood => 'mind',
	joy => 'mind',
);

# The same for an emotion that names a place: blurred vision is at the eyes.
my %HEALTH_EMOTION_DEFAULT_ZONES = (
	blurred_vision => [qw(eye_left eye_right)],
);
my @HEALTH_KIND_WORDS = (
	[ headache    => ['headache', 'migraine'] ],
	[ sore_throat => ['sore throat', 'throat pain', 'scratchy throat'] ],
	[ cold        => ['cold', 'sniffles', 'runny nose', 'congestion'] ],
	[ flu         => ['flu', 'influenza'] ],
	[ fever       => ['fever', 'temperature', 'chills'] ],
	[ swelling    => [qw(swelling swollen puffy puffiness edema)] ],
	[ numbness    => ['numbness', 'numb', 'tingling', 'pins and needles'] ],
	[ stiffness   => [qw(stiffness stiff tight tightness)] ],
	[ fatigue     => ['fatigue', 'tired', 'exhausted', 'exhaustion', 'worn out', 'no energy', 'drained'] ],
	[ anxiety     => ['anxiety', 'anxious', 'nervous', 'panic', 'panic attack', 'worried', 'stress', 'stressed'] ],
	[ low_mood    => ['low mood', 'depressed', 'depression', 'sad', 'down', 'discouraged', 'hopeless', 'unhappy'] ],
	[ joy         => ['joy', 'happy', 'happiness', 'excited', 'ecstatic', 'giddy', 'elated'] ],
	[ pain        => [qw(pain painful ache aching sore hurt hurts hurting throbbing cramp cramps)] ],
);

# Lowercase, every run of non-letters and non-digits to one space, padded so a
# phrase match is a whole-word match.
my $normal = sub {
	my ($text) = @_;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[^\p{L}\p{N}]+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return ' ' . $s . ' ';
};

my $matches = sub {
	my ($haystack, $phrases) = @_;
	foreach my $phrase ( @{ ref $phrases eq 'ARRAY' ? $phrases : [] } ) {
		my $p = $normal->($phrase);
		next unless length($p) > 2;
		return 1 if index($haystack, $p) >= 0;
	}
	return 0;
};

# The longest matching phrase, in words. A specific phrase beats a generic
# word: "overwhelmed with happiness" is bright, not merely overwhelmed, and
# "sore throat" is a sore throat before it is pain.
my $best = sub {
	my ($haystack, $phrases) = @_;
	my $best = 0;
	foreach my $phrase ( @{ ref $phrases eq 'ARRAY' ? $phrases : [] } ) {
		my $p = $normal->($phrase);
		next unless length($p) > 2;
		next unless index($haystack, $p) >= 0;
		my $words = ($p =~ tr/ //) - 1;
		$best = $words if $words > $best;
	}
	return $best;
};

# Keep only the terms whose match is the most specific in that list.
my $most_specific = sub {
	my ($rows) = @_;
	return [] unless @{$rows};
	my $top = 0;
	foreach my $row ( @{$rows} ) { $top = $row->[1] if $row->[1] > $top; }
	return [ map { $_->[0] } grep { $_->[1] == $top } @{$rows} ];
};

# A weather for a word or slug, from the static aliases. Empty when no word is
# known; the caller then takes a neutral default.
sub health_mood_for_words {
	my ($text) = @_;
	my $hay = $normal->($text);
	return '' unless length($hay) > 2;
	foreach my $emotion (@HEALTH_EMOTIONS) {
		return $emotion->{'weather'} if $matches->($hay, [ $emotion->{'label'}, @{ $emotion->{'aliases'} || [] } ]);
	}
	return '';
}

# The static emotions, plus every feeling the house has filed as pos=feel.
# A manually added feeling gets the same shape as a canonical one; its weather
# comes from the static words, or the neutral calm when nothing is known.
sub health_emotions {
	my @out = map { { %{$_}, aliases => [ @{ $_->{'aliases'} || [] } ], static => 1 } } @HEALTH_EMOTIONS;
	my %seen = map { $_->{'id'} => 1 } @out;
	my $rows = eval {
		&subs::db_query("select distinct app from settings where setting='pos' and value='feel'")->hashes;
	} || [];
	foreach my $row ( @{$rows} ) {
		my $app = $row->{'app'} // '';
		next unless defined $app && $app =~ /^[a-z0-9_]{1,60}$/ && !$seen{$app}++;
		my $weather = health_mood_for_words($app) || 'calm';
		push @out, {
			id => $app,
			label => &subs::format_name($app),
			weather => $weather,
			polarity => $HEALTH_WEATHER_POLARITY{$weather} // 50,
			aliases => [ $app =~ s/_/ /gr ],
			dynamic => 1,
		};
	}
	return \@out;
}

# The zone and kind terms, read from Domain::Feel's closed lists.
sub health_zone_terms {
	my $zones = eval { &subs::health_zone_names() } || {};
	my @out;
	foreach my $zone ( sort keys %{$zones} ) {
		my @aliases = @{ $HEALTH_ZONE_WORDS{$zone} || [] };
		# A side-less word is added to its paired zones.
		foreach my $key ( sort keys %HEALTH_ZONE_BOTH ) {
			next unless grep { $_ eq $zone } @{ $HEALTH_ZONE_BOTH_TARGETS{$key} || [] };
			push @aliases, @{ $HEALTH_ZONE_BOTH{$key} };
		}
		my %seen;
		@aliases = grep { defined && length && !$seen{$_}++ } @aliases;
		push @out, {
			id => $zone, kind_of => 'zone', zone => $zone,
			label => &subs::format_name($zone), aliases => \@aliases,
		};
	}
	return \@out;
}

sub health_kind_terms {
	my $kinds = eval { &subs::health_kind_names() } || {};
	my %words = map { $_->[0] => 1 } @HEALTH_KIND_WORDS;
	my @out;
	foreach my $row ( @HEALTH_KIND_WORDS ) {
		my ($kind, $aliases) = @{$row};
		next unless $kinds->{$kind};
		push @out, {
			id => $kind, kind_of => 'kind', kind => $kind,
			label => &subs::format_name($kind), aliases => [ @{$aliases} ],
		};
	}
	# An unknown kind still gets its own words if it has none above.
	foreach my $kind ( sort keys %{$kinds} ) {
		next if $words{$kind};
		push @out, {
			id => $kind, kind_of => 'kind', kind => $kind,
			label => &subs::format_name($kind), aliases => [ $kind =~ s/_/ /gr ],
		};
	}
	return \@out;
}

sub health_vocabulary_terms {
	my @terms = ( @{ health_zone_terms() }, @{ health_kind_terms() } );
	foreach my $emotion ( @{ health_emotions() } ) {
		push @terms, {
			id => $emotion->{'id'}, kind_of => 'emotion', emotion => $emotion->{'id'},
			label => $emotion->{'label'}, aliases => $emotion->{'aliases'},
			weather => $emotion->{'weather'}, polarity => $emotion->{'polarity'},
			subtype => 'emotional',
		};
	}
	return \@terms;
}

# The terms the words name. Emotions, kinds and zones are separate lists so a
# caller can read the emotion and the body reading from one pass. A side word
# narrows a paired zone; a "low back" is not a low mood.
sub health_vocabulary_lookup {
	my ($text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	# The prompt wants a kind's default place (a headache is at the head); a
	# resolution must not invent one, or "my headache went away" would miss a
	# headache recorded at another zone.
	my $with_defaults = exists $opts->{'defaults'} ? ($opts->{'defaults'} ? 1 : 0) : 1;
	my $hay = $normal->($text);
	my $side = ($hay =~ /\b right \b/) ? 'right' : (($hay =~ /\b left \b/) ? 'left' : '');
	my $low_back = $hay =~ /\b low back \b/ ? 1 : 0;
	my (@emotions, @kinds, @zones);
	foreach my $term ( @{ health_zone_terms() } ) {
		my $score = $best->($hay, [ $term->{'label'}, @{ $term->{'aliases'} || [] } ]);
		next unless $score;
		my $zone = $term->{'zone'} // '';
		next if $side && $zone =~ /_(left|right)$/ && $zone !~ /_$side$/;
		push @zones, [ $term, $score ];
	}
	foreach my $term ( @{ health_kind_terms() } ) {
		next if $low_back && ($term->{'kind'} // '') eq 'low_mood';
		my $score = $best->($hay, [ $term->{'label'}, @{ $term->{'aliases'} || [] } ]);
		next unless $score;
		push @kinds, [ $term, $score ];
	}
	foreach my $emotion ( @{ health_emotions() } ) {
		next if $low_back && $emotion->{'id'} eq 'discouraged' && $hay !~ /\b discouraged \b/;
		my $score = $best->($hay, [ $emotion->{'label'}, @{ $emotion->{'aliases'} || [] } ]);
		next unless $score;
		push @emotions, [ $emotion, $score ];
	}
	my $emotion_terms = $most_specific->(\@emotions);
	my $kind_terms = $most_specific->(\@kinds);
	my $zone_terms = $most_specific->(\@zones);
	if ($with_defaults && !@{$zone_terms}) {
		my %by_zone = map { $_->{'zone'} => $_ } @{ health_zone_terms() };
		foreach my $term ( @{$kind_terms} ) {
			my $zone = $HEALTH_KIND_DEFAULT_ZONE{ $term->{'kind'} // '' };
			push @{$zone_terms}, $by_zone{$zone} if $zone && $by_zone{$zone};
		}
		foreach my $emotion ( @{$emotion_terms} ) {
			foreach my $zone ( @{ $HEALTH_EMOTION_DEFAULT_ZONES{ $emotion->{'id'} // '' } || [] } ) {
				push @{$zone_terms}, $by_zone{$zone} if $by_zone{$zone};
			}
		}
		my %seen;
		@{$zone_terms} = grep { $seen{ $_->{'zone'} }++ ? 0 : 1 } @{$zone_terms};
	}
	return {
		emotions => $emotion_terms,
		kinds    => $kind_terms,
		zones    => $zone_terms,
	};
}

# The line a Guide or voice prompt carries: the canonical reading of the words.
# Empty when the words name none of the vocabulary.
sub health_vocabulary_prompt {
	my ($text) = @_;
	my $hit = health_vocabulary_lookup($text);
	my @lines;
	my $emotions = $hit->{'emotions'} || [];
	if (@{$emotions}) {
		my @bits = map {
			'"' . $_->{'id'} . '" (' . ($_->{'weather'} // 'calm')
				. ', polarity ' . ($_->{'polarity'} // 50) . ')'
		} @{$emotions};
		push @lines, 'HEALTH VOCABULARY: the words name the feeling ' . join(' or ', @bits) . '.';
	}
	my $kinds = $hit->{'kinds'} || [];
	if (@{$kinds}) {
		push @lines, 'HEALTH VOCABULARY: the kind is ' . join(' or ', map { '"' . $_->{'kind'} . '"' } @{$kinds}) . '.';
	}
	my $zones = $hit->{'zones'} || [];
	if (@{$zones}) {
		push @lines, 'HEALTH VOCABULARY: the body zone is ' . join(' or ', map { '"' . $_->{'zone'} . '"' } @{$zones}) . '.';
	}
	return join("\n", @lines);
}

1;
