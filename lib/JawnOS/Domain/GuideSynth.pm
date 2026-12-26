package subs;

# The Guide's synth answers: the preset library the Synth window offers -
# the instruments and their sounds, the sounds matching words, one named
# sound read with its voice engine, waveform and voice count, one named
# sound's named control and all its knob values. Read-only and bounded.
#
# What Synth actually is, checked before shaping any of this: a browser
# instrument (public/js/manager/synth/01_engine.js) whose whole live
# state - the chosen preset and its tweaked patch, the computer-keyboard
# octave, arpeggiator and sequencer settings, mono and glide, the MIDI
# device and the MIDI-learn map, and the engine-or-browser sound choice -
# lives in that window (in-memory S state and localStorage keys
# synth_midi_learn / jawnos_synth_sound). No server setting or cache
# holds any of it, so none of those live reads is offered here: asking
# for the window's current sound declines with that reason instead of
# guessing. The one server-side synth surface is the factory preset
# library (public/js/manager/synth_presets.js: twelve instruments,
# twenty sounds each), the same data the window builds its patches from,
# and that file is the source every mode below reads. A resolved patch
# is the family's base with the entry's overrides applied exactly as the
# engine's presetOverride does (01_engine.js).
#
# Boundaries: playback is the music tools', the Studio engine, its
# pedals, transport, routing and recording are the Studio lanes', and
# volume is the sound app's. Choosing a sound or turning a knob has no
# staged synth app action (the patch route is the Studio engine's and
# only sounds while its transport plays), so synth_intent_plan in
# perl/help.pl declines those commands rather than inventing a write.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

sub _guide_synth_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_synth_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_synth_library_file {
	return 'public/js/manager/synth_presets.js';
}

# A small parser for the preset library's JS literal: objects with bare
# or quoted keys, arrays, single-quoted strings and numbers - the whole
# of what synth_presets.js is written in. Returns the parsed value or
# undef; the file is data the repo ships, parsed, never evaluated.
sub _guide_synth_parse_js {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	my $start = index($text, '=');
	return undef if $start < 0;
	my $pos = $start + 1;
	my $len = length $text;
	my $skip = sub {
		while ($pos < $len) {
			my $ch = substr($text, $pos, 1);
			if ($ch =~ /\s/) { $pos++; next; }
			if ($ch eq '/' && substr($text, $pos, 2) eq '//') {
				my $nl = index($text, "\n", $pos);
				$pos = $nl < 0 ? $len : $nl + 1;
				next;
			}
			if ($ch eq '/' && substr($text, $pos, 2) eq '/*') {
				my $end = index($text, '*/', $pos + 2);
				return 0 if $end < 0;
				$pos = $end + 2;
				next;
			}
			last;
		}
		return 1;
	};
	my $parse_value;
	my $parse_string = sub {
		my $quote = substr($text, $pos, 1);
		$pos++;
		my $out = '';
		while ($pos < $len) {
			my $ch = substr($text, $pos, 1);
			$pos++;
			if ($ch eq '\\') {
				return undef if $pos >= $len;
				my $esc = substr($text, $pos, 1);
				$pos++;
				$out .= $esc eq 'n' ? "\n" : $esc eq 't' ? "\t" : $esc eq 'r' ? "\r" : $esc;
				next;
			}
			return $out if $ch eq $quote;
			$out .= $ch;
		}
		return undef;
	};
	my $parse_array = sub {
		$pos++;    # consume [
		my @items;
		return \@items unless $skip->();
		if (substr($text, $pos, 1) eq ']') { $pos++; return \@items; }
		while (1) {
			my $item = $parse_value->();
			return undef unless defined $item || 0;
			push @items, $item;
			return undef unless $skip->();
			my $ch = substr($text, $pos, 1);
			if ($ch eq ',') {
				$pos++;
				return undef unless $skip->();
				if (substr($text, $pos, 1) eq ']') { $pos++; return \@items; }
				next;
			}
			if ($ch eq ']') { $pos++; return \@items; }
			return undef;
		}
	};
	my $parse_object = sub {
		$pos++;    # consume {
		my %hash;
		return \%hash unless $skip->();
		if (substr($text, $pos, 1) eq '}') { $pos++; return \%hash; }
		while (1) {
			return undef unless $skip->();
			my $ch = substr($text, $pos, 1);
			my $key;
			if ($ch eq "'" || $ch eq '"') {
				$key = $parse_string->();
				return undef unless defined $key;
			}
			elsif (pos($text) = $pos, $text =~ /\G([A-Za-z_\$][A-Za-z0-9_\$]*)/gc) {
				$key = $1;
				$pos = pos($text);
			}
			else { return undef; }
			return undef unless $skip->();
			return undef if substr($text, $pos, 1) ne ':';
			$pos++;
			my $value = $parse_value->();
			return undef unless defined $value;
			$hash{$key} = $value;
			return undef unless $skip->();
			my $sep = substr($text, $pos, 1);
			if ($sep eq ',') {
				$pos++;
				return undef unless $skip->();
				if (substr($text, $pos, 1) eq '}') { $pos++; return \%hash; }
				next;
			}
			if ($sep eq '}') { $pos++; return \%hash; }
			return undef;
		}
	};
	$parse_value = sub {
		return undef unless $skip->();
		return undef if $pos >= $len;
		my $ch = substr($text, $pos, 1);
		return $parse_object->() if $ch eq '{';
		return $parse_array->() if $ch eq '[';
		return $parse_string->() if $ch eq "'" || $ch eq '"';
		if (pos($text) = $pos, $text =~ /\G(-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)/gc) {
			$pos = pos $text;
			return 0 + $1;
		}
		if (pos($text) = $pos, $text =~ /\G(true|false)\b/gc) {
			$pos = pos $text;
			return $1 eq 'true' ? 1 : 0;
		}
		return undef;
	};
	my $value = $parse_value->();
	return undef unless defined $value;
	return $value;
}

sub _guide_synth_patch_copy {
	my ($v) = @_;
	return { map { $_ => _guide_synth_patch_copy($v->{$_}) } keys %{$v} } if ref $v eq 'HASH';
	return [ map { _guide_synth_patch_copy($_) } @{$v} ] if ref $v eq 'ARRAY';
	return $v;
}

# One presetOverride from 01_engine.js: patch-level keys land on the
# patch, osc1./osc2. reach the oscillators (padding osc2 when the base
# has one voice), and any other dotted key walks nested objects.
sub _guide_synth_apply_override {
	my ($patch, $key, $value) = @_;
	return unless ref $patch eq 'HASH' && defined $key;
	if ($key =~ /^(?:engine|wave|noise|damping|brightness|drive|voices|transpose)$/) {
		$patch->{$key} = $value;
		return;
	}
	if ($key =~ /^osc([12])\.(.+)$/) {
		my $at = $1 eq '1' ? 0 : 1;
		$patch->{'osc'} = [] unless ref $patch->{'osc'} eq 'ARRAY';
		while (@{ $patch->{'osc'} } <= $at) {
			push @{ $patch->{'osc'} }, { octave => 0, detune => 0, level => 0.4 };
		}
		$patch->{'osc'}->[$at] = {} unless ref $patch->{'osc'}->[$at] eq 'HASH';
		$patch->{'osc'}->[$at]->{ $2 } = $value;
		return;
	}
	my @parts = split /\./, $key;
	my $cur = $patch;
	foreach my $part (@parts[0 .. $#parts - 1]) {
		$cur->{$part} = {} unless ref $cur->{$part} eq 'HASH';
		$cur = $cur->{$part};
	}
	$cur->{ $parts[-1] } = $value;
	return;
}

sub _guide_synth_resolve_patch {
	my ($base, $overrides) = @_;
	my $patch = ref $base eq 'HASH' ? _guide_synth_patch_copy($base) : {};
	$patch->{'family'} = undef;
	foreach my $key (sort keys %{ ref $overrides eq 'HASH' ? $overrides : {} }) {
		_guide_synth_apply_override($patch, $key, $overrides->{$key});
	}
	return $patch;
}

my %_guide_synth_library_cache;

# The library the window builds from synth_presets.js: families in file
# order, each with its sounds' resolved patches. Memoised per process
# per path (the file is static data the tree ships).
sub _guide_synth_library {
	my ($path) = @_;
	$path = _guide_synth_library_file() unless defined $path && length $path;
	return $_guide_synth_library_cache{$path} if $_guide_synth_library_cache{$path};
	my $empty = { families => [], presets => [] };
	my $text = do {
		local $/;
		my $fh;
		open $fh, '<', $path or return $empty;
		my $slurp = <$fh>;
		close $fh;
		$slurp;
	};
	return $empty unless defined $text && length $text;
	my $parsed = _guide_synth_parse_js($text);
	return $empty unless ref $parsed eq 'ARRAY';
	my (@families, @presets);
	foreach my $fam (@{$parsed}) {
		next unless ref $fam eq 'HASH' && length _guide_synth_clean($fam->{'name'});
		my @names;
		my $entries = ref $fam->{'presets'} eq 'ARRAY' ? $fam->{'presets'} : [];
		foreach my $entry (@{$entries}) {
			next unless ref $entry eq 'ARRAY' && defined $entry->[0] && length _guide_synth_clean($entry->[0]);
			my $name = _guide_synth_clean($entry->[0]);
			my $patch = _guide_synth_resolve_patch($fam->{'base'}, ref $entry->[1] eq 'HASH' ? $entry->[1] : {});
			$patch->{'family'} = $fam->{'name'};
			push @names, $name;
			push @presets, {
				name => $name,
				family => $fam->{'name'},
				index => scalar @names,
				patch => $patch,
			};
		}
		push @families, { name => $fam->{'name'}, count => scalar @names, presets => \@names };
	}
	my $library = {
		families => \@families,
		presets => \@presets,
		total_families => scalar @families,
		total_presets => scalar @presets,
	};
	$_guide_synth_library_cache{$path} = $library;
	return $library;
}

sub _guide_synth_norm {
	my ($v) = @_;
	my $n = lc _guide_synth_clean($v);
	$n =~ s/[^a-z0-9]+/ /g;
	$n =~ s/^\s+|\s+$//g;
	$n =~ s/\s+/ /g;
	return $n;
}

# Settle one family by exact name first, then a unique substring match.
# Returns ('one', $family), ('many', \@families) or ('none', undef).
sub _guide_synth_find_family {
	my ($library, $want) = @_;
	my $w = _guide_synth_norm($want);
	return ('none', undef) unless length $w;
	my $families = ref $library->{'families'} eq 'ARRAY' ? $library->{'families'} : [];
	foreach my $fam (@{$families}) {
		return ('one', $fam) if _guide_synth_norm($fam->{'name'}) eq $w;
	}
	my @hits = grep { index(_guide_synth_norm($_->{'name'}), $w) >= 0 } @{$families};
	return ('one', $hits[0]) if @hits == 1;
	return ('many', \@hits) if @hits > 1;
	return ('none', undef);
}

# Settle one preset the same way, optionally inside one family.
sub _guide_synth_find_preset {
	my ($library, $want, $family_name) = @_;
	my $presets = ref $library->{'presets'} eq 'ARRAY' ? $library->{'presets'} : [];
	if (length _guide_synth_clean($family_name)) {
		my ($state, $fam) = _guide_synth_find_family($library, $family_name);
		return ($state, $state eq 'one' ? $fam : undef) if $state ne 'one' && !length _guide_synth_clean($want);
		if ($state eq 'one') {
			my $fname = $fam->{'name'};
			$presets = [ grep { ($_->{'family'} // '') eq $fname } @{$presets} ];
		}
	}
	my $w = _guide_synth_norm($want);
	return ('none', undef) unless length $w;
	foreach my $row (@{$presets}) {
		return ('one', $row) if _guide_synth_norm($row->{'name'}) eq $w;
	}
	my @hits = grep { index(_guide_synth_norm($_->{'name'}), $w) >= 0 } @{$presets};
	return ('one', $hits[0]) if @hits == 1;
	return ('many', \@hits) if @hits > 1;
	return ('none', undef);
}

my %_guide_synth_control_alias = (
	'cutoff' => 'filter.cutoff', 'filter cutoff' => 'filter.cutoff', 'filter' => 'filter.cutoff',
	'resonance' => 'filter.q', 'filter q' => 'filter.q', 'q' => 'filter.q',
	'filter env' => 'filter.env', 'filter envelope' => 'filter.env',
	'filter type' => 'filter.type',
	'keytrack' => 'filter.keytrack', 'filter keytrack' => 'filter.keytrack', 'key tracking' => 'filter.keytrack',
	'attack' => 'amp.a', 'amp attack' => 'amp.a', 'amplitude attack' => 'amp.a',
	'decay' => 'amp.d', 'amp decay' => 'amp.d',
	'sustain' => 'amp.s', 'amp sustain' => 'amp.s',
	'release' => 'amp.r', 'amp release' => 'amp.r',
	'filter attack' => 'fenv.a', 'fenv attack' => 'fenv.a',
	'filter decay' => 'fenv.d', 'fenv decay' => 'fenv.d',
	'filter sustain' => 'fenv.s', 'fenv sustain' => 'fenv.s',
	'filter release' => 'fenv.r', 'fenv release' => 'fenv.r',
	'osc1 detune' => 'osc1.detune', 'oscillator 1 detune' => 'osc1.detune', 'first oscillator detune' => 'osc1.detune',
	'osc2 detune' => 'osc2.detune', 'oscillator 2 detune' => 'osc2.detune', 'second oscillator detune' => 'osc2.detune',
	'detune' => 'osc2.detune',
	'osc1 octave' => 'osc1.octave', 'osc2 octave' => 'osc2.octave',
	'osc1 level' => 'osc1.level', 'osc2 level' => 'osc2.level',
	'lfo rate' => 'lfo.rate', 'lfo speed' => 'lfo.rate',
	'lfo pitch' => 'lfo.pitch',
	'lfo cutoff' => 'lfo.cutoff',
	'lfo amp' => 'lfo.amp', 'lfo amplitude' => 'lfo.amp', 'tremolo' => 'lfo.amp',
	'drive' => 'drive',
	'voices' => 'voices', 'voice count' => 'voices', 'polyphony' => 'voices', 'max voices' => 'voices',
	'wave' => 'wave', 'waveform' => 'wave', 'osc wave' => 'wave',
	'engine' => 'engine', 'voice engine' => 'engine', 'engine type' => 'engine', 'voice type' => 'engine',
	'noise' => 'noise', 'transpose' => 'transpose',
	'damping' => 'damping', 'brightness' => 'brightness',
);

my %_guide_synth_control_label = (
	'filter.cutoff' => 'filter cutoff', 'filter.q' => 'resonance', 'filter.env' => 'filter envelope',
	'filter.type' => 'filter type', 'filter.keytrack' => 'filter keytracking',
	'amp.a' => 'attack', 'amp.d' => 'decay', 'amp.s' => 'sustain', 'amp.r' => 'release',
	'fenv.a' => 'filter attack', 'fenv.d' => 'filter decay', 'fenv.s' => 'filter sustain', 'fenv.r' => 'filter release',
	'osc1.detune' => 'first oscillator detune', 'osc2.detune' => 'second oscillator detune',
	'osc1.octave' => 'first oscillator octave', 'osc2.octave' => 'second oscillator octave',
	'osc1.level' => 'first oscillator level', 'osc2.level' => 'second oscillator level',
	'lfo.rate' => 'LFO rate', 'lfo.pitch' => 'LFO pitch', 'lfo.cutoff' => 'LFO cutoff', 'lfo.amp' => 'LFO amount',
	'drive' => 'drive', 'voices' => 'voice count', 'wave' => 'waveform', 'engine' => 'voice engine',
	'noise' => 'noise', 'transpose' => 'transpose', 'damping' => 'damping', 'brightness' => 'brightness',
);

# The engine's KNOBS table (01_engine.js), reversed: a knob position on
# the 0..100 sliders the Synth window and the Studio pedal show.
sub _guide_synth_knob_position {
	my ($control, $value) = @_;
	my $v = _guide_synth_num($value);
	return undef unless defined $v;
	my $pos;
	if ($control eq 'filter.cutoff') {
		return undef if $v <= 0;
		$pos = 100 * (log($v / 40) / log(450));
	}
	elsif ($control eq 'filter.q') { $pos = ($v - 0.1) / 18 * 100; }
	elsif ($control eq 'filter.env') { $pos = $v * 100; }
	elsif ($control eq 'amp.a') { $pos = 100 * sqrt(($v - 0.001) / 3 > 0 ? ($v - 0.001) / 3 : 0); }
	elsif ($control eq 'amp.d') { $pos = 100 * sqrt(($v - 0.01) / 4 > 0 ? ($v - 0.01) / 4 : 0); }
	elsif ($control eq 'amp.s') { $pos = $v * 100; }
	elsif ($control eq 'amp.r') { $pos = 100 * sqrt(($v - 0.02) / 4 > 0 ? ($v - 0.02) / 4 : 0); }
	elsif ($control eq 'osc2.detune') { $pos = ($v + 20) / 40 * 100; }
	elsif ($control eq 'lfo.rate') { $pos = $v / 12 * 100; }
	elsif ($control eq 'lfo.pitch') { $pos = $v / 0.1 * 100; }
	elsif ($control eq 'drive') { $pos = $v * 100; }
	else { return undef; }
	$pos = 0 if $pos < 0;
	$pos = 100 if $pos > 100;
	return int($pos + 0.5);
}

sub _guide_synth_control_path {
	my ($want) = @_;
	my $w = _guide_synth_norm($want);
	return undef unless length $w;
	return $_guide_synth_control_alias{$w} if $_guide_synth_control_alias{$w};
	# A dotted patch path asked for as-is ("filter.cutoff", "amp.a").
	return $w if $_guide_synth_control_label{$w};
	return undef;
}

sub _guide_synth_patch_value {
	my ($patch, $control) = @_;
	return undef unless ref $patch eq 'HASH' && length $control;
	if ($control =~ /^osc([12])\.(.+)$/) {
		my $at = $1 eq '1' ? 0 : 1;
		my $osc = ref $patch->{'osc'} eq 'ARRAY' ? $patch->{'osc'}->[$at] : undef;
		return undef unless ref $osc eq 'HASH';
		my $v = $osc->{ $2 };
		return defined $v && !ref $v ? $v : undef;
	}
	my $cur = $patch;
	foreach my $part (split /\./, $control) {
		return undef unless ref $cur eq 'HASH';
		$cur = $cur->{$part};
	}
	return defined $cur && !ref $cur ? $cur : undef;
}

sub _guide_synth_value_text {
	my ($v) = @_;
	return undef unless defined $v && !ref $v;
	if ($v =~ /^-?[0-9]+(?:\.[0-9]+)?$/) {
		my $n = 0 + $v;
		return $n == int($n) && abs($n) < 1e15 ? int($n) : $n;
	}
	return _guide_synth_clean($v);
}

sub _guide_synth_preset_text {
	my ($row) = @_;
	return '' unless ref $row eq 'HASH' && ref $row->{'patch'} eq 'HASH';
	my $patch = $row->{'patch'};
	my @parts;
	my $engine = _guide_synth_clean(_guide_synth_patch_value($patch, 'engine') // '');
	@parts = ($engine . ' voice') if length $engine;
	my $wave = _guide_synth_clean(_guide_synth_patch_value($patch, 'wave') // '');
	push @parts, $wave . ' waveform' if length $wave;
	my $voices = _guide_synth_num(_guide_synth_patch_value($patch, 'voices'));
	push @parts, $voices . ' voices' if defined $voices;
	my $filter = _guide_synth_patch_value($patch, 'filter.type');
	my $cutoff = _guide_synth_num(_guide_synth_patch_value($patch, 'filter.cutoff'));
	if (defined $filter || defined $cutoff) {
		my $text = '';
		$text .= _guide_synth_clean($filter) . ' filter' if defined $filter && length _guide_synth_clean($filter);
		$text .= ($text ? ' at ' : 'filter cutoff ') . $cutoff if defined $cutoff;
		push @parts, $text if length $text;
	}
	my $head = $row->{'name'} . ' (' . ($row->{'family'} // '') . ')';
	return $head . ($engine || $wave ? ': ' : ' is a Synth sound') . join(', ', @parts) . '.' if @parts;
	return $head . ' is a Synth sound.';
}

sub _guide_synth_control_speech {
	my ($row, $control) = @_;
	my $label = $_guide_synth_control_label{$control} // $control;
	my $value = _guide_synth_patch_value($row->{'patch'}, $control);
	return $row->{'name'} . ' has no ' . $label . ' - it is a ' . _guide_synth_clean(_guide_synth_patch_value($row->{'patch'}, 'engine') // 'synth') . ' voice.'
		unless defined $value;
	my $speech = $row->{'name'} . ' ' . $label . ': ' . _guide_synth_value_text($value) . '.';
	my $knob = _guide_synth_knob_position($control, $value);
	if (defined $knob) {
		$speech =~ s/\.$//;
		$speech .= ' (knob ' . $knob . ' of 100).';
	}
	return $speech;
}

# Answer one synth question. $args: mode (status, counts, families,
# family, presets, preset, control, controls), family, name/preset (the
# sound or instrument), q/search, control, index, count, timestamp.
# Returns {ok, speech} or {ok => 0, error}.
sub guide_synth_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_synth_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'status' if $mode eq 'summary' || $mode eq 'library';
	$mode = 'families' if $mode eq 'instruments' || $mode eq 'family_list';
	$mode = 'family' if $mode eq 'instrument' && (length _guide_synth_clean($args->{'family'}) || length _guide_synth_clean($args->{'name'}));
	$mode = 'presets' if $mode eq 'list' || $mode eq 'sounds' || $mode eq 'patches' || $mode eq 'search' || $mode eq 'find';
	$mode = 'preset' if $mode eq 'patch' || $mode eq 'sound' || $mode eq 'one' || $mode eq 'describe';
	$mode = 'control' if $mode eq 'knob' || $mode eq 'value' || $mode eq 'setting' && length _guide_synth_clean($args->{'control'});
	$mode = 'controls' if $mode eq 'knobs' || $mode eq 'values';
	$mode = 'status' unless length $mode;
	# A setting-shaped ask names a control here; volume and the Studio
	# lanes are never synth library reads.
	if ($mode eq 'setting') {
		my $wanted = _guide_synth_norm($args->{'setting'});
		return { ok => 0, error => 'Volume is the sound app\'s, not the Synth\'s.' } if $wanted =~ /\bvolume\b/;
		return { ok => 0, error => 'The Studio engine, its pedals, transport and recording are the Studio tools, not the Synth library.' }
			if $wanted =~ /\b(?:studio|transport|pedals?|routing|recording)\b/;
		$mode = 'control' if length _guide_synth_control_path($wanted) || length _guide_synth_clean($args->{'control'});
	}
	my %known = map { $_ => 1 } qw(status counts families family presets preset control controls);
	# Declines with a reason first: the open window's chosen sound lives
	# in that window (no server source), Studio and playback are other
	# lanes', and volume is the sound app's.
	if ($mode eq 'current' || $mode eq 'current_preset' || $mode eq 'current_patch' || $mode eq 'now_playing' || $mode eq 'playing' || $mode eq 'now') {
		my $library = _guide_synth_library();
		my $total = $library->{'total_presets'} // 0;
		return { ok => 0, error => 'I cannot read the sound the open Synth window has chosen - it lives in that window, not on the server'
			. ($total ? ' (the library holds ' . $total . ' sounds)' : '') . '.' };
	}
	if ($mode eq 'studio' || $mode eq 'transport' || $mode eq 'pedals' || $mode eq 'pedal' || $mode eq 'routing' || $mode eq 'recording') {
		return { ok => 0, error => 'The Studio engine, its pedals, transport and recording are the Studio tools, not the Synth library.' };
	}
	return { ok => 0, error => 'I could not read that synth question.' } unless $known{$mode};

	my $count = _guide_synth_num($args->{'count'});
	my $default_count = ($mode eq 'family') ? 20 : 5;
	$count = $default_count unless defined $count && $count >= 1;
	$count = 50 if $count > 50;
	$count = int($count);

	# A setting-shaped ask is a control ask here; volume and the Studio
	# lanes decline inside it.
	if ($mode eq 'control' || ($mode eq 'setting' && length _guide_synth_clean($args->{'control'}))) {
		$mode = 'control';
		my $wanted = _guide_synth_norm($args->{'control'} // $args->{'setting'});
		return { ok => 0, error => 'Volume is the sound app\'s, not the Synth\'s.' } if $wanted =~ /\bvolume\b/;
		return { ok => 0, error => 'The Studio engine, its pedals, transport and recording are the Studio tools, not the Synth library.' }
			if $wanted =~ /\b(?:studio|transport|pedals?|routing|recording)\b/;
	}

	my $library = _guide_synth_library();
	my $families = ref $library->{'families'} eq 'ARRAY' ? $library->{'families'} : [];
	my $presets = ref $library->{'presets'} eq 'ARRAY' ? $library->{'presets'} : [];
	return { ok => 0, error => 'I could not read the Synth preset library.' } unless @{$families} && @{$presets};
	my $total_families = scalar @{$families};
	my $total_presets = scalar @{$presets};

	if ($mode eq 'status') {
		my $first = $presets->[0];
		my $speech = 'Synth library: ' . $total_presets . ' sounds in ' . $total_families . ' instruments, '
			. $families->[0]->{'name'} . ' to ' . $families->[-1]->{'name'}
			. '; first sound ' . $first->{'name'} . '.'
			. ' The open Synth window\'s chosen sound is its own - I cannot read it here.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'counts') {
		my @spoken = map { $_->{'name'} . ' ' . $_->{'count'} } @{$families};
		return { ok => 1, speech => $total_families . ' instruments, ' . $total_presets . ' sounds: ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'families') {
		my @spoken = map { $_->{'name'} . ' (' . $_->{'count'} . ')' } @{$families};
		return { ok => 1, speech => 'Synth instruments: ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'family') {
		my $want = _guide_synth_clean($args->{'family'});
		$want = _guide_synth_clean($args->{'name'}) unless length $want;
		return { ok => 1, speech => 'Which Synth instrument - ' . join(', ', map { $_->{'name'} } @{$families}) . '?' }
			unless length $want;
		my ($state, $found) = _guide_synth_find_family($library, $want);
		if ($state eq 'many') {
			my @names = map { $_->{'name'} } @{$found};
			my $last = @names <= $count ? $#names : $count - 1;
			return { ok => 1, speech => 'Several instruments match: ' . join('; ', @names[0 .. $last]) . '.' };
		}
		return { ok => 1, speech => 'No Synth instrument called ' . $want . '.' } unless $state eq 'one';
		my @rows = grep { ($_->{'family'} // '') eq $found->{'name'} } @{$presets};
		my $last = @rows <= $count ? $#rows : $count - 1;
		my @spoken = map { $_->{'name'} } @rows[0 .. $last];
		my $speech = 'The ' . $found->{'name'} . ' instrument has ' . scalar(@rows) . ' sounds: ' . join('; ', @spoken);
		$speech .= '; and ' . (@rows - $count) . ' more' if @rows > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'presets') {
		my $q = _guide_synth_clean($args->{'q'});
		$q = _guide_synth_clean($args->{'search'}) unless length $q;
		my $rows = $presets;
		my $family_name = _guide_synth_clean($args->{'family'});
		if (length $family_name) {
			my ($state, $found) = _guide_synth_find_family($library, $family_name);
			return { ok => 1, speech => 'No Synth instrument called ' . $family_name . '.' } unless $state eq 'one';
			$rows = [ grep { ($_->{'family'} // '') eq $found->{'name'} } @{$presets} ];
		}
		if (length $q) {
			my $nq = _guide_synth_norm($q);
			my @hits = grep {
				index(_guide_synth_norm($_->{'name'}), $nq) >= 0
					|| index(_guide_synth_norm($_->{'family'}), $nq) >= 0
			} @{$rows};
			$rows = \@hits;
			return { ok => 1, speech => 'No Synth sound matches ' . $q . '.' } unless @{$rows};
		}
		my $last = @{$rows} <= $count ? $#{$rows} : $count - 1;
		my @spoken = map { $_->{'name'} . ' (' . $_->{'family'} . ')' } @{$rows}[0 .. $last];
		my $head = length $q
			? 'Synth sounds matching ' . $q . ' (' . scalar(@{$rows}) . '): '
			: 'Synth sounds (' . scalar(@{$rows}) . '): ';
		my $speech = $head . join('; ', @spoken);
		$speech .= '; and ' . (@{$rows} - $count) . ' more' if @{$rows} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	# One named sound, read whole or by one control.
	my $want_preset = _guide_synth_clean($args->{'preset'});
	$want_preset = _guide_synth_clean($args->{'name'}) unless length $want_preset;
	my $family_want = _guide_synth_clean($args->{'family'});

	my $settle_preset = sub {
		my ($state, $found) = _guide_synth_find_preset($library, $want_preset, $family_want);
		if ($state eq 'many') {
			my @names = map { $_->{'name'} . ' (' . $_->{'family'} . ')' } @{$found};
			my $last = @names <= $count ? $#names : $count - 1;
			return { ok => 1, speech => 'Several Synth sounds match: ' . join('; ', @names[0 .. $last]) . '. Which one did you mean?' };
		}
		return { ok => 1, speech => 'No Synth sound called ' . $want_preset . ' exists.' } unless $state eq 'one';
		return undef;
	};

	if ($mode eq 'preset' || $mode eq 'control' || $mode eq 'controls') {
		return { ok => 1, speech => 'Which Synth sound did you mean?' } unless length $want_preset;
		my ($state, $row) = _guide_synth_find_preset($library, $want_preset, $family_want);
		my $refusal = $settle_preset->();
		return $refusal if $refusal;
		# $row is the settled sound from the same lookup.
		if ($mode eq 'preset') {
			return { ok => 1, speech => _guide_synth_preset_text($row) };
		}
		if ($mode eq 'controls') {
			my @spoken;
			foreach my $control (qw(filter.cutoff filter.q filter.env amp.a amp.d amp.s amp.r osc2.detune lfo.rate lfo.pitch drive)) {
				my $value = _guide_synth_patch_value($row->{'patch'}, $control);
				next unless defined $value;
				my $piece = ($_guide_synth_control_label{$control} // $control) . ' ' . _guide_synth_value_text($value);
				my $knob = _guide_synth_knob_position($control, $value);
				$piece .= ' (knob ' . $knob . ')' if defined $knob;
				push @spoken, $piece;
			}
			return { ok => 1, speech => $row->{'name'} . ' has no knob controls - it is a '
				. _guide_synth_clean(_guide_synth_patch_value($row->{'patch'}, 'engine') // 'synth') . ' voice.' }
				unless @spoken;
			return { ok => 1, speech => $row->{'name'} . ' knobs: ' . join('; ', @spoken) . '.' };
		}
		# control: one named control of the settled sound.
		my $control_want = _guide_synth_clean($args->{'control'});
		$control_want = _guide_synth_clean($args->{'setting'}) unless length $control_want;
		return { ok => 1, speech => 'Which control of ' . $row->{'name'} . ' - filter cutoff, resonance, filter envelope, attack, decay, sustain, release, detune, LFO rate, LFO pitch or drive?' }
			unless length $control_want;
		my $path = _guide_synth_control_path($control_want);
		return { ok => 1, speech => 'No Synth control called ' . $control_want . ' - try filter cutoff, resonance, attack, decay, sustain, release, detune, LFO rate, drive or voices.' }
			unless defined $path;
		return { ok => 1, speech => _guide_synth_control_speech($row, $path) };
	}

	return { ok => 0, error => 'I could not read that synth question.' };
}

# Read-only Synth library summary for the native Synth screen: the preset
# families and counts parsed from the shipped presets file (data, never
# evaluated), with no Mojo controller or open Synth window required.
sub synth_overview {
	my $library = _guide_synth_library();
	my $families = ref $library->{'families'} eq 'ARRAY' ? $library->{'families'} : [];
	my @out;
	foreach my $family (@{$families}) {
		next unless ref $family eq 'HASH';
		my $name = _guide_synth_clean($family->{'name'});
		next unless length $name;
		my $presets = ref $family->{'presets'} eq 'ARRAY' ? $family->{'presets'} : [];
		my @names = grep { length } map { _guide_synth_clean($_) } @{$presets};
		push @out, { name => $name, count => scalar @names, presets => \@names };
	}
	return {
		ok => 1,
		families => \@out,
		total_families => int($library->{'total_families'} || scalar @out),
		total_presets => int($library->{'total_presets'} || 0),
	};
}

1;
