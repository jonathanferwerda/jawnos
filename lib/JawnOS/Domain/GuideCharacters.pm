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

sub _guide_character_file {
	my ($id) = @_;
	return File::Spec->catfile($CHARACTER_DIR, "$id.json");
}

sub _guide_character_read {
	my ($id) = @_;
	return undef if !defined $id || $id eq '' || $id eq 'jawn';
	return $GUIDE_CHARACTER_CACHE{$id} if exists $GUIDE_CHARACTER_CACHE{$id};
	my $file = _guide_character_file($id);
	my $data;
	if (-f $file) {
		my $raw = do {
			open my $fh, '<', $file or return ($GUIDE_CHARACTER_CACHE{$id} = undef);
			local $/;
			<$fh>;
		};
		$data = eval { JSON::PP->new->utf8->decode($raw) };
	}
	# A character is only usable when its art is a hash carrying the pieces the
	# template and persona_face.js address by id. A vector character needs a
	# body_path silhouette; a raster character (style "raster", art as <image>
	# layers) does not. Anything else is Jawn.
	my $raster = (ref $data eq 'HASH' && defined $data->{style} && !ref $data->{style}
		&& lc $data->{style} eq 'raster') ? 1 : 0;
	if (ref $data ne 'HASH'
		|| (!$raster && (!defined $data->{body_path} || ref $data->{body_path}
			|| $data->{body_path} !~ /\S/))
		|| ref $data->{clothes} ne 'HASH'
		|| !defined $data->{clothes}{plain} || ref $data->{clothes}{plain}
		|| $data->{clothes}{plain} !~ /\S/) {
		$data = undef;
	}
	$GUIDE_CHARACTER_CACHE{$id} = $data;
	return $data;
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
	my ($id) = @_;
	$id = _guide_character_resolved($id);
	return undef if $id eq 'jawn';
	return _guide_character_read($id);
}

# The character's own voice overlay, or undef for Jawn (the House persona).
sub guide_character_voice {
	my ($id) = @_;
	$id = _guide_character_resolved($id);
	return undef if $id eq 'jawn';
	my $data = _guide_character_read($id);
	return undef unless ref $data eq 'HASH' && ref $data->{voice} eq 'HASH';
	return $data->{voice};
}

# What the character is for, in one short phrase, or '' for Jawn.
sub guide_character_role {
	my ($id) = @_;
	$id = _guide_character_resolved($id);
	return '' if $id eq 'jawn';
	my $data = _guide_character_read($id);
	return '' unless ref $data eq 'HASH' && defined $data->{role} && !ref $data->{role};
	return "$data->{role}";
}

# The template to render for a character: Jawn keeps the original face partial.
sub guide_character_partial {
	my ($id) = @_;
	$id = _guide_character_resolved($id);
	return 'persona/face' if $id eq 'jawn';
	return 'persona/character';
}

1;
