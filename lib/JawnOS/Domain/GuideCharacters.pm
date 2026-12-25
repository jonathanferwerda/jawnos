package subs;

# The Guide's cast. Jawn is the House persona and keeps his own rig
# (templates/persona/face.html.ep). Every other character is a data file in
# lib/JawnOS/Domain/Characters/: the same rig (body path, mouth, eyes, arms and
# outfit groups) with its own silhouette, palette, face details and clothes, so
# persona_face.js animates all of them with the one engine. A missing or broken
# file falls back to Jawn rather than blanking the Guide.
#
# The JSON shape is documented in docs/guide-characters.md; scripts/
# guide_character_check.pl renders one and refuses a file that cannot animate.

use strict;
use warnings;
use File::Basename qw(dirname);
use File::Spec;
use JSON::PP ();

my $CHARACTER_DIR = File::Spec->catdir(dirname(__FILE__), 'Characters');

# Order is the picker order: Jawn first, then the rest of the make-believe cast.
my @GUIDE_CHARACTER_ORDER = qw(jawn froggoli shrobbes pillow president sun strawbeery leonard appetite_advocate alien canary squirrelly madam_withdrawal doctor scarapy lilys_boyfriend disoriented_cat);

my %GUIDE_CHARACTER_NAME = (
	jawn              => 'Jawn',
	froggoli          => 'Froggoli',
	shrobbes          => 'Shrobbes',
	pillow            => 'Pillow',
	president         => 'Mr. President',
	sun               => 'Mr. Sun',
	strawbeery        => 'Strawbeery',
	leonard           => 'Leo-nard',
	appetite_advocate => 'Appetite Advocate',
	alien             => 'Alien',
	canary            => 'Canary',
	squirrelly        => 'Squirrelly',
	madam_withdrawal  => 'Madam Withdrawal',
	doctor            => 'The Doctor',
	scarapy           => 'Scarapy',
	lilys_boyfriend   => 'Lily\'s boyfriend',
	disoriented_cat   => 'Disoriented Cat',
);

my %GUIDE_CHARACTER_CACHE;

# The three looks the Guide can wear, in ascending order of paint:
# cartoon is the original flat vector rigs; semi-realistic is the
# painted raster cast; realistic is the most modelled painting set,
# which only Strawbeery has so far. Each style's art lives in its own
# directory (cartoon in Characters/, the others in
# Characters/<style>/<id>.json; Jawn's semi-realistic template is the
# raster face that shipped as his only face before the vector cartoon
# was restored, and he has no realistic template). A character whose
# art for the chosen style has not been painted yet falls back down
# the tiers to the richest painting it does have, so choosing a style
# never blanks the Guide.
my @GUIDE_CHARACTER_STYLES = qw(cartoon semi-realistic realistic);
my %GUIDE_CHARACTER_STYLE_NAME = (
	cartoon => 'Cartoon',
	'semi-realistic' => 'Semi-realistic',
	realistic => 'Realistic',
);

# The tiers below a style, richest first: the fallback chain a missing
# painting walks down (realistic -> semi-realistic -> cartoon).
sub _guide_character_style_fallbacks {
	my ($style) = @_;
	return ('semi-realistic', 'cartoon') if $style eq 'realistic';
	return ('cartoon') if $style eq 'semi-realistic';
	return ();
}

sub guide_character_style_normalize {
	my ($value) = @_;
	$value = '' unless defined $value && !ref $value;
	$value =~ s/^\s+|\s+$//g;
	$value = lc $value;
	return $value if $GUIDE_CHARACTER_STYLE_NAME{$value};
	return 'cartoon';
}

sub guide_character_styles_list {
	return [ map { { id => $_, name => $GUIDE_CHARACTER_STYLE_NAME{$_} } } @GUIDE_CHARACTER_STYLES ];
}

# The house-wide style setting (Health -> Guide -> Character style). Reading
# the setting is guarded: outside the manager (tests, tools) the default
# cartoon look answers.
sub guide_character_style {
	my ($value) = @_;
	if (!defined $value) {
		$value = eval { &subs::guide_character_setting('guide_character_style') };
	}
	return guide_character_style_normalize($value);
}

sub _guide_character_file {
	my ($id, $style) = @_;
	$style = guide_character_style_normalize($style);
	my $dir = $style eq 'cartoon' ? $CHARACTER_DIR : File::Spec->catdir($CHARACTER_DIR, $style);
	return File::Spec->catfile($dir, "$id.json");
}

# One art file, read and validated for the requested style only (no fallback).
sub _guide_character_read_file {
	my ($id, $style) = @_;
	my $file = _guide_character_file($id, $style);
	return undef unless -f $file;
	my $raw = do {
		open my $fh, '<', $file or return undef;
		local $/;
		<$fh>;
	};
	my $data = eval { JSON::PP->new->utf8->decode($raw) };
	# A character is only usable when its art is a hash carrying the pieces the
	# template and persona_face.js address by id. A vector character needs a
	# body_path silhouette; a raster character (style "raster", art as <image>
	# layers) does not. Anything else is unusable.
	my $raster = (ref $data eq 'HASH' && defined $data->{style} && !ref $data->{style}
		&& lc $data->{style} eq 'raster') ? 1 : 0;
	if (ref $data ne 'HASH'
		|| (!$raster && (!defined $data->{body_path} || ref $data->{body_path}
			|| $data->{body_path} !~ /\S/))
		|| ref $data->{clothes} ne 'HASH'
		|| !defined $data->{clothes}{plain} || ref $data->{clothes}{plain}
		|| $data->{clothes}{plain} !~ /\S/) {
		return undef;
	}
	return $data;
}

sub _guide_character_read {
	my ($id, $style) = @_;
	return undef if !defined $id || $id eq '' || $id eq 'jawn';
	$style = defined $style ? guide_character_style_normalize($style) : guide_character_style();
	my $key = "$style|$id";
	return $GUIDE_CHARACTER_CACHE{$key} if exists $GUIDE_CHARACTER_CACHE{$key};
	my $data = _guide_character_read_file($id, $style);
	# No art in this style yet: the next tier down stands in for it.
	for my $fallback (_guide_character_style_fallbacks($style)) {
		last if defined $data;
		$data = _guide_character_read_file($id, $fallback);
	}
	$GUIDE_CHARACTER_CACHE{$key} = $data;
	return $data;
}

sub _guide_character_template_file {
	my ($name) = @_;
	# $CHARACTER_DIR is lib/JawnOS/Domain/Characters; the templates tree is
	# four levels up, and $name already carries its persona/ prefix.
	return File::Spec->catfile($CHARACTER_DIR, '..', '..', '..', '..', 'templates', "$name.html.ep");
}

# Which art style a character actually wears right now: the requested style
# when its art exists, otherwise cartoon. The picker and the reply report the
# requested style; this tells a caller what was really drawn.
sub guide_character_style_effective {
	my ($id, $style) = @_;
	$style = defined $style ? guide_character_style_normalize($style) : guide_character_style();
	my $resolved = _guide_character_resolved($id);
	for my $tier ($style, _guide_character_style_fallbacks($style)) {
		if ($resolved eq 'jawn') {
			return $tier if $tier eq 'cartoon';
			my $file_tier = $tier =~ tr/-/_/r;
			return $tier if -f _guide_character_template_file("persona/face_$file_tier");
		}
		elsif (defined _guide_character_read_file($resolved, $tier)) {
			return $tier;
		}
	}
	return 'cartoon';
}

# Whether a character has semi-realistic art of its own, so the style
# picker only appears where switching it changes the painting.
# Shuffle answers for the character its current slot resolves to.
sub guide_character_has_semi {
	my ($id) = @_;
	my $resolved = _guide_character_resolved($id);
	if ($resolved eq 'jawn') {
		return -f _guide_character_template_file('persona/face_semi_realistic') ? 1 : 0;
	}
	return defined _guide_character_read_file($resolved, 'semi-realistic') ? 1 : 0;
}

# Whether a character has realistic art of its own (Strawbeery, so far).
sub guide_character_has_realistic {
	my ($id) = @_;
	my $resolved = _guide_character_resolved($id);
	if ($resolved eq 'jawn') {
		return -f _guide_character_template_file('persona/face_realistic') ? 1 : 0;
	}
	return defined _guide_character_read_file($resolved, 'realistic') ? 1 : 0;
}

# The picker list: id and display name for every character the Guide can wear,
# plus Shuffle last: not a character but a promise to change on a cadence.
sub guide_characters_list {
	return [ map({ { id => $_, name => $GUIDE_CHARACTER_NAME{$_} } } @GUIDE_CHARACTER_ORDER),
		{ id => 'shuffle', name => 'Shuffle' } ];
}

# How often Shuffle changes character, in minutes: a closed set from five
# minutes to a day, twelve hours by default (the original Shuffle cadence,
# so an untouched setting behaves exactly as Shuffle always has).
my @GUIDE_SHUFFLE_MINUTES = (5, 10, 15, 20, 30, 45, 60, 90, 120, 180, 240, 360, 480, 720, 960, 1200, 1440);

sub guide_character_shuffle_minutes_normalize {
	my ($value) = @_;
	$value = '' unless defined $value && !ref $value;
	$value =~ s/^\s+|\s+$//g;
	return 0 + $value if $value =~ /\A\d+\z/ && grep { $_ == $value } @GUIDE_SHUFFLE_MINUTES;
	return 720;
}

sub guide_character_shuffle_minutes_list {
	return [ map {{
		id => $_ + 0,
		name => $_ < 60 ? "$_ minutes"
			: $_ == 60 ? '1 hour'
			: $_ % 60 == 0 ? ($_ / 60) . ' hours'
			: "$_ minutes"
	} } @GUIDE_SHUFFLE_MINUTES ];
}

# The theatre a character change plays (persona_face.js owns the effects).
# Shuffle rotates them by slot; None swaps straight away; any other name is
# that one effect every time. The relocation checkbox below reuses the same
# choice for a move across the glass.
my @GUIDE_CHARACTER_TRANSITIONS = qw(poof door shrink features twirl bubbles transporter);
my %GUIDE_CHARACTER_TRANSITION_NAME = (
	shuffle => 'Shuffle',
	none => 'None',
	poof => 'Poof',
	door => 'Door',
	shrink => 'Shrink',
	features => 'Features',
	twirl => 'Twirl',
	bubbles => 'Bubbles',
	transporter => 'Transporter',
);

sub guide_character_transition_normalize {
	my ($value) = @_;
	$value = '' unless defined $value && !ref $value;
	$value =~ s/^\s+|\s+$//g;
	$value = lc $value;
	return $value if $GUIDE_CHARACTER_TRANSITION_NAME{$value};
	return 'shuffle';
}

sub guide_character_transitions_list {
	return [
		{ id => 'shuffle', name => $GUIDE_CHARACTER_TRANSITION_NAME{shuffle} },
		{ id => 'none', name => $GUIDE_CHARACTER_TRANSITION_NAME{none} },
		map { { id => $_, name => $GUIDE_CHARACTER_TRANSITION_NAME{$_} } } @GUIDE_CHARACTER_TRANSITIONS,
	];
}

# House-wide, like the character choice: the stored transition, or Shuffle
# when no row exists yet (the original rotation).
sub guide_character_transition {
	my ($value) = @_;
	if (!defined $value) {
		$value = eval { &subs::guide_character_setting('guide_character_transition') };
	}
	return guide_character_transition_normalize($value);
}

# Which effect Shuffle plays in this slot: the same deterministic rotation
# persona_face.js used before the picker existed, now shared by every surface.
sub guide_character_transition_for_slot {
	my ($slot) = @_;
	$slot = 0 + ($slot || 0);
	my $i = int($slot) % scalar @GUIDE_CHARACTER_TRANSITIONS;
	$i += scalar @GUIDE_CHARACTER_TRANSITIONS if $i < 0;
	return $GUIDE_CHARACTER_TRANSITIONS[$i];
}

# Resolve the stored transition for a slot or a manual swap count: Shuffle
# rotates, None means no theatre, a named effect is itself.
sub guide_character_transition_effect {
	my ($slot, $choice) = @_;
	$choice = guide_character_transition() unless defined $choice && length $choice;
	$choice = guide_character_transition_normalize($choice);
	return guide_character_transition_for_slot($slot) if $choice eq 'shuffle';
	return 'none' if $choice eq 'none';
	return $choice;
}

sub guide_character_relocate_transition_normalize {
	my ($value) = @_;
	return 0 unless defined $value && !ref $value;
	$value = lc $value;
	return ($value eq '1' || $value eq 'on' || $value eq 'true' || $value eq 'yes') ? 1 : 0;
}

# The floating Guide's move transition: glide (0, the original motion) or
# play the chosen transition out at the old spot and in at the new one (1).
sub guide_character_relocate_transition {
	my ($value) = @_;
	if (!defined $value) {
		$value = eval { &subs::guide_character_setting('guide_character_relocate_transition') };
	}
	return guide_character_relocate_transition_normalize($value);
}

# One Guide character setting, house-wide first and this machine's row as
# the fallback. The picker writes house-wide now, but a machine that chose
# Shuffle or a cadence before that split kept the choice on its own row; without
# the fallback the manager reads no house row and quietly falls back to Jawn.
sub guide_character_setting {
	my ($name) = @_;
	$name = 'guide_character' unless defined $name && length $name;
	my $value = eval { &subs::setting_grabber({ app => 'health', setting => $name, device => 'all' }) };
	$value = eval { &subs::setting_grabber({ app => 'health', setting => $name }) }
		unless defined $value && !ref $value && length $value;
	return $value;
}

# The stored Shuffle cadence (house-wide, like the character choice), or
# the twelve-hour default when no setting row exists yet. Reading the
# setting is guarded: outside the manager (tests, tools) there is none.
sub guide_character_shuffle_minutes {
	my $raw = &guide_character_setting('guide_character_shuffle_minutes');
	return guide_character_shuffle_minutes_normalize($raw);
}

# The character Shuffle wears in this slot: the cast order indexed by the
# UTC slot of the chosen length (twelve hours unless a cadence is given),
# so every surface and device agrees on the same character in the same
# slot with nothing stored. Jawn is in the pool like everyone else.
sub guide_character_shuffle_id {
	my ($minutes) = @_;
	$minutes = guide_character_shuffle_minutes_normalize(
		defined $minutes ? $minutes : guide_character_shuffle_minutes());
	my $slot = int(time() / ($minutes * 60));
	return $GUIDE_CHARACTER_ORDER[$slot % scalar @GUIDE_CHARACTER_ORDER];
}

# A stored value -> a character that can actually be drawn. Unknown ids, and
# characters whose art did not load, become Jawn. Shuffle is kept as itself
# here (the picker must show it selected); _guide_character_resolved turns
# it into this slot's character for drawing and speaking.
sub guide_character_normalize {
	my ($id) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return 'jawn' if $id eq '' || $id eq 'jawn';
	return 'shuffle' if $id eq 'shuffle';
	return $id if $GUIDE_CHARACTER_NAME{$id} && _guide_character_read($id);
	return 'jawn';
}

sub _guide_character_resolved {
	my ($id) = @_;
	$id = guide_character_normalize($id);
	return guide_character_shuffle_id() if $id eq 'shuffle';
	return $id;
}

sub guide_character_name {
	my ($id) = @_;
	$id = _guide_character_resolved($id);
	return $GUIDE_CHARACTER_NAME{$id} || 'Jawn';
}

# The art data for a non-Jawn character, or undef for Jawn (whose rig is the
# hand-written face partial). The template reads this as the `character` stash.
sub guide_character_data {
	my ($id, $style) = @_;
	$id = _guide_character_resolved($id);
	return undef if $id eq 'jawn';
	return _guide_character_read($id, defined $style ? $style : guide_character_style());
}

# The character's own voice overlay, or undef for Jawn (the House persona).
sub guide_character_voice {
	my ($id) = @_;
	$id = _guide_character_resolved($id);
	return undef if $id eq 'jawn';
	my $data = _guide_character_read($id, 'cartoon');
	return undef unless ref $data eq 'HASH' && ref $data->{voice} eq 'HASH';
	return $data->{voice};
}

# A character's work profile for the peasantry model resolver: a tracked
# 1..5 score per strength derived from the character's own role and temperament
# (no model ids live in the character JSON). Every character answers one.
sub guide_character_work_profile {
	my ($id) = @_;
	$id = _guide_character_resolved($id);
	my $data = _guide_character_read($id, 'cartoon');
	$data = {} unless ref $data eq 'HASH';
	my $role = (defined $data->{'role'} && !ref $data->{'role'}) ? "$data->{'role'}" : '';
	my $temp = (ref $data->{'voice'} eq 'HASH' && defined $data->{'voice'}{'temperament'} && !ref $data->{'voice'}{'temperament'})
		? "$data->{'voice'}{'temperament'}" : '';
	return {} unless length $role || length $temp;
	my $text = lc "$role $temp";
	my $score = sub {
		my ($base, $plus, $minus) = @_;
		my $v = $base;
		for my $re (@$plus) { $v++ if $text =~ $re; }
		for my $re (@$minus) { $v-- if $text =~ $re; }
		return $v < 1 ? 1 : $v > 5 ? 5 : $v;
	};
	my %profile = (
		reasoning => $score->(3,
			[qr/precis|methodical|decisive|observ|curious|question|record|plan|careful|remember|solve\b/],
			[qr/simple|plain|short|bounce|wobbl/]),
		speed => $score->(3,
			[qr/quick|bright|eager|burst|now\b|errand|reminder|short|bounce|small/],
			[qr/slow|unhurried|soft|quiet|sprawl|rest\b|long pause|deliberate|wander/]),
		tools => $score->(3,
			[qr/store|supplies|where things|lost|spare|errand|reminder|grocery|meal|check-up|appointment|record|route|corner/],
			[qr/rest\b|sleep|nap|quiet|withdraw|glad|company/]),
		context => $score->(3,
			[qr/record|appointment|house|store|supplies|methodical|precise|detail|history|decisions/],
			[qr/short|brief|simple|plain/]),
		vision => $score->(2,
			[qr/notic|observ|seeing|outside|sunny|bright|wobbl|route|corner|question/],
			[qr/rest\b|sleep|nap|quiet|withdraw/]),
		cost => $score->(2,
			[qr/rest\b|slow|quiet|plain|gentle|unhurried|withdraw|small/],
			[qr/eager|quick|three|busy|everything|bright/]),
	);
	return { character => $id, name => guide_character_name($id), role => $role, temperament => substr($temp, 0, 240), %profile };
}

# What the character is for, in one short phrase, or '' for Jawn.
sub guide_character_role {
	my ($id) = @_;
	$id = _guide_character_resolved($id);
	return '' if $id eq 'jawn';
	my $data = _guide_character_read($id, 'cartoon');
	return '' unless ref $data eq 'HASH' && defined $data->{role} && !ref $data->{role};
	return "$data->{role}";
}

# The transparent padding inside the 200x240 rig, as fractions of width and
# height eaten from each side by the painted figure: [left, top, right,
# bottom] from the alpha-bbox union of the character's decor and clothes
# layers (its `frame_inset` data row; Jawn's hand-written face layers measured
# the same way). The companions clamp by the visible figure, not the box, so
# the box and its listening ring may cross the glass edge by exactly this
# much and the painted character can stand right at the edge. Undef when a
# data file carries no usable row.
my %GUIDE_CHARACTER_JAWN_FRAME_INSET = (
	left => 0.0900, top => 0.0167, right => 0.0900, bottom => 0.0167,
);

my %GUIDE_CHARACTER_JAWN_SEMI_FRAME_INSET = (
	left => 0.0550, top => 0.0167, right => 0.0233, bottom => 0.0208,
);

sub guide_character_frame_inset {
	my ($id, $style) = @_;
	$id = _guide_character_resolved($id);
	if ($id eq 'jawn') {
		my $wanted = defined $style ? guide_character_style_normalize($style) : guide_character_style();
		return { %GUIDE_CHARACTER_JAWN_SEMI_FRAME_INSET }
			if $wanted eq 'semi-realistic' && -f _guide_character_template_file('persona/face_semi_realistic');
		return { %GUIDE_CHARACTER_JAWN_FRAME_INSET };
	}
	my $data = _guide_character_read($id, defined $style ? $style : guide_character_style());
	return undef unless ref $data eq 'HASH' && ref $data->{frame_inset} eq 'ARRAY'
		&& @{$data->{frame_inset}} == 4;
	my @keys = qw(left top right bottom);
	my %inset;
	for my $i (0 .. 3) {
		my $v = $data->{frame_inset}[$i];
		return undef unless defined $v && !ref $v && $v =~ /\A[0-9.]*\z/ && $v >= 0 && $v <= 0.5;
		$inset{$keys[$i]} = $v + 0.0;
	}
	return \%inset;
}

# The template to render for a character: Jawn keeps his hand-written
# face partials (vector cartoon, or the raster semi-realistic one when
# that template exists); every data character, either style, renders
# through persona/character with its style's art data.
sub guide_character_partial {
	my ($id, $style) = @_;
	my $resolved = _guide_character_resolved($id);
	return 'persona/character' if $resolved ne 'jawn';
	$style = defined $style ? guide_character_style_normalize($style) : guide_character_style();
	return 'persona/face' if $style eq 'cartoon';
	return -f _guide_character_template_file('persona/face_semi_realistic')
		? 'persona/face_semi_realistic' : 'persona/face';
}

1;
