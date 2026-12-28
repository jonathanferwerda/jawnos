#!/usr/bin/perl
package subs;

# Studio sheet music (job 00000603, parent 00000575).
#
# The invisible note chart (Domain::StudioNotes) is quantized here to bars and
# beats, then drawn as one piece of sheet music: a treble/bass grand staff with
# clefs, key signature, time signature, noteheads, stems, ledger lines, chord
# symbols, and a row of guitar chord diagrams (standard tuning, searched
# fingerings). The same score is also exported as MusicXML. Everything is pure:
# a chart hash in, an SVG or MusicXML string out, so the renderer is testable
# without a browser. `studio_sheet_score` is the reading the Studio AI or a
# route can use as data.

use strict;
use warnings;
no warnings 'uninitialized';
use POSIX qw(floor ceil);

my @SHEET_LETTERS = qw(C D E F G A B);
my @SHEET_SHARP_SPELL = ( [0, ''], [0, '#'], [1, ''], [1, '#'], [2, ''], [3, ''], [3, '#'], [4, ''], [4, '#'], [5, ''], [5, '#'], [6, ''] );
my @SHEET_FLAT_SPELL = ( [0, ''], [1, 'b'], [1, ''], [2, 'b'], [2, ''], [3, ''], [3, 'b'], [4, ''], [4, 'b'], [5, ''], [5, 'b'], [6, ''] );
my @SHEET_SHARP_ORDER = ( 5, 0, 7, 2, 9, 4, 11 );    # F C G D A E B
my @SHEET_FLAT_ORDER = ( 11, 4, 9, 2, 7, 0, 5 );     # B E A D G C F
my %SHEET_MAJOR_FIFTHS = (
	0 => 0, 1 => -5, 2 => 2, 3 => -3, 4 => 4, 5 => -1,
	6 => 6, 7 => 1, 8 => -4, 9 => 3, 10 => -2, 11 => 5,
);
my %SHEET_MINOR_FIFTHS = (
	0 => -3, 1 => 4, 2 => -1, 3 => -6, 4 => 1, 5 => -4,
	6 => 3, 7 => -2, 8 => 5, 9 => 0, 10 => -5, 11 => 2,
);
my @SHEET_GUITAR_OPEN = ( 40, 45, 50, 55, 59, 64 );  # E2 A2 D3 G3 B3 E4

# ---- key signature and spelling --------------------------------------------

sub studio_sheet_key_signature {
	my ($key) = @_;
	my $tonic = ref $key eq 'HASH' && defined $key->{tonic} && $key->{tonic} =~ /\A\d+\z/ ? int($key->{tonic}) % 12 : 0;
	my $mode = ref $key eq 'HASH' && defined $key->{mode} && lc($key->{mode}) eq 'minor' ? 'minor' : 'major';
	my $fifths = $mode eq 'minor' ? ($SHEET_MINOR_FIFTHS{$tonic} // 0) : ($SHEET_MAJOR_FIFTHS{$tonic} // 0);
	my $flat = $fifths < 0 ? 1 : 0;
	my @order = $flat ? @SHEET_FLAT_ORDER : @SHEET_SHARP_ORDER;
	my $count = abs($fifths);
	my @accidentals;
	for my $i (0 .. $count - 1) {
		push @accidentals, $order[$i];
	}
	my $label = studio_notes_pc_name($tonic, $flat) . ($mode eq 'minor' ? ' minor' : ' major');
	my $name = $label;
	return {
		tonic => $tonic,
		mode => $mode,
		fifths => $fifths,
		flat => $flat,
		sharps => ($fifths > 0 ? $fifths : 0),
		flats => ($fifths < 0 ? -$fifths : 0),
		accidentals => \@accidentals,
		spelling => ($flat ? 'flat' : 'sharp'),
		label => $name,
	};
}

# Spell a MIDI note in the key's accidental system: letter, accidental, octave
# and its diatonic step (C0 = 0, D0 = 1 ... B0 = 6; a staff step is half a line).
sub _studio_sheet_spell {
	my ($midi, $sig) = @_;
	$midi = int($midi);
	my $pc = (($midi % 12) + 12) % 12;
	my $flat = ref $sig eq 'HASH' && $sig->{flat} ? 1 : 0;
	my $entry = $flat ? $SHEET_FLAT_SPELL[$pc] : $SHEET_SHARP_SPELL[$pc];
	my $letter = $entry->[0];
	my $acc = $entry->[1];
	my $octave = int(floor($midi / 12)) - 1;
	my $diatonic = $octave * 7 + $letter;
	return {
		midi => $midi, pc => $pc, letter => $letter, letter_name => $SHEET_LETTERS[$letter],
		accidental => $acc, octave => $octave, diatonic => $diatonic,
		name => $SHEET_LETTERS[$letter] . $acc . $octave,
	};
}

sub _studio_sheet_escape {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/&/&amp;/g;
	$text =~ s/</&lt;/g;
	$text =~ s/>/&gt;/g;
	$text =~ s/"/&quot;/g;
	$text =~ s/'/&#39;/g;
	return $text;
}

# ---- chords and guitar fingerings ------------------------------------------

# Fill in a chord's intervals/names from its quality when a chart only carried
# a symbol/root.
sub _studio_sheet_chord_full {
	my ($chord, $key) = @_;
	return undef unless ref $chord eq 'HASH';
	my $root = defined $chord->{root} && $chord->{root} =~ /\A\d+\z/ ? int($chord->{root}) % 12 : undef;
	return undef unless defined $root;
	my $quality = defined $chord->{quality} ? $chord->{quality} : (defined $chord->{suffix} ? $chord->{suffix} : '');
	my $intervals = ref $chord->{intervals} eq 'ARRAY' ? [ @{ $chord->{intervals} } ] : studio_notes_chord_template($quality);
	$intervals ||= [ 0, 4, 7 ];
	my $flat = studio_notes_prefer_flats($key);
	my $bass = defined $chord->{bass} && $chord->{bass} =~ /\A\d+\z/ ? int($chord->{bass}) % 12 : $root;
	my $symbol = $chord->{symbol};
	if (!defined $symbol || !length $symbol) {
		$symbol = studio_notes_chord_pc_name($root) . $quality;
		$symbol .= '/' . studio_notes_chord_pc_name($bass) if $bass != $root;
	}
	return {
		root => $root, quality => $quality, intervals => $intervals,
		bass => $bass, symbol => $symbol,
		bass_name => studio_notes_chord_pc_name($bass),
		name => studio_notes_chord_pc_name($root),
		confidence => $chord->{confidence},
	};
}

# Find a playable standard-tuning guitar voicing for a chord: 6 strings (E A D
# G B E), frets 0..12, muted -1. The search prefers every chord tone, the chord
# bass in the lowest sounding string, low frets and a compact hand span.
sub studio_notes_guitar_fingering {
	my ($chord) = @_;
	my $full = _studio_sheet_chord_full($chord, undef) || _studio_sheet_chord_full({ root => 0, quality => '' }, undef);
	my %expected;
	my $expected_count = 0;
	for my $iv (@{ $full->{intervals} }) {
		my $pc = ($full->{root} + int($iv)) % 12;
		if (!$expected{$pc}++) { $expected_count++; }
	}
	$expected{ $full->{bass} } = 1 unless exists $expected{ $full->{bass} };
	my $bass_pc = $full->{bass};
	my @candidates;
	for my $s (0 .. 5) {
		my @opts = (-1);
		for my $f (0 .. 12) {
			my $pc = ($SHEET_GUITAR_OPEN[$s] + $f) % 12;
			push @opts, $f if $expected{$pc};
		}
		$candidates[$s] = \@opts;
	}
	my $want_sounding = $expected_count >= 3 ? 3 : 2;
	my $best;
	for my $max_span (4, 7) {
		my $found;
		my $walk;
		$walk = sub {
			my ($s, $frets, $min_pos, $max_pos) = @_;
			if ($s == 6) {
				my (@sounding, %covered, @midi);
				my $root_hit = 0;
				for my $i (0 .. 5) {
					my $f = $frets->[$i];
					next if $f < 0;
					my $pc = ($SHEET_GUITAR_OPEN[$i] + $f) % 12;
					push @sounding, $i;
					$covered{$pc} = 1;
					push @midi, $SHEET_GUITAR_OPEN[$i] + $f;
					$root_hit = 1 if $pc == $full->{root};
				}
				my $nsound = scalar @sounding;
				return unless $nsound >= $want_sounding;
				my $covered_count = scalar keys %covered;
				my $min_need = $expected_count > 3 ? $expected_count - 1 : $expected_count;
				$min_need = $want_sounding if $min_need < 2;
				return if $covered_count < $min_need;
				my $lowest = $sounding[0];
				my $low_pc = ($SHEET_GUITAR_OPEN[$lowest] + $frets->[$lowest]) % 12;
				my $bass_ok = $low_pc == $bass_pc ? 1 : 0;
				my $open_count = scalar grep { $_ == 0 } @$frets;
				my $muted = scalar grep { $_ < 0 } @$frets;
				my $span = ($min_pos < 999 && $max_pos >= 0) ? ($max_pos - $min_pos) : 0;
				my $base = ($min_pos > 1 && $min_pos < 999) ? $min_pos : 1;
				my $score = $covered_count * 12 + $bass_ok * 8 + $root_hit * 5
					+ $nsound * 0.6 - $base * 0.4 - $span * 0.9 - $muted * 0.25
					+ $open_count * 0.5 + ($covered_count == $expected_count ? 4 : 0)
					- (($max_pos > 9) ? 2 : 0);
				if (!$found || $score > $found->{score}) {
					$found = {
						frets => [ @$frets ], base_fret => $base,
						midi => [ sort { $a <=> $b } @midi ],
						covered => [ sort { $a <=> $b } keys %covered ],
						bass_ok => $bass_ok, open => $open_count, muted => $muted,
						span => $span, score => $score,
					};
				}
				return;
			}
			for my $f (@{ $candidates[$s] }) {
				my ($nmin, $nmax) = ($min_pos, $max_pos);
				if ($f > 0) {
					$nmin = $f if $f < $nmin;
					$nmax = $f if $f > $nmax;
				}
				my $span = ($nmin < 999 && $nmax >= 0) ? ($nmax - $nmin) : 0;
				next if $span > $max_span;
				push @$frets, $f;
				$walk->($s + 1, $frets, $nmin, $nmax);
				pop @$frets;
			}
		};
		$walk->(0, [], 999, -1);
		if ($found) { $best = $found; last; }
	}
	$best ||= { frets => [ -1, -1, -1, -1, -1, -1 ], base_fret => 1, midi => [], covered => [], bass_ok => 0, open => 0, muted => 6, span => 0, score => 0 };
	# A simple barre: two or more strings at the same fret >= 2, with nothing
	# lower than that fret between them.
	my %at;
	for my $i (0 .. 5) {
		my $f = $best->{frets}[$i];
		push @{ $at{$f} }, $i if $f >= 2;
	}
	my $barre;
	for my $f (sort { $b <=> $a } keys %at) {
		my @idx = @{ $at{$f} };
		next if @idx < 2;
		my $from = $idx[0];
		my $to = $idx[-1];
		my $ok = 1;
		for my $i ($from .. $to) {
			my $fi = $best->{frets}[$i];
			next if $fi == $f;
			if ($fi < 0 || $fi < $f) { $ok = 0; last; }
		}
		if ($ok) { $barre = { fret => $f, from => $from, to => $to }; last; }
	}
	$best->{barre} = $barre;
	$best->{symbol} = $full->{symbol};
	$best->{root} = $full->{root};
	$best->{quality} = $full->{quality};
	return $best;
}

# ---- score from a chart ----------------------------------------------------

# Quantize a chart's notes and chords onto bars. Returns the score hash used by
# both the SVG staff and the MusicXML writer.
sub studio_sheet_score {
	my ($chart, %opts) = @_;
	$chart = {} unless ref $chart eq 'HASH';
	my $key = ref $opts{key} eq 'HASH' ? $opts{key} : (ref $chart->{key} eq 'HASH' ? $chart->{key} : { tonic => 0, mode => 'major' });
	$key = studio_notes_clean_key($key) || { tonic => 0, mode => 'major' };
	my $sig = studio_sheet_key_signature($key);
	my $bpm = studio_notes_number($opts{bpm});
	$bpm = 120 unless defined $bpm && $bpm > 0;
	$bpm = 400 if $bpm > 400;
	$bpm = 20 if $bpm < 20;
	my $beats_per_bar = defined $opts{beats_per_bar} && $opts{beats_per_bar} =~ /\A\d+\z/ ? int($opts{beats_per_bar}) : 4;
	$beats_per_bar = 1 if $beats_per_bar < 1;
	$beats_per_bar = 32 if $beats_per_bar > 32;
	my $beat_sec = 60 / $bpm;
	my $grid = studio_notes_number($opts{grid});
	$grid = 0.25 unless defined $grid && $grid >= 0.125 && $grid <= 2;
	my $max_bars = defined $opts{max_bars} && $opts{max_bars} =~ /\A\d+\z/ ? int($opts{max_bars}) : 64;
	$max_bars = 1 if $max_bars < 1;
	$max_bars = 128 if $max_bars > 128;
	my $title = defined $opts{title} && length $opts{title} ? $opts{title} : 'Studio take';

	# Flatten every take's segments to absolute song seconds.
	my @raw_notes;
	my $push_segments = sub {
		my ($segments, $offset, $takes) = @_;
		for my $seg (@{ $segments || [] }) {
			next unless ref $seg eq 'HASH';
			my $t = (studio_notes_number($seg->{t}) || 0) + $offset;
			my $d = studio_notes_number($seg->{d}) || 0.1;
			for my $midi (@{ $seg->{notes} || [] }) {
				next unless defined $midi && $midi =~ /\A\d+\z/ && $midi <= 127;
				push @raw_notes, { t => $t, d => $d, midi => int($midi), take => $takes };
			}
		}
	};
	if (ref $chart->{takes} eq 'HASH' && keys %{ $chart->{takes} }) {
		for my $tk (sort { ($chart->{takes}{$a}{start} || 0) <=> ($chart->{takes}{$b}{start} || 0) } keys %{ $chart->{takes} }) {
			my $one = $chart->{takes}{$tk};
			next unless ref $one eq 'HASH';
			my $off = (studio_notes_number($one->{start}) || 0) + (studio_notes_number($one->{chart_start}) || 0);
			$push_segments->($one->{segments}, $off, $tk);
		}
	}
	elsif (ref $chart->{segments} eq 'ARRAY') {
		my $off = studio_notes_number($chart->{start}) || 0;
		$push_segments->($chart->{segments}, $off, 'chart');
	}

	# Chords in absolute song seconds from all takes (the summary's own chords
	# are already absolute; a single take chart's are offset by its start).
	my @chords_abs;
	for my $c (@{ studio_notes_all_chords($chart) }) {
		next unless ref $c eq 'HASH';
		my $full = _studio_sheet_chord_full($c, $key);
		next unless $full;
		push @chords_abs, {
			%$full,
			t => studio_notes_number($c->{t}) || 0,
			d => studio_notes_number($c->{d}) || 0.25,
		};
	}
	@chords_abs = sort { $a->{t} <=> $b->{t} } @chords_abs;

	# The score starts at the first sound (an explicit opts start wins), so a
	# take recorded at 4s on the timeline still reads from bar 1.
	my $origin = studio_notes_number($opts{origin});
	if (!defined $origin) {
		my @times;
		push @times, $_->{t} for @raw_notes;
		push @times, $_->{t} for @chords_abs;
		$origin = @times ? (sort { $a <=> $b } @times)[0] : 0;
	}
	$origin = 0 if $origin < 0;
	my $round_grid = sub {
		my ($beats) = @_;
		return int($beats / $grid + ($beats >= 0 ? 0.5 : -0.5)) * $grid;
	};

	# Quantized notes, combined when several notes start together (a chord or
	# two takes on the same beat).
	my %events;
	my $max_end = 0;
	for my $n (@raw_notes) {
		my $beat = $round_grid->(($n->{t} - $origin) / $beat_sec);
		$beat = 0 if $beat < 0;
		my $beats = $round_grid->($n->{d} / $beat_sec);
		$beats = $grid if $beats < $grid;
		my $k = sprintf('%.4f', $beat);
		$events{$k} ||= { beat => $beat, beats => $beats, midi => {} };
		$events{$k}{beats} = $beats if $beats > $events{$k}{beats};
		$events{$k}{midi}{ $n->{midi} } = 1;
		$max_end = $beat + $beats if $beat + $beats > $max_end;
	}
	# Quantized chords.
	my @chords_q;
	for my $c (@chords_abs) {
		my $beat = $round_grid->(($c->{t} - $origin) / $beat_sec);
		my $beats = $round_grid->($c->{d} / $beat_sec);
		$beats = $grid if $beats < $grid;
		push @chords_q, { %$c, beat => ($beat < 0 ? 0 : $beat), beats => $beats };
		$max_end = $beat + $beats if $beat > 0 && $beat + $beats > $max_end;
	}
	my $bars_count = int(ceil($max_end / $beats_per_bar - 1e-9));
	$bars_count = 1 if $bars_count < 1;
	$bars_count = $max_bars if $bars_count > $max_bars;

	my @bars;
	for my $b (0 .. $bars_count - 1) {
		push @bars, { number => $b + 1, chord => undef, events => [] };
	}
	for my $ev (sort { $a->{beat} <=> $b->{beat} } values %events) {
		my $bar_i = int(floor($ev->{beat} / $beats_per_bar + 1e-9));
		next if $bar_i >= $bars_count;
		my $local = $ev->{beat} - $bar_i * $beats_per_bar;
		my $beats = $ev->{beats};
		$beats = $beats_per_bar - $local if $local + $beats > $beats_per_bar;
		my $ev_beats = $beats > 0 ? $beats : $grid;
		my @midi = sort { $a <=> $b } keys %{ $ev->{midi} };
		my @names = map { _studio_sheet_spell($_, $sig)->{name} } @midi;
		push @{ $bars[$bar_i]{events} }, {
			beat => studio_notes_round($local, 4), beats => studio_notes_round($ev_beats, 4),
			midi => \@midi, names => \@names,
		};
	}
	# The chord each bar plays: the chord with the most overlap with that bar.
	for my $bar (@bars) {
		my $b_start = ($bar->{number} - 1) * $beats_per_bar;
		my $b_end = $b_start + $beats_per_bar;
		my ($best, $best_ov) = (undef, 0);
		for my $c (@chords_q) {
			my $s = $c->{beat};
			my $e = $c->{beat} + $c->{beats};
			my $ov = ($e < $b_end ? $e : $b_end) - ($s > $b_start ? $s : $b_start);
			if ($ov > $best_ov) { $best_ov = $ov; $best = $c; }
		}
		if (!$best && @chords_q) { $best = $chords_q[0]; }
		if ($best) {
			$bar->{chord} = {
				symbol => $best->{symbol}, root => $best->{root}, quality => $best->{quality},
				bass => $best->{bass}, intervals => [ @{ $best->{intervals} } ],
				confidence => $best->{confidence},
			};
		}
	}
	# Unique chords in order, each with a guitar fingering for its diagram.
	my (@unique, %seen);
	for my $bar (@bars) {
		my $c = $bar->{chord};
		next unless $c;
		next if $seen{ $c->{symbol} }++;
		my $fingering = studio_notes_guitar_fingering($c);
		push @unique, { %$c, fingering => $fingering };
	}
	my $notes_count = 0;
	$notes_count += scalar keys %{ $_->{midi} } for values %events;
	return {
		version => 1,
		title => $title,
		key => $key,
		key_signature => $sig,
		bpm => $bpm,
		beats_per_bar => $beats_per_bar,
		time_signature => $beats_per_bar . '/4',
		beat_seconds => studio_notes_round($beat_sec, 4),
		origin => studio_notes_round($origin, 3),
		bars => \@bars,
		chords => \@unique,
		progression => [ map { $_->{symbol} } @unique ],
		notes_count => $notes_count,
	};
}

# ---- guitar chord diagram SVG ----------------------------------------------

sub studio_sheet_guitar_diagram_svg {
	my ($chord, $x, $y) = @_;
	my $f = ref $chord->{fingering} eq 'HASH' ? $chord->{fingering} : studio_notes_guitar_fingering($chord);
	my $w = 132;
	my $h = 150;
	my @out;
	push @out, qq{<g class="studio_sheet_diagram" transform="translate($x,$y)">};
	push @out, qq{<text x="56" y="16" text-anchor="middle" class="sheet_chord_name" font-size="14" font-weight="bold" fill="#111">} . _studio_sheet_escape($chord->{symbol}) . qq{</text>};
	my $left = 18; my $right = 106; my $top = 34; my $fret_h = 19; my $strings = 6;
	for my $i (0 .. $strings - 1) {
		my $sx = $left + $i * (($right - $left) / ($strings - 1));
		push @out, sprintf(qq{<line x1="%.1f" y1="%d" x2="%.1f" y2="%d" stroke="#222" stroke-width="1.2"/>},
			$sx, $top, $sx, $top + 5 * $fret_h);
	}
	for my $r (0 .. 5) {
		my $fy = $top + $r * $fret_h;
		my $stroke = ($r == 0 && $f->{base_fret} <= 1) ? 3 : 1;
		push @out, sprintf(qq{<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="#222" stroke-width="%.1f"/>},
			$left, $fy, $right, $fy, $stroke);
	}
	if (($f->{base_fret} || 1) > 1) {
		push @out, sprintf(qq{<text x="%d" y="%d" text-anchor="end" font-size="10" fill="#333">%d</text>},
			13, $top + $fret_h - 4, $f->{base_fret});
	}
	my $barre = ref $f->{barre} eq 'HASH' ? $f->{barre} : undef;
	my $row_base = ($f->{base_fret} || 1);
	for my $i (0 .. 5) {
		my $fret = $f->{frets}[$i];
		my $sx = $left + $i * (($right - $left) / 5);
		my $xmid = $sx;
		if ($fret < 0) {
			push @out, sprintf(qq{<text x="%.1f" y="%d" text-anchor="middle" font-size="11" fill="#555">X</text>}, $sx, $top - 6);
		}
		elsif ($fret == 0) {
			push @out, sprintf(qq{<circle cx="%.1f" cy="%d" r="3" fill="none" stroke="#333" stroke-width="1.2"/>}, $sx, $top - 8);
		}
		elsif ($barre && $fret == $barre->{fret} && $i >= $barre->{from} && $i <= $barre->{to}) {
			# drawn once as the barre below
		}
		else {
			my $rel = $fret - $row_base + 1;
			$rel = 1 if $rel < 1;
			my $cy = $top + ($rel - 0.5) * $fret_h;
			push @out, sprintf(qq{<circle cx="%.1f" cy="%.1f" r="4.2" fill="#111"/>}, $xmid, $cy);
		}
	}
	if ($barre) {
		my $rel = $barre->{fret} - $row_base + 1;
		$rel = 1 if $rel < 1;
		my $cy = $top + ($rel - 0.5) * $fret_h;
		my $x1 = $left + $barre->{from} * (($right - $left) / 5);
		my $x2 = $left + $barre->{to} * (($right - $left) / 5);
		push @out, sprintf(qq{<rect x="%.1f" y="%.1f" width="%.1f" height="7" rx="3.5" fill="#111"/>},
			$x1, $cy - 3.5, $x2 - $x1);
	}
	push @out, qq{</g>};
	return join('', @out);
}

# ---- staff notation SVG ----------------------------------------------------

sub studio_sheet_svg {
	my ($chart, %opts) = @_;
	my $score = studio_sheet_score($chart, %opts);
	my $sig = $score->{key_signature};
	my $bars = $score->{bars};
	my $bars_per_system = int(16 / $score->{beats_per_bar});
	$bars_per_system = 1 if $bars_per_system < 1;
	$bars_per_system = 4 if $bars_per_system > 4;
	my $width = 1100;
	my $margin = 42;
	my $systems = int(ceil(scalar(@$bars) / $bars_per_system));
	$systems = 1 if $systems < 1;
	my $chords = $score->{chords};
	my $diagrams_per_row = 6;
	my $diagram_rows = @$chords ? int(ceil(scalar(@$chords) / $diagrams_per_row)) : 0;
	my $diagram_h = $diagram_rows ? ($diagram_rows * 160 + 12) : 0;
	my $header_h = 78;
	my $system_h = 168;
	my $footer_h = 34;
	my $height = $header_h + $diagram_h + $systems * $system_h + $footer_h;
	my $staff_left = $margin + 18;
	my $staff_width = $width - 2 * $margin - 18;
	my $bar_width = $staff_width / $bars_per_system;
	my $line_gap = 8;
	my $step = $line_gap / 2;
	my $treble_bottom = 30;    # E4 diatonic
	my $bass_bottom = 18;      # G2 diatonic
	my $ink = '#111111';
	my $soft = '#444444';

	my @out;
	push @out, sprintf(qq{<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 %d %d" width="100%%" class="studio_sheet_svg" role="img" aria-label="Sheet music">}, $width, $height);
	push @out, qq{<rect x="0" y="0" width="$width" height="$height" fill="#ffffff"/>};
	push @out, qq{<g font-family="DejaVu Sans, Liberation Sans, Arial, sans-serif" fill="$ink">};
	push @out, qq{<text x="$width/2" y="34" text-anchor="middle" font-size="22" font-weight="bold" fill="$ink">} . _studio_sheet_escape($score->{title}) . qq{</text>};
	my $subtitle = $score->{key}{label} . '  \u{00b7}  ' . $score->{time_signature} . '  \u{00b7}  ' . $score->{bpm} . ' BPM';
	push @out, qq{<text x="$width/2" y="55" text-anchor="middle" font-size="12" fill="$soft">} . _studio_sheet_escape($subtitle) . qq{</text>};
	push @out, qq{<text x="$width/2" y="70" text-anchor="middle" font-size="10" fill="#666">Staff notation and guitar chord charts from the recorded note chart</text>};

	# Guitar chord charts at the top: one grid cell per unique chord.
	my $dy = $header_h;
	for my $i (0 .. $#$chords) {
		my $row = int($i / $diagrams_per_row);
		my $col = $i % $diagrams_per_row;
		my $cx = $margin + $col * (($width - 2 * $margin) / $diagrams_per_row);
		push @out, studio_sheet_guitar_diagram_svg($chords->[$i], $cx + 10, $dy + $row * 160);
	}

	# Key signature glyph placement: a diatonic step inside each staff.
	my $sig_step = sub {
		my ($pc, $staff) = @_;
		my $entry = $sig->{flat} ? $SHEET_FLAT_SPELL[$pc] : $SHEET_SHARP_SPELL[$pc];
		my $letter = $entry->[0];
		if ($staff eq 'treble') {
			my $oct = $letter <= 3 ? 5 : 4;
			return $oct * 7 + $letter;
		}
		my $oct = $letter <= 3 ? 3 : 2;
		return $oct * 7 + $letter;
	};
	my $system_y = $header_h + $diagram_h;
	for my $sys (0 .. $systems - 1) {
		my $y0 = $system_y + $sys * $system_h;
		my $t_top = $y0 + 34;
		my $b_top = $y0 + 108;
		my $t_bottom_y = $t_top + 4 * $line_gap;
		my $b_bottom_y = $b_top + 4 * $line_gap;
		# staff lines
		for my $staff_top ($t_top, $b_top) {
			for my $l (0 .. 4) {
				my $ly = $staff_top + $l * $line_gap;
				push @out, sprintf(qq{<line x1="%d" y1="%d" x2="%d" y2="%d" stroke="#333" stroke-width="0.8"/>},
					$margin, $ly, $width - $margin, $ly);
			}
		}
		# clefs and key signature and time signature
		push @out, qq{<text x="} . ($margin + 4) . qq{" y="} . ($t_top + 27) . qq{" font-size="46" fill="$ink">\x{1D11E}</text>};
		push @out, qq{<text x="} . ($margin + 4) . qq{" y="} . ($b_top + 27) . qq{" font-size="46" fill="$ink">\x{1D122}</text>};
		my $sx = $margin + 46;
		for my $pc (@{ $sig->{accidentals} }) {
			my $glyph = $sig->{flat} ? "\x{266D}" : "\x{266F}";
			my $td = $sig_step->($pc, 'treble');
			my $ty = $t_bottom_y - ($td - $treble_bottom) * $step;
			push @out, qq{<text x="$sx" y="} . int($ty + 4) . qq{" font-size="16" fill="$ink">$glyph</text>};
			my $bd = $sig_step->($pc, 'bass');
			my $by = $b_bottom_y - ($bd - $bass_bottom) * $step;
			push @out, qq{<text x="$sx" y="} . int($by + 4) . qq{" font-size="16" fill="$ink">$glyph</text>};
			$sx += 10;
		}
		# time signature numbers (numerator over denominator)
		push @out, qq{<text x="} . ($sx + 10) . qq{" y="} . ($t_top + 18) . qq{" text-anchor="middle" font-size="18" font-weight="bold" fill="$ink">} . $score->{beats_per_bar} . qq{</text>};
		push @out, qq{<text x="} . ($sx + 10) . qq{" y="} . ($t_top + 36) . qq{" text-anchor="middle" font-size="18" font-weight="bold" fill="$ink">4</text>};
		push @out, qq{<text x="} . ($sx + 10) . qq{" y="} . ($b_top + 18) . qq{" text-anchor="middle" font-size="18" font-weight="bold" fill="$ink">} . $score->{beats_per_bar} . qq{</text>};
		push @out, qq{<text x="} . ($sx + 10) . qq{" y="} . ($b_top + 36) . qq{" text-anchor="middle" font-size="18" font-weight="bold" fill="$ink">4</text>};
		my $notes_x0 = $sx + 28;
		my $bars_width = ($width - $margin) - $notes_x0;
		my $this_bar_w = $bars_width / $bars_per_system;
		# bar lines and notes for the bars on this system
		for my $bi (0 .. $bars_per_system - 1) {
			my $bar_index = $sys * $bars_per_system + $bi;
			last if $bar_index >= scalar(@$bars);
			my $bar = $bars->[$bar_index];
			my $bx = $notes_x0 + $bi * $this_bar_w;
			my $is_last = ($bar_index == scalar(@$bars) - 1);
			push @out, sprintf(qq{<line x1="%.1f" y1="%d" x2="%.1f" y2="%d" stroke="#333" stroke-width="1"/>}, $bx, $t_top, $bx, $t_bottom_y);
			push @out, sprintf(qq{<line x1="%.1f" y1="%d" x2="%.1f" y2="%d" stroke="#333" stroke-width="1"/>}, $bx, $b_top, $bx, $b_bottom_y);
			if ($is_last) {
				push @out, sprintf(qq{<line x1="%.1f" y1="%d" x2="%.1f" y2="%d" stroke="#333" stroke-width="1"/>}, $bx + 4, $t_top, $bx + 4, $t_bottom_y);
				push @out, sprintf(qq{<line x1="%.1f" y1="%d" x2="%.1f" y2="%d" stroke="#333" stroke-width="1"/>}, $bx + 4, $b_top, $bx + 4, $b_bottom_y);
				push @out, sprintf(qq{<line x1="%.1f" y1="%d" x2="%.1f" y2="%d" stroke="#333" stroke-width="4"/>}, $bx + 9, $t_top, $bx + 9, $t_bottom_y);
				push @out, sprintf(qq{<line x1="%.1f" y1="%d" x2="%.1f" y2="%d" stroke="#333" stroke-width="4"/>}, $bx + 9, $b_top, $bx + 9, $b_bottom_y);
			}
			if ($bar->{chord}) {
				push @out, qq{<text x="} . int($bx + 6) . qq{" y="} . int($t_top - 8) . qq{" font-size="13" font-weight="bold" fill="#111">} . _studio_sheet_escape($bar->{chord}{symbol}) . qq{</text>};
			}
			my $empty = !@{ $bar->{events} || [] };
			if ($empty) {
				# a whole-bar rest in the treble staff
				my $ry = $t_top + 2 * $line_gap + 3;
				push @out, sprintf(qq{<rect x="%.1f" y="%d" width="12" height="5" fill="#333"/>}, $bx + $this_bar_w / 2 - 6, $ry);
			}
			for my $ev (@{ $bar->{events} || [] }) {
				my $frac = $ev->{beat} / $score->{beats_per_bar};
				my $x = $bx + 18 + $frac * ($this_bar_w - 24);
				my $beats = $ev->{beats};
				my $hollow = $beats >= 2 ? 1 : 0;
				my $no_stem = $beats >= 4 ? 1 : 0;
				my $y_lo; my $y_hi;
				# ledger lines and staff selection
				my @note_pos;
				for my $midi (@{ $ev->{midi} || [] }) {
					my $sp = _studio_sheet_spell($midi, $sig);
					my $staff = $midi >= 60 ? 'treble' : 'bass';
					my ($bottom_y, $bottom_step) = $staff eq 'treble' ? ($t_bottom_y, $treble_bottom) : ($b_bottom_y, $bass_bottom);
					my $y = $bottom_y - ($sp->{diatonic} - $bottom_step) * $step;
					my $d = $sp->{diatonic};
					my ($lo, $hi) = $staff eq 'treble' ? (30, 38) : (18, 26);
					if ($d < $lo) {
						for (my $ld = $lo - 2; $ld >= $d; $ld -= 2) {
							my $ly = $bottom_y - ($ld - $bottom_step) * $step;
							push @out, sprintf(qq{<line x1="%.1f" y1="%.1f" x2="%.1f" y2="%.1f" stroke="#444" stroke-width="1"/>},
								$x - 8, $ly, $x + 8, $ly);
						}
					}
					elsif ($d > $hi) {
						for (my $ld = $hi + 2; $ld <= $d; $ld += 2) {
							my $ly = $bottom_y - ($ld - $bottom_step) * $step;
							push @out, sprintf(qq{<line x1="%.1f" y1="%.1f" x2="%.1f" y2="%.1f" stroke="#444" stroke-width="1"/>},
								$x - 8, $ly, $x + 8, $ly);
						}
					}
					if ($sp->{accidental}) {
						my $glyph = $sp->{accidental} eq '#' ? "\x{266F}" : "\x{266D}";
						push @out, qq{<text x="} . int($x - 15) . qq{" y="} . int($y + 4) . qq{" font-size="13" fill="#111">$glyph</text>};
					}
					if (!defined $y_lo || $y > $y_lo) { $y_lo = $y; }
					if (!defined $y_hi || $y < $y_hi) { $y_hi = $y; }
					push @note_pos, $y;
				}
				for my $y (@note_pos) {
					my $fill = $hollow ? '#ffffff' : '#111111';
					push @out, sprintf(qq{<ellipse cx="%.1f" cy="%.1f" rx="5" ry="3.4" transform="rotate(-20 %.1f %.1f)" fill="%s" stroke="#111" stroke-width="1.1"/>},
						$x, $y, $x, $y, $fill);
				}
				if (!$no_stem && defined $y_hi) {
					my $stem_top = $y_hi - 26;
					my $stem_x = $x + 4.4;
					push @out, sprintf(qq{<line x1="%.1f" y1="%.1f" x2="%.1f" y2="%.1f" stroke="#111" stroke-width="1.2"/>},
						$stem_x, $y_hi, $stem_x, $stem_top);
					if ($beats <= 0.5) {
						push @out, sprintf(qq{<path d="M %.1f %.1f q 7 4 6 12" fill="none" stroke="#111" stroke-width="1.2"/>},
							$stem_x, $stem_top);
					}
				}
			}
		}
	}
	push @out, qq{<text x="$width/2" y="} . ($height - 14) . qq{" text-anchor="middle" font-size="9" fill="#777">} . _studio_sheet_escape('JawnOS Studio') . qq{</text>};
	push @out, qq{</g></svg>};
	return join("\n", @out) . "\n";
}

# ---- MusicXML export -------------------------------------------------------

sub _studio_sheet_pitch_xml {
	my ($midi, $sig) = @_;
	my $sp = _studio_sheet_spell($midi, $sig);
	my $step = $SHEET_LETTERS[ $sp->{letter} ];
	my $alter = $sp->{accidental} eq '#' ? 1 : ($sp->{accidental} eq 'b' ? -1 : 0);
	return '<pitch><step>' . $step . '</step>'
		. ($alter ? '<alter>' . $alter . '</alter>' : '')
		. '<octave>' . $sp->{octave} . '</octave></pitch>';
}

sub _studio_sheet_kind_xml {
	my ($quality) = @_;
	my %map = (
		'' => 'major', 'm' => 'minor', '5' => 'power', 'sus2' => 'suspended-second',
		'sus4' => 'suspended-fourth', 'dim' => 'diminished', 'aug' => 'augmented',
		'6' => 'major-sixth', 'm6' => 'minor-sixth', '7' => 'dominant',
		'maj7' => 'major-seventh', 'm7' => 'minor-seventh', 'm7b5' => 'half-diminished',
		'dim7' => 'diminished-seventh', 'mMaj7' => 'major-minor', '7sus4' => 'dominant',
		'9' => 'dominant-ninth', 'maj9' => 'major-ninth', 'm9' => 'minor-ninth',
	);
	my $kind = $map{$quality} || 'other';
	return '<kind text="' . _studio_sheet_escape($quality) . '">' . $kind . '</kind>';
}

sub _studio_sheet_duration_type {
	my ($beats) = @_;
	my %types = ( 4 => 'whole', 2 => 'half', 1 => 'quarter', 0.5 => 'eighth', 0.25 => '16th' );
	my $best = 'quarter';
	my $dist = 1e9;
	for my $b (keys %types) {
		my $diff = abs($beats - $b);
		if ($diff < $dist) { $dist = $diff; $best = $types{$b}; }
	}
	return $best;
}

sub studio_sheet_musicxml {
	my ($chart, %opts) = @_;
	my $score = studio_sheet_score($chart, %opts);
	my $sig = $score->{key_signature};
	my $divisions = 4;    # 16th notes per quarter beat
	my $bpb = $score->{beats_per_bar};
	my $clef_for = sub {
		my ($midi_min) = @_;
		return 'G' if $midi_min >= 60;
		return 'F';
	};
	my @out;
	push @out, qq{<?xml version="1.0" encoding="UTF-8"?>};
	push @out, qq{<!DOCTYPE score-partwise PUBLIC "-//Recordare//DTD MusicXML 3.1 Partwise//EN" "http://www.musicxml.org/dtds/partwise.dtd">};
	push @out, qq{<score-partwise version="3.1">};
	push @out, qq{  <work><work-title>} . _studio_sheet_escape($score->{title}) . qq{</work-title></work>};
	push @out, qq{  <identification><encoding><software>JawnOS Studio</software></encoding></identification>};
	push @out, qq{  <part-list><score-part id="P1"><part-name>} . _studio_sheet_escape($score->{title}) . qq{</part-name></score-part></part-list>};
	push @out, qq{  <part id="P1">};
	for my $bar (@{ $score->{bars} }) {
		push @out, qq{    <measure number="} . $bar->{number} . qq{">};
		if ($bar->{number} == 1) {
			push @out, qq{      <attributes><divisions>$divisions</divisions><key><fifths>} . $sig->{fifths} . qq{</fifths></key>} .
				qq{<time><beats>$bpb</beats><beat-type>4</beat-type></time><staves>2</staves>} .
				qq{<clef number="1"><sign>G</sign><line>2</line></clef><clef number="2"><sign>F</sign><line>4</line></clef></attributes>};
		}
		if ($bar->{chord}) {
			my $c = $bar->{chord};
			my $root_sp = _studio_sheet_spell($c->{root} + 60, $sig);
			my $step = $SHEET_LETTERS[ $root_sp->{letter} ];
			my $alter = $root_sp->{accidental} eq '#' ? 1 : ($root_sp->{accidental} eq 'b' ? -1 : 0);
			my $harm = qq{      <harmony><root><root-step>$step</root-step>};
			$harm .= qq{<root-alter>$alter</root-alter>} if $alter;
			$harm .= qq{</root>} . _studio_sheet_kind_xml($c->{quality});
			if (defined $c->{bass} && $c->{bass} != $c->{root}) {
				my $bsp = _studio_sheet_spell($c->{bass} + 60, $sig);
				my $bstep = $SHEET_LETTERS[ $bsp->{letter} ];
				my $balter = $bsp->{accidental} eq '#' ? 1 : ($bsp->{accidental} eq 'b' ? -1 : 0);
				$harm .= qq{<bass><bass-step>$bstep</bass-step>} . ($balter ? qq{<bass-alter>$balter</bass-alter>} : '') . qq{</bass>};
			}
			$harm .= qq{</harmony>};
			push @out, $harm;
		}
		my @events = @{ $bar->{events} || [] };
		my $write_staff = sub {
			my ($staff_filter) = @_;
			my $cursor = 0;
			for my $ev (@events) {
				my @midi = grep { ($_ >= 60 ? 'treble' : 'bass') eq $staff_filter } @{ $ev->{midi} || [] };
				next unless @midi;
				my $start = int($ev->{beat} * $divisions + 0.5);
				my $dur = int($ev->{beats} * $divisions + 0.5);
				$dur = 1 if $dur < 1;
				if ($start > $cursor) {
					my $gap = $start - $cursor;
					push @out, qq{      <forward><duration>$gap</duration></forward>};
					$cursor = $start;
				}
				elsif ($start < $cursor) {
					$start = $cursor;
				}
				my $type = _studio_sheet_duration_type($ev->{beats});
				for my $i (0 .. $#midi) {
					my $staff = $staff_filter eq 'treble' ? 1 : 2;
					push @out, qq{      <note>} . ($i > 0 ? qq{<chord/>} : '')
						. _studio_sheet_pitch_xml($midi[$i], $sig)
						. qq{<duration>$dur</duration><voice>1</voice><type>$type</type><staff>$staff</staff></note>};
				}
				$cursor = $start + $dur;
			}
			my $bar_divs = $bpb * $divisions;
			if ($cursor < $bar_divs) {
				my $rest = $bar_divs - $cursor;
				push @out, qq{      <note><rest/><duration>$rest</duration><voice>1</voice><type>} . _studio_sheet_duration_type($rest / $divisions) . qq{</type></note>};
			}
		};
		$write_staff->('treble');
		if (grep { grep { $_ < 60 } @{ $_->{midi} || [] } } @events) {
			push @out, qq{      <backup><duration>} . ($bpb * $divisions) . qq{</duration></backup>};
			$write_staff->('bass');
		}
		push @out, qq{    </measure>};
	}
	push @out, qq{  </part>};
	push @out, qq{</score-partwise>};
	return join("\n", @out) . "\n";
}

1;
