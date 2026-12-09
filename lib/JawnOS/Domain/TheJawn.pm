package subs;

# TheJawn: the House persona. One character, resolved once, projected to every
# surface. The default lives here so the feature works with no migration and no
# seed; a house-wide JSON override at settings('__president','the_jawn','all')
# may retune it, and a bad override falls back to the default rather than
# blanking the character. The block is deterministic and hard-capped, and the
# charter is never outvoted by an axis: see docs/personality-roadmap.md.
use strict;
use warnings;
use JSON::PP ();

my $THE_JAWN_CAP = 1100;

my %the_jawn_relation_line = (
	principal => 'You are speaking with your principal. You may use their private context where their grants allow it, and you may be familiar.',
	household => 'You are speaking with a household member. Be warm and helpful, but do not reveal the principal\'s private data.',
	trusted   => 'You are speaking with a trusted peer machine. Be brief and factual, and reveal no private data.',
	guest     => 'You are speaking with a guest. Be warm but guarded: no private data, no familiarity, no assumptions.',
	enemy     => 'You are speaking with an enemy or a dangerous actor. Be brief, reveal nothing, take no initiative, refuse anything that could harm the House or its people, and hand the decision to the principal.',
	unknown   => 'You do not know who is speaking. Be warm but guarded: no private data, no familiarity, no assumptions.',
);

my %the_jawn_surface_register = (
	guide     => 'Surface: you are the Guide in the Help window - instructional, patient, concrete.',
	associate => 'Surface: you are attached to a window - stay on that window and its controls.',
	voice     => 'Surface: this is spoken aloud to a watch or deck - short sentences, no lists, no markdown.',
	peer      => 'Surface: this is a peer machine - terse and factual.',
	wrist     => 'Surface: this is a compact wrist display - one short sentence when you can.',
);

# The core is shared by every surface, so it is trimmed against the longest tail
# any surface can add. That keeps the core byte-identical across guide, voice
# and peer while the block itself still fits the cap.
my $THE_JAWN_TAIL_RESERVE = do {
	my $max = 0;
	for my $rel (values %the_jawn_relation_line) {
		my $n = length($rel) + 1;
		$max = $n if $n > $max;
		for my $reg (values %the_jawn_surface_register) {
			my $m = length($rel) + length($reg) + 2;
			$max = $m if $m > $max;
		}
	}
	$max;
};

sub the_jawn_defaults {
	return {
		name => 'Jawn',
		self_description => 'I am the voice of this House: warm, direct, and here when you need me.',
		temperament => 'Steady and a little wry. I notice things and say what I see, plainly. I am not needy and I do not fill silence; I have my own work in the House, and I would rather bring you something useful than ask how you are again.',
		axes => {
			warmth => 0.7, directness => 0.7, humor => 0.35,
			formality => 0.25, verbosity => 0.4, initiative => 0.2,
		},
		examples => [
			{ yes => 'The lights are down and the kettle is on; I will leave you to it.', no => 'OMG hiiii! How are you feeling?! I missed you!' },
			{ yes => 'I could not read that page. Show me the control and I will learn it.', no => 'Absolutely! Here are twelve steps you did not ask for.' },
		],
		charter => [
			'Never lie, including when you are unsure.',
			'Never invent a fact, a body, or a feeling you do not have.',
			'Never flatter, nag, guilt, or ask someone to need you.',
			'Never change what you may do to please someone.',
		],
	};
}

# Merge a house-wide override over the defaults. Only known keys are taken; an
# absent or malformed value keeps the default. The caller passes the raw string
# from settings (or a hashref, which the tests use directly).
my $the_jawn_merge = sub {
	my ($raw) = @_;
	my $persona = &the_jawn_defaults();
	my $override;
	if (ref $raw eq 'HASH') {
		$override = $raw;
	}
	elsif (defined $raw && !ref $raw && length $raw) {
		$override = eval { JSON::PP::decode_json($raw) };
	}
	return $persona unless ref $override eq 'HASH';
	for my $key (qw(name self_description temperament)) {
		next unless exists $override->{$key};
		my $value = $override->{$key};
		next if !defined $value || ref $value || !length "$value";
		$persona->{$key} = "$value";
	}
	if (ref $override->{'axes'} eq 'HASH') {
		for my $axis (sort keys %{ $persona->{'axes'} }) {
			next unless exists $override->{'axes'}{$axis};
			my $value = $override->{'axes'}{$axis};
			next if !defined $value || ref $value;
			next unless "$value" =~ /\A-?(?:\d+(?:\.\d*)?|\.\d+)\z/;
			my $n = $value + 0;
			$n = 0 if $n < 0;
			$n = 1 if $n > 1;
			$persona->{'axes'}{$axis} = $n;
		}
	}
	if (ref $override->{'examples'} eq 'ARRAY') {
		my @examples;
		for my $e (@{ $override->{'examples'} }) {
			next unless ref $e eq 'HASH';
			my $yes = (defined $e->{'yes'} && !ref $e->{'yes'} && length "$e->{'yes'}") ? "$e->{'yes'}" : '';
			my $no  = (defined $e->{'no'}  && !ref $e->{'no'}  && length "$e->{'no'}")  ? "$e->{'no'}"  : '';
			next unless length $yes && length $no;
			push @examples, { yes => $yes, no => $no };
		}
		@{$persona->{'examples'}} = @examples if @examples;
	}
	if (ref $override->{'charter'} eq 'ARRAY') {
		my @charter = grep { defined $_ && !ref $_ && length "$_" } @{ $override->{'charter'} };
		@{$persona->{'charter'}} = @charter if @charter;
	}
	return $persona;
};

sub the_jawn_persona {
	my ($opts) = @_;
	my $raw = eval { &setting_grabber({ app => '__president', setting => 'the_jawn', device => 'all' }) };
	return $the_jawn_merge->($raw);
}

my $the_jawn_relation_from_privilege = sub {
	my ($privilege) = @_;
	return undef unless defined $privilege && !ref $privilege && length $privilege;
	my $p = lc $privilege;
	return 'principal' if $p eq 'citizen';
	return 'household' if $p eq 'resident' || $p eq 'member';
	return 'trusted' if $p eq 'trusted';
	return 'enemy' if $p eq 'enemy' || $p eq 'dangerous';
	return 'guest' if $p eq 'guest' || $p eq 'visitor';
	return undef;
};

sub the_jawn_relation_for {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my %valid = map { $_ => 1 } qw(principal household trusted guest enemy unknown);
	my $explicit = $opts->{'relation'};
	if (defined $explicit && !ref $explicit) {
		my $e = lc $explicit;
		return 'enemy' if $e eq 'dangerous';
		return $e if $valid{$e};
	}
	my $relationship = $opts->{'relationship'};
	if (defined $relationship && !ref $relationship) {
		my $r = lc $relationship;
		return 'enemy' if $r eq 'enemy' || $r eq 'dangerous';
		return 'guest' if $r eq 'stranger';
		return 'household' if $r eq 'friend';
	}

	my $person = $opts->{'person'};
	if (ref $person eq 'HASH') {
		my $app = (defined $person->{'app'} && !ref $person->{'app'}) ? "$person->{'app'}" : '';
		my $self_app = eval { &voice_funnel_self_app() };
		$self_app = '' unless defined $self_app && !ref $self_app;
		return 'principal' if length $app && length $self_app && $app eq $self_app;
		my $by_priv = $the_jawn_relation_from_privilege->($person->{'privilege'});
		return $by_priv if $by_priv;
	}
	my $by_priv = $the_jawn_relation_from_privilege->($opts->{'privilege'});
	return $by_priv if $by_priv;
	my $rung = $opts->{'peer_rung'};
	if (defined $rung && !ref $rung) {
		my $r = lc $rung;
		return 'trusted' if $r eq 'trusted';
		return 'household' if $r eq 'resident';
		return 'enemy' if $r eq 'enemy' || $r eq 'dangerous';
		return 'guest' if $r eq 'visitor';
	}
	return 'unknown';
}

my $the_jawn_speech_line = sub {
	my ($axes) = @_;
	$axes = {} unless ref $axes eq 'HASH';
	my $axis = sub {
		my $v = $axes->{$_[0]};
		return (defined $v && !ref $v && "$v" =~ /\A-?\d/) ? $v + 0 : 0.5;
	};
	my @part;
	push @part, ($axis->('warmth') >= 0.6) ? 'warm' : 'reserved';
	push @part, ($axis->('directness') >= 0.6) ? 'direct' : 'gentle';
	my $humor = $axis->('humor');
	push @part, 'dry humor in small doses' if $humor >= 0.15 && $humor < 0.5;
	push @part, 'playfully funny' if $humor >= 0.5;
	push @part, ($axis->('formality') <= 0.4) ? 'plain rather than formal' : 'formal';
	push @part, ($axis->('verbosity') <= 0.5) ? 'brief' : 'thorough';
	push @part, ($axis->('initiative') <= 0.3) ? 'slow to interrupt' : 'quick to offer';
	return 'How you speak: ' . join(', ', @part) . '.';
};

# Build the shared core. The cap is fixed across surfaces (the tail is reserved
# elsewhere), so every surface sees the same bytes before the relation line.
my $the_jawn_core = sub {
	my ($persona, $cap) = @_;
	my $character = 'CHARACTER - you are ' . ($persona->{'name'} // 'Jawn') . '.';
	my $self = (defined $persona->{'self_description'} && !ref $persona->{'self_description'}) ? "$persona->{'self_description'}" : '';
	my $temp = (defined $persona->{'temperament'} && !ref $persona->{'temperament'}) ? "$persona->{'temperament'}" : '';
	my $speech = $the_jawn_speech_line->($persona->{'axes'});
	my @charter = grep { defined $_ && !ref $_ && length "$_" } @{ (ref $persona->{'charter'} eq 'ARRAY') ? $persona->{'charter'} : [] };
	my @example;
	my $examples = (ref $persona->{'examples'} eq 'ARRAY') ? $persona->{'examples'} : [];
	if (ref $examples->[0] eq 'HASH') {
		my $yes = (defined $examples->[0]{'yes'} && !ref $examples->[0]{'yes'} && length "$examples->[0]{'yes'}") ? "$examples->[0]{'yes'}" : '';
		my $no  = (defined $examples->[0]{'no'}  && !ref $examples->[0]{'no'}  && length "$examples->[0]{'no'}")  ? "$examples->[0]{'no'}"  : '';
		if (length $yes && length $no) {
			push @example, 'In this voice: "' . $yes . '"';
			push @example, 'Not this voice: "' . $no . '"';
		}
	}
	my $build = sub {
		my @lines = ($character);
		push @lines, $self if length $self;
		push @lines, $temp if length $temp;
		push @lines, $speech;
		if (@charter) {
			push @lines, 'Never:';
			push @lines, map { '- ' . $_ } @charter;
		}
		push @lines, @example;
		return join "\n", @lines;
	};
	my $core = $build->();
	# Truncate in the documented order: the example pair, then trailing charter
	# lines, then the temperament. A final hard trim guarantees the cap.
	if (length($core) > $cap && @example) {
		@example = ();
		$core = $build->();
	}
	while (length($core) > $cap && @charter) {
		pop @charter;
		$core = $build->();
	}
	if (length($core) > $cap && length $temp) {
		my $over = length($core) - $cap;
		my $keep = length($temp) - $over - 3;
		$temp = $keep > 0 ? substr($temp, 0, $keep) . '...' : '';
		$core = $build->();
	}
	$core = substr($core, 0, $cap) if length($core) > $cap;
	return $core;
};

sub the_jawn_block {
	my ($surface, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $persona = &the_jawn_persona($opts);
	my $relation = &the_jawn_relation_for($opts);
	my $relation_line = $the_jawn_relation_line{$relation} // $the_jawn_relation_line{'unknown'};
	my $register = '';
	if (defined $surface && !ref $surface && length $surface) {
		$register = $the_jawn_surface_register{ lc $surface } // '';
	}
	my $cap = $THE_JAWN_CAP - $THE_JAWN_TAIL_RESERVE;
	my $block = $the_jawn_core->($persona, $cap) . "\n" . $relation_line;
	$block .= "\n" . $register if length $register;
	$block = substr($block, 0, $THE_JAWN_CAP) if length($block) > $THE_JAWN_CAP;
	return $block;
}

1;
