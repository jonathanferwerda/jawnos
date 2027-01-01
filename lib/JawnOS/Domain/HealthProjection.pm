package subs;

# Health projection: one canonical read over the Health logic derivation, so the
# same fact reads the same on every surface - the Health window, the voice, the
# Guide, the associate, a peer and the wrist.
#
# The derivation itself lives in HealthLogic.pm. This layer adds no rule and
# never writes: it orders the derived `suggest_rest` and `recur` ground terms,
# then turns them into short words per surface. The fact list is byte-for-byte
# identical for every surface; only the words differ.
use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;

# Surfaces that may read the projection. A name outside this set is a typo, not
# a new caller, so it is refused rather than guessed at.
my %SURFACE = map { $_ => 1 } qw(health voice guide associate peer wrist);

# A term's canonical key: every element is length-prefixed, so a value that
# contains the separator cannot collide with another term. The ref branch keeps
# a nested term from stringifying to "ARRAY(...)".
sub _health_projection_key {
	my ($term) = @_;
	return 'x' unless ref $term eq 'ARRAY';
	return join("\x1f", map {
		!defined $_ ? 'u'
			: ref $_ ? 'r' . ref($_) . ':' . _health_projection_key($_)
			: 's' . length("$_") . ':' . "$_"
	} @$term);
}

# Sort one relation's terms by that key. Deterministic over the same derivation,
# which is what makes the facts list agree across surfaces.
sub _health_projection_sort {
	my ($list) = @_;
	my @sorted = sort { _health_projection_key($a) cmp _health_projection_key($b) }
		grep { ref $_ eq 'ARRAY' } @{ $list || [] };
	return \@sorted;
}

# One field of a fact, with the derivation's `none` placeholder read as absent.
sub _health_projection_field {
	my ($fact, $index) = @_;
	return '' unless ref $fact eq 'ARRAY' && defined $fact->[$index] && !ref $fact->[$index];
	my $value = "$fact->[$index]";
	return $value eq 'none' ? '' : $value;
}

sub _health_projection_ui {
	my ($text) = @_;
	return ($_subs_provides->('ui')) ? &subs::ui($text) : $text;
}

sub _health_projection_suggest_sentence {
	my ($fact) = @_;
	my $day = _health_projection_field($fact, 2);
	return $day
		? sprintf(_health_projection_ui('Rest on %s: the day was demanding and no rest was logged.'), $day)
		: _health_projection_ui('Rest: the day was demanding and no rest was logged.');
}

sub _health_projection_recur_sentence {
	my ($fact) = @_;
	my $zone = _health_projection_field($fact, 2);
	my $kind = _health_projection_field($fact, 3);
	my $day  = _health_projection_field($fact, 4);
	my $what = ucfirst($kind || 'a feeling');
	return sprintf(_health_projection_ui('%s in the %s came back three times within 72 hours through %s.'), $what, $zone, $day)
		if $zone && $day;
	return sprintf(_health_projection_ui('%s in the %s came back three times within 72 hours.'), $what, $zone)
		if $zone;
	return sprintf(_health_projection_ui('%s came back three times within 72 hours through %s.'), $what, $day)
		if $day;
	return sprintf(_health_projection_ui('%s came back three times within 72 hours.'), $what);
}

# Words per surface. These are plain English; a caller that translates wraps
# them at the point of display, as the Health template does with subs::ui. The
# peer and wrist surfaces are a compact count rather than a sentence each.
sub _health_projection_text {
	my ($surface, $suggest, $recur, $recur_sym) = @_;
	if ($surface eq 'peer' || $surface eq 'wrist') {
		my $rest = scalar @{ $suggest || [] };
		my $back = scalar @{ $recur || [] } + scalar @{ $recur_sym || [] };
		return [] unless $rest || $back;
		return [ sprintf(_health_projection_ui('Rest suggestions: %d. Recurrences: %d.'), $rest, $back) ]
			if $rest && $back;
		return [ sprintf(_health_projection_ui('Rest suggestions: %d.'), $rest) ] if $rest;
		return [ sprintf(_health_projection_ui('Recurrences: %d.'), $back) ];
	}
	my @text;
	push @text, _health_projection_suggest_sentence($_) for @{ $suggest || [] };
	push @text, _health_projection_recur_sentence($_) for @{ $recur || [] };
	push @text, _health_projection_recur_sentence($_) for @{ $recur_sym || [] };
	return \@text;
}

# The one entry point. `$opts` is the same hash health_logic_derive/1 takes. A
# caller that already holds the derivation (the Health window does) passes it
# as `derived`, so the readout and the projection cannot disagree; otherwise
# the derivation runs here.
sub health_logic_projection {
	my ($surface, $opts) = @_;
	$surface = defined $surface ? "$surface" : '';
	return { ok => 0, error => 'unknown_surface' } unless $SURFACE{$surface};
	$opts = {} unless ref $opts eq 'HASH';

	my $derived;
	if (ref $opts->{derived} eq 'HASH') {
		$derived = $opts->{derived};
	} else {
		eval { require JawnOS::Domain::HealthLogic; 1 }
			unless defined &subs::health_logic_derive;
		$derived = eval { &subs::health_logic_derive($opts) };
		$derived = { ok => 0, error => 'derive_failed' } unless ref $derived eq 'HASH';
	}

	my ($suggest, $recur, $recur_sym) = ([], [], []);
	if ($derived->{ok}) {
		$suggest   = _health_projection_sort($derived->{suggest_rest});
		$recur     = _health_projection_sort($derived->{recur});
		$recur_sym = _health_projection_sort($derived->{recur_symptom});
		# A descriptor whose id equals its broad kind is the same recurrence the
		# kind rule already reported; say it once.
		my %seen = map { join('|', $_->[2] // '', $_->[3] // '') => 1 } @$recur;
		$recur_sym = [ grep { !$seen{ join('|', $_->[2] // '', $_->[3] // '') } } @$recur_sym ];
	}

	my @facts = (@$suggest, @$recur, @$recur_sym);
	my $out = {
		ok           => 1,
		surface      => $surface,
		facts        => \@facts,
		suggest_rest => $suggest,
		recur        => $recur,
		recur_symptom => $recur_sym,
		text         => _health_projection_text($surface, $suggest, $recur, $recur_sym),
	};
	$out->{error} = $derived->{error} if !$derived->{ok} && defined $derived->{error};
	return $out;
}

# A short, clearly delimited block for a conversational surface (the voice, the
# Guide). `$opts->{allow}` is the caller's own privacy door - the house gate for
# the voice, the Health page's media gate for the Guide - and the block is empty
# while that door is shut. It adds no fact and writes nothing: it only joins the
# projection's own sentences, so the surface reads the same list the Health
# window shows. A caller that already holds the derivation passes it as
# `derived`; the projection then does not re-derive.
sub health_logic_projection_block {
	my ($surface, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return '' unless $opts->{allow};
	my $projection = health_logic_projection($surface, $opts);
	return '' unless ref $projection eq 'HASH' && $projection->{ok};
	my $text = $projection->{text};
	return '' unless ref $text eq 'ARRAY';
	my @lines = map {
		my $line = "$_";
		$line =~ s/[\r\n\t]+/ /g;
		$line;
	} grep { defined $_ && length "$_" } @$text;
	return '' unless @lines;
	return 'HEALTH THIS WEEK - the same list the Health window shows: '
		. join('; ', @lines)
		. ". Use it only when the person asks about their health, feelings, rest or the week; do not diagnose.\n";
}

1;
