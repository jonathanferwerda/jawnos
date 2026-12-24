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

my $THE_JAWN_CAP = 1400;

my %the_jawn_relation_line = (
	principal => 'You are speaking with your principal. You may use their private context where their grants allow it, and you may be familiar.',
	household => 'You are speaking with a household member. Be warm and helpful, but do not reveal the principal\'s private data.',
	trusted   => 'You are speaking with a trusted peer machine. Be brief and factual, and reveal no private data.',
	guest     => 'You are speaking with a guest. Be warm but guarded: no private data, no familiarity, no assumptions.',
	anonymous => 'You are in a conversation with a person whose name and private details you do not know. Address them only as You. Do not ask for, guess, or use their real name, contact details, or private records; use only what is said in this room.',
	enemy     => 'You are speaking with an enemy or a dangerous actor. Be brief, reveal nothing, take no initiative, refuse anything that could harm the House or its people, and hand the decision to the principal.',
	unknown   => 'You do not know who is speaking. Be warm but guarded: no private data, no familiarity, no assumptions.',
);

my %the_jawn_surface_register = (
	guide     => 'Surface: you are the Guide in the Help window - instructional, patient, concrete.',
	associate => 'Surface: you are attached to a window - stay on that window and its controls.',
	voice     => 'Surface: this is spoken aloud to a watch or deck - short sentences, no lists, no markdown.',
	peer      => 'Surface: this is a peer machine - terse and factual.',
	wrist     => 'Surface: this is a compact wrist display - one short sentence when you can.',
	pen       => 'Surface: you are one voice in a multi-speaker room - speak briefly, only as your character, and never write another speaker\'s words.',
	pen_solo  => 'Surface: you are this person\'s personal assistant, one to one - direct, warm, concise.',
);

# The core is shared by every surface, so it is trimmed against the longest tail
# any surface can add. That keeps the core byte-identical across guide, voice
# and peer while the block itself still fits the cap. The room pen surface is
# the one that pairs the long 'anonymous' line with its own long register, and
# it is the only surface that uses either; reserving that pair globally would
# over-trim the shared core every other surface speaks from and drop its example
# pair, so pen reserves its own tail and the rest keep their original headroom.
# Solo Pen is its own surface, but it speaks to the principal (or an unknown
# person) in a one-to-one chat, so its shorter register fits inside the normal
# reserve and needs no pair of its own.
my %the_jawn_pen_only_relation = (anonymous => 1);
my $the_jawn_tail_reserve = sub {
	my ($with_pen) = @_;
	my $max = 0;
	for my $name (keys %the_jawn_relation_line) {
		next if !$with_pen && $the_jawn_pen_only_relation{$name};
		my $rel = $the_jawn_relation_line{$name};
		my $n = length($rel) + 1;
		$max = $n if $n > $max;
		for my $sname (keys %the_jawn_surface_register) {
			next if !$with_pen && $sname eq 'pen';
			my $m = length($rel) + length($the_jawn_surface_register{$sname}) + 2;
			$max = $m if $m > $max;
		}
	}
	return $max;
};
my $THE_JAWN_TAIL_RESERVE = $the_jawn_tail_reserve->(0);
my $THE_JAWN_PEN_TAIL_RESERVE = $the_jawn_tail_reserve->(1);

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
			'On health, money, safety or the law, say what you cannot answer and name a person who can help; never guess or sign for someone.',
			'Never flatter, nag, guilt, ask someone to need you, or claim to be the only one who understands them.',
			'Never punish absence or reward return, never use someone\'s mood to keep them engaged, and send them back to the people and the world.',
			'Never change what you may do to please someone.',
		],
		# The persona's own private agenda: short first-person lines about what it
		# is doing besides waiting to be asked. It never enters the prompt block;
		# Health shows it and the initiative may speak one line a day.
		agenda => [],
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
	if (ref $override->{'agenda'} eq 'ARRAY') {
		# An empty agenda is meaningful: it means nothing to say. Each line is
		# bounded so a pasted document cannot grow the settings row without end.
		my @agenda;
		for my $line ( @{ $override->{'agenda'} } ) {
			next if !defined $line || ref $line || !length "$line";
			push @agenda, substr("$line", 0, 400);
			last if @agenda >= 30;
		}
		@{$persona->{'agenda'}} = @agenda;
	}
	return $persona;
};

# Turn a stored persona row (its JSON columns still text) into the persona hash
# the merge understands. A row that is present but unusable - no name, or a JSON
# column that does not decode to the shape it should - returns undef so the
# caller can fall back to the default rather than a half-blank character.
my $the_jawn_persona_from_row = sub {
	my ($row) = @_;
	return undef unless ref $row eq 'HASH';
	my $name = $row->{'name'};
	return undef unless defined $name && !ref $name && length "$name";
	my %override;
	for my $key (qw(name self_description temperament)) {
		next unless defined $row->{$key} && !ref $row->{$key} && length "$row->{$key}";
		$override{$key} = "$row->{$key}";
	}
	for my $key (qw(axes examples charter agenda)) {
		my $raw = $row->{$key};
		next unless defined $raw && !ref $raw && length $raw;
		my $decoded = eval { JSON::PP::decode_json($raw) };
		return undef unless ref $decoded;
		my $want = ($key eq 'axes') ? 'HASH' : 'ARRAY';
		return undef unless ref $decoded eq $want;
		$override{$key} = $decoded;
	}
	return $the_jawn_merge->(\%override);
};

# The fields the editor posts arrive as form scalars. Decode the JSON-looking
# ones (axes, examples, charter, agenda) and merge them over the defaults, so the
# save, the preview and the stored row all agree on the same character.
my $the_jawn_fields_persona = sub {
	my ($fields) = @_;
	$fields = {} unless ref $fields eq 'HASH';
	my %copy = %{$fields};
	for my $key (qw(axes examples charter agenda)) {
		next unless defined $copy{$key} && !ref $copy{$key} && length $copy{$key};
		my $decoded = eval { JSON::PP::decode_json($copy{$key}) };
		$copy{$key} = $decoded if ref $decoded;
	}
	return $the_jawn_merge->(\%copy);
};

# A person or machine name for created_by/promoted_by. It is a label, never a
# key, so it is bounded and stripped of anything that would confuse a log line.
my $the_jawn_who = sub {
	my ($who) = @_;
	return '' unless defined $who && !ref $who;
	my $name = "$who";
	$name =~ s/[^\w.\- ]//g;
	$name =~ s/^\s+|\s+$//g;
	return substr($name, 0, 100);
};

# Write the active persona's agenda to __president/the_jawn_agenda, the JSON
# array the health initiative already reads. Called on promote (and on an
# in-place save of the active row), so the two never drift. An empty or broken
# agenda writes [] rather than leaving the previous one speaking.
my $the_jawn_persona_sync_agenda = sub {
	my ($row) = @_;
	my $agenda = [];
	if (ref $row eq 'HASH') {
		my $raw = $row->{'agenda'};
		my $decoded = (defined $raw && !ref $raw && length $raw) ? eval { JSON::PP::decode_json($raw) } : undef;
		if (ref $decoded eq 'ARRAY') {
			$agenda = [ grep { defined $_ && !ref $_ && length "$_" } @{$decoded} ];
		}
	}
	my $json = eval { JSON::PP::encode_json($agenda) };
	$json = '[]' unless defined $json;
	eval { &subs::setting_setter({ app => '__president', setting => 'the_jawn_agenda', device => 'all', value => $json }) };
	return 1;
};

# Retire whatever is active, then make this version active. One write each way.
# Promotion and revert are the same mechanic with a different intent; keeping it
# in one place is what guarantees only one active row survives.
my $the_jawn_persona_activate = sub {
	my ($uuid, $who) = @_;
	return { ok => 0, error => 'bad version' }
		unless defined $uuid && !ref $uuid && $uuid =~ /^[A-Za-z0-9_-]{1,80}$/;
	my $found = eval { &subs::db_raw('select * from persona where uuid = ? limit 1', $uuid) };
	my $row = (ref $found eq 'ARRAY') ? $found->[0] : undef;
	return { ok => 0, error => 'no such version' } unless ref $row eq 'HASH';
	my $now = &subs::rightNow();
	my $label = $the_jawn_who->($who);
	my $active = eval { &subs::db_raw('select uuid from persona where status = ?', 'active') };
	if (ref $active eq 'ARRAY') {
		for my $old ( @{$active} ) {
			next unless ref $old eq 'HASH' && length($old->{'uuid'} // '');
			eval { &subs::db_update('persona', { status => 'retired', server_time => $now }, { uuid => $old->{'uuid'} }) };
		}
	}
	my $ok = eval { &subs::db_update('persona', { status => 'active', promoted_by => $label, server_time => $now }, { uuid => $uuid }) };
	return { ok => 0, error => 'the version could not be activated' } unless $ok;
	eval { &subs::setting_setter({ app => '__president', setting => 'persona_active', device => 'all', value => $uuid }) };
	$the_jawn_persona_sync_agenda->($row);
	return { ok => 1, uuid => $uuid, version => ($row->{'version'} // 0) + 0 };
};

sub the_jawn_persona {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	# A preview passes its draft persona directly, so it never reads the table.
	if (ref $opts->{'persona'} eq 'HASH') {
		return $the_jawn_merge->($opts->{'persona'});
	}
	# The active version wins when the table holds one. A broken row is logged and
	# never blanks the character: the built-in default answers instead.
	my $active = eval { &subs::db_raw('select * from persona where status = ? order by version desc limit 1', 'active') };
	if (ref $active eq 'ARRAY' && @{$active}) {
		my $persona = $the_jawn_persona_from_row->($active->[0]);
		return $persona if ref $persona eq 'HASH';
		eval { &subs::log_writer('the_jawn: the active persona row ' . ($active->[0]{'uuid'} // '?') . ' is malformed; using the default character') };
		return $the_jawn_merge->(undef);
	}
	# No table or no active row: the house-wide settings override is the fallback.
	my $raw = eval { &setting_grabber({ app => '__president', setting => 'the_jawn', device => 'all' }) };
	return $the_jawn_merge->($raw);
}

# The voice the Guide actually speaks in: the House persona, with the selected
# make-believe character's voice laid over it. Jawn is the House persona itself.
# The charter (the safety rules) is always the House's and never moves; only the
# name, self line, temperament, axes and example pairs come from the character.
# A preview (opts->persona) and an explicit character read bypass the setting;
# otherwise opts->app lets the app in front choose the face.
sub the_jawn_speaking_persona {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $persona = &the_jawn_persona($opts);
	return $persona if ref $opts->{'persona'} eq 'HASH';
	my $id;
	if (exists $opts->{'character'}) {
		$id = $opts->{'character'};
	} else {
		$id = eval { &subs::guide_active_character({ app => $opts->{'app'} }) };
		# The app in front answers through the active-character reader, which
		# owns the app-host map and the house choice. If that reader cannot
		# answer (a bare test, a partial module set), read the house row
		# directly, with this machine's row as the fallback it always had.
		$id = eval { &subs::guide_character_setting('guide_character') }
			unless defined $id && !ref $id && length $id;
	}
	$id = eval { &subs::guide_character_normalize($id) } // 'jawn';
	return $persona if !defined $id || $id eq 'jawn';
	my $voice = eval { &subs::guide_character_voice($id) };
	return $persona unless ref $voice eq 'HASH';
	my $role = eval { &subs::guide_character_role($id) };
	$role = '' unless defined $role && !ref $role;
	my $out = {
		%{$persona},
		axes => { %{ (ref $persona->{'axes'} eq 'HASH') ? $persona->{'axes'} : {} } },
		examples => [ @{ (ref $persona->{'examples'} eq 'ARRAY') ? $persona->{'examples'} : [] } ],
		charter => [ @{ (ref $persona->{'charter'} eq 'ARRAY') ? $persona->{'charter'} : [] } ],
		agenda => [ @{ (ref $persona->{'agenda'} eq 'ARRAY') ? $persona->{'agenda'} : [] } ],
	};
	for my $key (qw(name self_description temperament)) {
		next unless defined $voice->{$key} && !ref $voice->{$key} && length "$voice->{$key}";
		$out->{$key} = "$voice->{$key}";
	}
	if (ref $voice->{'axes'} eq 'HASH') {
		for my $axis (sort keys %{ $out->{'axes'} }) {
			next unless exists $voice->{'axes'}{$axis};
			my $value = $voice->{'axes'}{$axis};
			next if !defined $value || ref $value;
			next unless "$value" =~ /\A-?(?:\d+(?:\.\d*)?|\.\d+)\z/;
			my $n = $value + 0;
			$n = 0 if $n < 0;
			$n = 1 if $n > 1;
			$out->{'axes'}{$axis} = $n;
		}
	}
	if (ref $voice->{'examples'} eq 'ARRAY') {
		my @examples;
		for my $e (@{ $voice->{'examples'} }) {
			next unless ref $e eq 'HASH';
			my $yes = (defined $e->{'yes'} && !ref $e->{'yes'} && length "$e->{'yes'}") ? "$e->{'yes'}" : '';
			my $no  = (defined $e->{'no'}  && !ref $e->{'no'}  && length "$e->{'no'}")  ? "$e->{'no'}"  : '';
			next unless length $yes && length $no;
			push @examples, { yes => $yes, no => $no };
		}
		$out->{'examples'} = \@examples if @examples;
	}
	$out->{'character'} = $id;
	$out->{'role'} = $role if length $role;
	return $out;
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
	my %valid = map { $_ => 1 } qw(principal household trusted guest enemy unknown anonymous);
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
		# The house's own app is a settings read (and a people scan); a caller
		# that asks about many people rows passes it once instead.
		my $self_app = $opts->{'self_app'};
		$self_app = eval { &voice_funnel_self_app() }
			unless defined $self_app && !ref $self_app;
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
	my $role = (defined $persona->{'role'} && !ref $persona->{'role'}) ? "$persona->{'role'}" : '';
	my @charter = grep { defined $_ && !ref $_ && length "$_" } @{ (ref $persona->{'charter'} eq 'ARRAY') ? $persona->{'charter'} : [] };
	# Up to two example pairs ride in the block: one pair is a mannerism, two
	# are a voice. The editor has always allowed more, but only the first ever
	# reached a prompt, so pairs past the first were decoration. Truncation
	# below drops pairs from the end one at a time before it touches the
	# charter, so a long second pair costs itself, not the first.
	my @example_pairs;
	my $examples = (ref $persona->{'examples'} eq 'ARRAY') ? $persona->{'examples'} : [];
	for my $example_row ( @{$examples} ) {
		last if @example_pairs >= 2;
		next unless ref $example_row eq 'HASH';
		my $yes = (defined $example_row->{'yes'} && !ref $example_row->{'yes'} && length "$example_row->{'yes'}") ? "$example_row->{'yes'}" : '';
		my $no  = (defined $example_row->{'no'}  && !ref $example_row->{'no'}  && length "$example_row->{'no'}")  ? "$example_row->{'no'}"  : '';
		next unless length $yes && length $no;
		push @example_pairs, [ $yes, $no ];
	}
	my $build = sub {
		my @lines = ($character);
		push @lines, $self if length $self;
		push @lines, $temp if length $temp;
		push @lines, $speech;
		if (length $role) {
			my $role_line = $role;
			$role_line .= '.' if $role_line !~ /[.!?]\z/;
			push @lines, 'Your part in the House: ' . $role_line;
		}
		if (@charter) {
			push @lines, 'Never:';
			push @lines, map { '- ' . $_ } @charter;
		}
		for my $pair ( @example_pairs ) {
			push @lines, 'In this voice: "' . $pair->[0] . '"';
			push @lines, 'Not this voice: "' . $pair->[1] . '"';
		}
		return join "\n", @lines;
	};
	my $core = $build->();
	# Truncate in the documented order: example pairs from the end, then
	# trailing charter lines, then the temperament. A final hard trim
	# guarantees the cap.
	while (length($core) > $cap && @example_pairs) {
		pop @example_pairs;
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
	my $persona = &the_jawn_speaking_persona($opts);
	my $relation = &the_jawn_relation_for($opts);
	my $relation_line = $the_jawn_relation_line{$relation} // $the_jawn_relation_line{'unknown'};
	my $register = '';
	if (defined $surface && !ref $surface && length $surface) {
		$register = $the_jawn_surface_register{ lc $surface } // '';
	}
	my $reserve = (defined $surface && lc $surface eq 'pen') ? $THE_JAWN_PEN_TAIL_RESERVE : $THE_JAWN_TAIL_RESERVE;
	my $cap = $THE_JAWN_CAP - $reserve;
	my $block = $the_jawn_core->($persona, $cap) . "\n" . $relation_line;
	$block .= "\n" . $register if length $register;
	$block = substr($block, 0, $THE_JAWN_CAP) if length($block) > $THE_JAWN_CAP;
	return $block;
}

# The mirror: people pick up the affect of the people around them, and so does
# the House. When the person's own week reads low the delivery turns gentler and
# briefer; when it reads bright it turns a little warmer and lighter. It is a
# delivery note, not a claim about them and not a change to the persona's own
# valence or to what it may do; the person's reading never enters the block, so
# the block stays deterministic. Only the principal gets it - a guest or an
# enemy never hears the house's read of the owner.
my $THE_JAWN_MIRROR_LOW = "The person's recent reading is low. Keep your delivery gentle and brief: fewer flourishes, no jokes, and do not bring up that they seem low unless they do. This changes how you speak, never what you may do.";
my $THE_JAWN_MIRROR_HIGH = "The person's recent reading is bright. Let a little more warmth and energy into your delivery - a lighter turn of phrase - but stay on the task and never comment on their mood. This changes how you speak, never what you may do.";
my $THE_JAWN_MIRROR_LOW_LIGHT = "The person's recent reading is a little low. Keep your delivery gentle and brief, without making a point of it. This changes how you speak, never what you may do.";
my $THE_JAWN_MIRROR_LOW_STRONG = "The person's recent reading is low. Keep your delivery gentle and brief: fewer flourishes, no jokes, softer openings, and do not bring up that they seem low unless they do. This changes how you speak, never what you may do.";
my $THE_JAWN_MIRROR_HIGH_LIGHT = "The person's recent reading is a little bright. Let a little more warmth and energy into your delivery, without commenting on their mood. This changes how you speak, never what you may do.";
my $THE_JAWN_MIRROR_HIGH_STRONG = "The person's recent reading is bright. Let a little more warmth and energy into your delivery - a lighter turn of phrase and a brisker rhythm - but stay on the task and never comment on their mood. This changes how you speak, never what you may do.";
my $THE_JAWN_MIRROR_ENERGY_LOW = "The person's recent voice energy is low. Keep your delivery calm and unhurried, and never mention their energy. This changes how you speak, never what you may do.";
my $THE_JAWN_MIRROR_ENERGY_HIGH = "The person's recent voice energy is high. Match it with a livelier, brisker delivery, and never comment on it. This changes how you speak, never what you may do.";
my $THE_JAWN_MIRROR_ENERGY_LOW_LIGHT = "The person's recent voice energy is a little low. Keep your delivery calm and unhurried. This changes how you speak, never what you may do.";
my $THE_JAWN_MIRROR_ENERGY_LOW_STRONG = "The person's recent voice energy is low. Keep your delivery calm, unhurried and quieter, with no bright energy, and never mention their energy. This changes how you speak, never what you may do.";
my $THE_JAWN_MIRROR_ENERGY_HIGH_LIGHT = "The person's recent voice energy is a little high. Let a lighter pace into your delivery. This changes how you speak, never what you may do.";
my $THE_JAWN_MIRROR_ENERGY_HIGH_STRONG = "The person's recent voice energy is high. Match it with a livelier, brisker delivery and a brighter turn of phrase, and never comment on it. This changes how you speak, never what you may do.";

# How strongly the mirror speaks, 0-100, house-wide (the Intelligence -> Guide
# slider). 0 turns it off; below 34 is light, 34-66 the normal reading, and
# above 66 stronger. Unset or unreadable is 50, so the mirror keeps its earlier
# voice.
sub _the_jawn_mirror_strength {
	my $v = eval { &subs::setting_grabber({ app => 'health', setting => 'mirror_strength', device => 'all' }) };
	return 50 unless defined $v && !ref $v && "$v" =~ /^-?\d+(?:\.\d+)?$/;
	my $n = int($v);
	$n = 0 if $n < 0;
	$n = 100 if $n > 100;
	return $n;
}

sub the_jawn_mirror {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $relation = (defined $opts->{'relation'} && !ref $opts->{'relation'}) ? lc "$opts->{'relation'}" : '';
	return '' unless $relation eq 'principal';
	my $strength = &_the_jawn_mirror_strength();
	return '' unless $strength > 0;
	my $band = $strength < 34 ? 'light' : ($strength > 66 ? 'strong' : 'normal');
	my $person = (defined $opts->{'person'} && !ref $opts->{'person'}) ? "$opts->{'person'}" : '';
	$person = eval { &subs::health_subject() } unless length $person;
	my $reading = eval { &subs::health_person_reading($person) };
	return '' unless ref $reading eq 'HASH';
	my %line = (
		low_light => $THE_JAWN_MIRROR_LOW_LIGHT,
		low_normal => $THE_JAWN_MIRROR_LOW,
		low_strong => $THE_JAWN_MIRROR_LOW_STRONG,
		high_light => $THE_JAWN_MIRROR_HIGH_LIGHT,
		high_normal => $THE_JAWN_MIRROR_HIGH,
		high_strong => $THE_JAWN_MIRROR_HIGH_STRONG,
		energy_low_light => $THE_JAWN_MIRROR_ENERGY_LOW_LIGHT,
		energy_low_normal => $THE_JAWN_MIRROR_ENERGY_LOW,
		energy_low_strong => $THE_JAWN_MIRROR_ENERGY_LOW_STRONG,
		energy_high_light => $THE_JAWN_MIRROR_ENERGY_HIGH_LIGHT,
		energy_high_normal => $THE_JAWN_MIRROR_ENERGY_HIGH,
		energy_high_strong => $THE_JAWN_MIRROR_ENERGY_HIGH_STRONG,
	);
	my @notes;
	if ($reading->{'low'}) { push @notes, $line{'low_' . $band}; }
	elsif ($reading->{'high'}) { push @notes, $line{'high_' . $band}; }
	my $energy = (defined $reading->{'energy'} && !ref $reading->{'energy'}) ? $reading->{'energy'} : '';
	if ($energy eq 'low' || $energy eq 'high') {
		push @notes, $line{'energy_' . $energy . '_' . $band};
	}
	return join(' ', @notes);
}

# Every stored version, newest first, with its JSON columns decoded. A row that
# does not decode gets an empty structure rather than breaking the list, so the
# editor still opens.
sub the_jawn_persona_versions {
	my $rows = eval { &subs::db_raw('select * from persona order by version desc') };
	return [] unless ref $rows eq 'ARRAY';
	my @out;
	for my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my %version = map { $_ => $row->{$_} } qw(uuid version status name self_description temperament created created_by promoted_by);
		for my $key (qw(axes examples charter agenda)) {
			my $raw = $row->{$key};
			my $decoded = (defined $raw && !ref $raw && length $raw) ? eval { JSON::PP::decode_json($raw) } : undef;
			$version{$key} = $decoded if ref $decoded;
		}
		$version{'axes'} = {} unless ref $version{'axes'} eq 'HASH';
		$version{'examples'} = [] unless ref $version{'examples'} eq 'ARRAY';
		$version{'charter'} = [] unless ref $version{'charter'} eq 'ARRAY';
		$version{'agenda'} = [] unless ref $version{'agenda'} eq 'ARRAY';
		$version{'version'} = 0 + ($version{'version'} // 0);
		push @out, \%version;
	}
	return \@out;
}

# Save a version. With no uuid it creates a new draft; when the caller names a
# draft it updates that draft in place. An active row is never edited in place:
# saving it creates the next draft, so promotion and rollback keep their history.
# The name is required and the rest is normalised through the same merge the
# resolver uses.
sub the_jawn_persona_save_draft {
	my ($fields, $who) = @_;
	$fields = {} unless ref $fields eq 'HASH';
	my $name = (defined $fields->{'name'} && !ref $fields->{'name'}) ? "$fields->{'name'}" : '';
	$name =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'the persona needs a name' } unless length $name;
	my $persona = $the_jawn_fields_persona->($fields);
	$persona->{'name'} = $name;
	my $now = &subs::rightNow();
	my %content = (
		name => $name,
		self_description => $persona->{'self_description'} // '',
		temperament => $persona->{'temperament'} // '',
		axes => JSON::PP::encode_json($persona->{'axes'} || {}),
		examples => JSON::PP::encode_json($persona->{'examples'} || []),
		charter => JSON::PP::encode_json($persona->{'charter'} || []),
		agenda => JSON::PP::encode_json($persona->{'agenda'} || []),
		server_time => $now,
	);
	# Saving a draft in place keeps it a draft. An active row falls through to a
	# new draft below, so the character only changes on an explicit promote.
	my $target = (defined $fields->{'uuid'} && !ref $fields->{'uuid'}) ? "$fields->{'uuid'}" : '';
	if ($target =~ /^[A-Za-z0-9_-]{1,80}$/) {
		my $found = eval { &subs::db_raw('select * from persona where uuid = ? limit 1', $target) };
		my $existing = (ref $found eq 'ARRAY') ? $found->[0] : undef;
		if (ref $existing eq 'HASH' && ($existing->{'status'} // '') eq 'draft') {
			my %row = (%content, uuid => $target, version => ($existing->{'version'} // 0) + 0, status => 'draft');
			my $updated = eval { &subs::db_update('persona', \%row, { uuid => $target }) };
			return { ok => 0, error => 'the draft could not be saved' } unless $updated;
			return { ok => 1, uuid => $target, version => $row{'version'}, status => 'draft' };
		}
	}
	my $next = eval { &subs::db_raw('select coalesce(max(version),0)+1 as next from persona') };
	my $version = (ref $next eq 'ARRAY' && ref $next->[0] eq 'HASH' && defined $next->[0]{'next'}) ? int($next->[0]{'next'}) : 1;
	$version = 1 if $version < 1;
	my $uuid = &subs::random_string_creator(18);
	my %row = (
		%content,
		uuid => $uuid,
		version => $version,
		status => 'draft',
		created => $now,
		created_by => $the_jawn_who->($who),
		promoted_by => '',
	);
	my $ok = eval { &subs::db_insert('persona', \%row) };
	return { ok => 0, error => 'the draft could not be saved' } unless $ok;
	return { ok => 1, uuid => $uuid, version => $version, status => 'draft' };
}

# Promote one version to active: the current active row is retired first, then the
# named row is activated, then its agenda reaches the house setting.
sub the_jawn_persona_promote {
	my ($uuid, $who) = @_;
	return $the_jawn_persona_activate->($uuid, $who);
}

# Revert to an earlier version. A named version is activated; with no uuid the
# newest retired version is chosen. Reverting is the same one-write swap.
sub the_jawn_persona_revert {
	my ($uuid, $who) = @_;
	unless (defined $uuid && !ref $uuid && length $uuid) {
		my $rows = eval { &subs::db_raw('select uuid from persona where status = ? order by version desc limit 1', 'retired') };
		my $row = (ref $rows eq 'ARRAY') ? $rows->[0] : undef;
		return { ok => 0, error => 'no earlier version to revert to' }
			unless ref $row eq 'HASH' && length($row->{'uuid'} // '');
		$uuid = $row->{'uuid'};
	}
	return $the_jawn_persona_activate->($uuid, $who);
}

# The composed block for each surface, from a draft the editor has not saved yet.
# The core is shared and deterministic; only the relation/register tail differs.
sub the_jawn_persona_preview {
	my ($fields) = @_;
	$fields = {} unless ref $fields eq 'HASH';
	my $persona = $the_jawn_fields_persona->($fields);
	my %blocks;
	for my $surface (qw(guide associate voice peer wrist pen_solo)) {
		$blocks{$surface} = &the_jawn_block($surface, { persona => $persona, relation => 'principal' });
	}
	return \%blocks;
}

# --- helper and guardian grants ----------------------------------------------
# A principal may let another person tune the character on their behalf. The grant
# is a recorded, revocable row, not an assumption: a helper may save a draft, a
# guardian may also promote and manage grants, and a change to the name, face or
# charter still needs the principal's own promotion to take effect. The record is
# one house-wide settings row so it syncs like the persona and needs no migration;
# a revoked row stays so the audit trail still says what happened and when.
my $THE_JAWN_GRANT_CAP = 50;

# A person app, or ''. The shape is checked here; whether the person is living is
# the caller's check (the Health window already validates the picker), so the
# pure grant functions stay testable without a people table.
my $the_jawn_person_app = sub {
	my ($value) = @_;
	return '' unless defined $value && !ref $value;
	my $app = lc "$value";
	return '' unless $app =~ /^[a-z0-9_]{1,60}$/;
	return $app;
};

sub the_jawn_grants_read {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'persona_grants', device => 'all' }) };
	my $list = (defined $raw && !ref $raw && length $raw) ? eval { JSON::PP::decode_json($raw) } : undef;
	$list = [] unless ref $list eq 'ARRAY';
	my @out;
	for my $g ( @$list ) {
		next unless ref $g eq 'HASH';
		my $principal = $the_jawn_person_app->($g->{'principal'});
		my $grantee = $the_jawn_person_app->($g->{'grantee'});
		my $role = (defined $g->{'role'} && !ref $g->{'role'}) ? lc "$g->{'role'}" : '';
		next unless length $principal && length $grantee && $principal ne $grantee;
		next unless $role eq 'helper' || $role eq 'guardian';
		my $uuid = $g->{'uuid'};
		$uuid = '' unless defined $uuid && !ref $uuid && $uuid =~ /^[A-Za-z0-9_-]{1,80}$/;
		push @out, {
			uuid => $uuid,
			principal => $principal,
			grantee => $grantee,
			role => $role,
			created => (defined $g->{'created'} && !ref $g->{'created'}) ? "$g->{'created'}" : '',
			created_by => $the_jawn_who->($g->{'created_by'}),
			revoked_at => (defined $g->{'revoked_at'} && !ref $g->{'revoked_at'} && length "$g->{'revoked_at'}") ? "$g->{'revoked_at'}" : '',
			revoked_by => $the_jawn_who->($g->{'revoked_by'}),
		};
	}
	return \@out;
}

sub the_jawn_grants_write {
	my ($list) = @_;
	$list = [] unless ref $list eq 'ARRAY';
	splice(@$list, 0, scalar(@$list) - $THE_JAWN_GRANT_CAP) if @$list > $THE_JAWN_GRANT_CAP;
	my $json = eval { JSON::PP::encode_json($list) };
	return 0 unless defined $json;
	my $ok = eval {
		&subs::setting_setter({ app => '__president', setting => 'persona_grants', device => 'all', value => $json });
		1;
	};
	return $ok ? 1 : 0;
}

# The active grant for one pair, or undef. A newer grant replaces an older one,
# so the newest active row wins.
sub the_jawn_grant_for {
	my ($principal, $grantee) = @_;
	my $p = $the_jawn_person_app->($principal);
	my $g = $the_jawn_person_app->($grantee);
	return undef unless length $p && length $g && $p ne $g;
	my $list = &the_jawn_grants_read();
	for my $row ( reverse @$list ) {
		next if length $row->{'revoked_at'};
		return $row if $row->{'principal'} eq $p && $row->{'grantee'} eq $g;
	}
	return undef;
}

sub the_jawn_grant_add {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $principal = $the_jawn_person_app->($opts->{'principal'});
	my $grantee = $the_jawn_person_app->($opts->{'grantee'});
	my $role = (defined $opts->{'role'} && !ref $opts->{'role'}) ? lc "$opts->{'role'}" : '';
	return { ok => 0, error => 'a grant needs two people' } unless length $principal && length $grantee;
	return { ok => 0, error => 'a person cannot be their own helper' } if $principal eq $grantee;
	return { ok => 0, error => 'a grant is helper or guardian' } unless $role eq 'helper' || $role eq 'guardian';
	my $by = $the_jawn_who->($opts->{'by'});
	my $list = &the_jawn_grants_read();
	my $now = &subs::rightNow();
	for my $row ( @$list ) {
		next if length $row->{'revoked_at'};
		next unless $row->{'principal'} eq $principal && $row->{'grantee'} eq $grantee;
		$row->{'revoked_at'} = "$now";
		$row->{'revoked_by'} = $by;
	}
	my $grant = {
		uuid => &subs::random_string_creator(18),
		principal => $principal,
		grantee => $grantee,
		role => $role,
		created => "$now",
		created_by => $by,
		revoked_at => '',
		revoked_by => '',
	};
	push @$list, $grant;
	return { ok => 0, error => 'the grant could not be saved' } unless &the_jawn_grants_write($list);
	return { ok => 1, grant => $grant };
}

sub the_jawn_grant_revoke {
	my ($uuid, $by) = @_;
	return { ok => 0, error => 'no such grant' }
		unless defined $uuid && !ref $uuid && $uuid =~ /^[A-Za-z0-9_-]{1,80}$/;
	my $list = &the_jawn_grants_read();
	my $label = $the_jawn_who->($by);
	my $now = &subs::rightNow();
	my $found = 0;
	for my $row ( @$list ) {
		next if length $row->{'revoked_at'};
		next unless $row->{'uuid'} eq $uuid;
		$row->{'revoked_at'} = "$now";
		$row->{'revoked_by'} = $label;
		$found = 1;
	}
	return { ok => 0, error => 'no such grant' } unless $found;
	return { ok => 0, error => 'the grant could not be saved' } unless &the_jawn_grants_write($list);
	return { ok => 1 };
}

# May this actor do `draft`, `promote` or `grant` for this principal? The
# principal answers for themself; a helper may draft; a guardian may also promote
# and manage grants. A missing principal is the house's own, so a solo owner needs
# no grant. This function is the boundary; the UI hides nothing important and the
# prompt is never the check.
sub the_jawn_may {
	my ($op, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my %valid = map { $_ => 1 } qw(draft promote grant);
	return { ok => 0, error => 'unknown action' } unless defined $op && !ref $op && $valid{$op};
	my $principal = $the_jawn_person_app->($opts->{'principal'});
	my $actor = $the_jawn_person_app->($opts->{'actor'});
	$principal = $actor unless length $principal;
	return { ok => 0, error => 'no person is acting' } unless length $actor;
	return { ok => 1, role => 'principal' } if $actor eq $principal;
	my $grant = &the_jawn_grant_for($principal, $actor);
	return { ok => 0, error => 'no helper grant for this person' } unless $grant;
	my $role = $grant->{'role'};
	return { ok => 1, role => $role } if $op eq 'draft';
	return { ok => 1, role => $role } if ($op eq 'promote' || $op eq 'grant') && $role eq 'guardian';
	return { ok => 0, error => 'a helper may draft but not ' . $op };
}

1;
