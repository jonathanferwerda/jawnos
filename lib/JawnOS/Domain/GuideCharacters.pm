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
	# template and persona_face.js address by id. Anything else is Jawn.
	if (ref $data ne 'HASH'
		|| !defined $data->{body_path} || ref $data->{body_path}
		|| $data->{body_path} !~ /\S/
		|| ref $data->{clothes} ne 'HASH'
		|| !defined $data->{clothes}{plain} || ref $data->{clothes}{plain}
		|| $data->{clothes}{plain} !~ /\S/) {
		$data = undef;
	}
	$GUIDE_CHARACTER_CACHE{$id} = $data;
	return $data;
}

# The picker list: id and display name for every character the Guide can wear.
sub guide_characters_list {
	return [ map { { id => $_, name => $GUIDE_CHARACTER_NAME{$_} } } @GUIDE_CHARACTER_ORDER ];
}

# A stored value -> a character that can actually be drawn. Unknown ids, and
# characters whose art did not load, become Jawn.
sub guide_character_normalize {
	my ($id) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return 'jawn' if $id eq '' || $id eq 'jawn';
	return $id if $GUIDE_CHARACTER_NAME{$id} && _guide_character_read($id);
	return 'jawn';
}

sub guide_character_name {
	my ($id) = @_;
	$id = guide_character_normalize($id);
	return $GUIDE_CHARACTER_NAME{$id} || 'Jawn';
}

# The art data for a non-Jawn character, or undef for Jawn (whose rig is the
# hand-written face partial). The template reads this as the `character` stash.
sub guide_character_data {
	my ($id) = @_;
	$id = guide_character_normalize($id);
	return undef if $id eq 'jawn';
	return _guide_character_read($id);
}

# The character's own voice overlay, or undef for Jawn (the House persona).
sub guide_character_voice {
	my ($id) = @_;
	$id = guide_character_normalize($id);
	return undef if $id eq 'jawn';
	my $data = _guide_character_read($id);
	return undef unless ref $data eq 'HASH' && ref $data->{voice} eq 'HASH';
	return $data->{voice};
}

# What the character is for, in one short phrase, or '' for Jawn.
sub guide_character_role {
	my ($id) = @_;
	$id = guide_character_normalize($id);
	return '' if $id eq 'jawn';
	my $data = _guide_character_read($id);
	return '' unless ref $data eq 'HASH' && defined $data->{role} && !ref $data->{role};
	return "$data->{role}";
}

# The template to render for a character: Jawn keeps the original face partial.
sub guide_character_partial {
	my ($id) = @_;
	$id = guide_character_normalize($id);
	return 'persona/face' if $id eq 'jawn';
	return 'persona/character';
}

1;
