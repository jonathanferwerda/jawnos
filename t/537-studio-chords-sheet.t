# tests-for: lib/JawnOS/Domain/StudioNotes.pm lib/JawnOS/Domain/StudioSheet.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_studio_notes.pm lib/JawnOS/Routes/manager_studio_notes.pm public/js/manager/studio/18_note_chart.js public/js/manager/studio/26_sheet.js public/js/manager/studio.js perl/help/topics_apps.pl docs/studio-audio-roadmap.md
# covers:    Chord recognition (triads, sus, power, 6/7/9/11/13, altered and
#            slash chords), the progression-following companion, guitar
#            fingerings, key signature spelling, the bar-quantized sheet score,
#            staff/guitar SVG and MusicXML, the browser chord mirror and the
#            Sheet dialog/route hooks.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use RepoSource qw(repo_root);

my $root = repo_root();
require "$root/lib/JawnOS/Domain/StudioNotes.pm";
require "$root/lib/JawnOS/Domain/StudioSheet.pm";

sub chord_of {
	my ($notes, $bass) = @_;
	return subs::studio_notes_chord_detect($notes, { bass => $bass });
}

my $REAL_RATE = 4000;

sub realistic_pcm {
	my ($kind, $midis, $dur) = @_;
	my $n = int($REAL_RATE * $dur);
	my @h = $kind eq 'guitar'
		? ( 1.0, 0.72, 0.52, 0.38, 0.26, 0.18, 0.12, 0.08 )
		: ( 1.0, 0.62, 0.35, 0.22, 0.14, 0.09, 0.06, 0.04 );
	my $strum = $kind eq 'guitar' ? 0.018 : 0.004;
	my $decay = $kind eq 'guitar' ? 1.8 : 1.1;
	my @s = (0) x ($n + int($REAL_RATE * $strum * scalar(@$midis)) + 16);
	my $i = 0;
	for my $m (sort { $a <=> $b } @$midis) {
		my $f0 = subs::studio_notes_midi_hz($m);
		my $amp = 0.7 / (1 + 0.1 * $i);
		my $off = int($REAL_RATE * $strum * $i);
		$i++;
		for my $hi (0 .. $#h) {
			my $harm = $hi + 1;
			my $f = $f0 * $harm;
			last if $f > $REAL_RATE / 2 * 0.92;
			my $a = $amp * $h[$hi];
			for my $j (0 .. $n - 1) {
				my $t = $j / $REAL_RATE;
				$s[$off + $j] += $a * exp(-$harm * $decay * $t) * sin(2 * 3.141592653589793 * $f * $t);
			}
		}
	}
	my $peak = 0;
	for my $v (@s) { my $a = abs($v); $peak = $a if $a > $peak; }
	$peak ||= 1;
	return join('', map {
		my $x = $_ / $peak * 0.8;
		$x = 1 if $x > 1;
		$x = -1 if $x < -1;
		pack('s<', int($x * 32767));
	} @s);
}

sub pcm_wav {
	my ($pcm) = @_;
	my $fmt = pack('vvVVvv', 1, 1, $REAL_RATE, $REAL_RATE * 2, 2, 16);
	return 'RIFF' . pack('V', 4 + 8 + 16 + 8 + length($pcm)) . 'WAVE'
		. 'fmt ' . pack('V', 16) . $fmt
		. 'data' . pack('V', length($pcm)) . $pcm;
}

sub realistic_wav {
	my ($kind, $midis, $dur) = @_;
	return pcm_wav(realistic_pcm($kind, $midis, $dur));
}

# ---- chord recognition -----------------------------------------------------
my @cases = (
	[ 'C major', [ 60, 64, 67 ], 60, 'C' ],
	[ 'A minor', [ 57, 60, 64 ], 57, 'Am' ],
	[ 'Cmaj7', [ 60, 64, 67, 71 ], 60, 'Cmaj7' ],
	[ 'C9', [ 60, 64, 67, 70, 74 ], 60, 'C9' ],
	[ 'C13', [ 60, 64, 67, 69, 70, 74 ], 60, 'C13' ],
	[ 'Csus2', [ 60, 62, 67 ], 60, 'Csus2' ],
	[ 'Csus4', [ 60, 65, 67 ], 60, 'Csus4' ],
	[ 'C5 power', [ 60, 67 ], 60, 'C5' ],
	[ 'F#m7b5', [ 54, 57, 60, 64 ], 54, 'F#m7b5' ],
	[ 'Cmaj7#11', [ 60, 64, 66, 67, 71 ], 60, 'Cmaj7#11' ],
	[ 'C7b9', [ 60, 64, 67, 70, 73 ], 60, 'C7b9' ],
	[ 'C add9', [ 60, 62, 64, 67 ], 60, 'Cadd9' ],
	[ 'Bb major', [ 58, 62, 65 ], 58, 'Bb' ],
	[ 'C/G slash', [ 55, 60, 64, 67 ], 55, 'C/G' ],
	[ 'Am7', [ 57, 60, 64, 67 ], 57, 'Am7' ],
	[ 'C6', [ 60, 64, 67, 69 ], 60, 'C6' ],
);
for my $case (@cases) {
	my ($label, $notes, $bass, $want) = @$case;
	my $c = chord_of($notes, $bass);
	ok($c, "$label is recognised");
	is($c->{symbol}, $want, "$label is named $want");
	cmp_ok($c->{confidence}, '>', 0.5, "$label has confidence");
}
my $single = chord_of([ 60 ], 60);
is($single, undef, 'a single note is not a chord');
my $empty = chord_of([], 60);
is($empty, undef, 'no notes is not a chord');
my $c_bass = chord_of({ notes => [ 57, 60, 64, 67 ], bass => 60 }, undef);
is($c_bass->{symbol}, 'C6', 'the bass picks C6 over Am7 when C is in the bass');
my $a_bass = chord_of({ notes => [ 57, 60, 64, 67 ], bass => 57 }, undef);
is($a_bass->{symbol}, 'Am7', 'the bass picks Am7 when A is in the bass');

# ---- realistic plucked-guitar and struck-piano fixtures --------------------
# Harmonics, decay and strum spread across real voicings: this is where
# spectral leakage and octave dedup used to corrupt the chord or the bass.
my @real = (
	[ 'guitar open G', 'guitar', [ 43, 47, 50, 55, 59, 67 ], 'G' ],
	[ 'guitar F barre', 'guitar', [ 41, 48, 53, 57, 60, 65 ], 'F' ],
	[ 'guitar open Em', 'guitar', [ 40, 47, 52, 55, 59, 64 ], 'Em' ],
	[ 'guitar open Am', 'guitar', [ 45, 52, 57, 60, 64 ], 'Am' ],
	[ 'guitar Cmaj7#11', 'guitar', [ 48, 52, 55, 59, 66 ], 'Cmaj7#11' ],
	[ 'guitar E7#9', 'guitar', [ 40, 47, 52, 56, 62, 67 ], 'E7#9' ],
	[ 'piano Cmaj7', 'piano', [ 48, 55, 59, 64 ], 'Cmaj7' ],
	[ 'piano F#m7b5', 'piano', [ 42, 48, 52, 57 ], 'F#m7b5' ],
	[ 'piano Dmaj9', 'piano', [ 38, 45, 54, 61, 64 ], 'Dmaj9' ],
	[ 'piano C9', 'piano', [ 36, 46, 52, 55, 62, 64 ], 'C9' ],
);
for my $case (@real) {
	my ($label, $kind, $midis, $want) = @$case;
	my ($ch, $err) = subs::studio_notes_analyze_wav(realistic_wav($kind, $midis, 1.4), max_seconds => 20);
	ok($ch, "$label realistic audio is analysed") or diag($err // '');
	is($ch->{progression}[0], $want, "$label realistic chord is $want")
		or diag('got: ' . join(' | ', @{ $ch->{progression} || [] }));
}
my $prog_pcm = realistic_pcm('guitar', [ 43, 47, 50, 55, 59, 67 ], 1.4)
	. realistic_pcm('guitar', [ 41, 48, 53, 57, 60, 65 ], 1.4)
	. realistic_pcm('guitar', [ 45, 52, 57, 60, 64 ], 1.4);
my ($prog_chart) = subs::studio_notes_analyze_wav(pcm_wav($prog_pcm), max_seconds => 20);
is_deeply($prog_chart->{progression}, [ 'G', 'F', 'Am' ],
	'realistic guitar G-F-Am progression ignores transition blips');

# ---- chart annotation, merge and progression-following companion -----------
my $chart = {
	version => 1, duration => 4, start => 0,
	chroma => [ 1, 0, 0, 0, 0.6, 0, 0, 0.6, 0, 0, 0, 0 ],
	key => { tonic => 0, mode => 'major' },
	segments => [
		{ t => 0, d => 2, notes => [ 60, 64, 67, 71 ], bass => 60, conf => 1 },
		{ t => 2, d => 2, notes => [ 53, 57, 60 ], bass => 53, conf => 1 },
	],
};
subs::studio_notes_chords($chart);
is($chart->{progression}[0], 'Cmaj7', 'segment one is Cmaj7');
is($chart->{progression}[1], 'F', 'segment two is F major');
is($chart->{segments}[0]{chord}{symbol}, 'Cmaj7', 'the segment carries its chord');
is($chart->{segments}[1]{chord}{symbol}, 'F', 'the second segment carries its chord');

my $comp = subs::studio_notes_companion($chart, bpm => 120, beats_per_bar => 4, bars => 2, start => 0);
is($comp->{followed}, 1, 'the companion follows the detected progression');
is_deeply($comp->{progression}, [ 'Cmaj7', 'F' ], 'the companion progression is Cmaj7 then F');
is($comp->{chords}[0]{source}, 'detected', 'the first bar chord came from the chart');
is($comp->{chords}[0]{symbol}, 'Cmaj7', 'the first bar plays Cmaj7');
is($comp->{chords}[1]{symbol}, 'F', 'the second bar plays F');
my $bar1_has_b = 0;
my $bar2_has_f = 0;
for my $n (@{ $comp->{notes} }) {
	$bar1_has_b = 1 if $n->{t} < 4 && ($n->{n} % 12) == 11;
	$bar2_has_f = 1 if $n->{t} >= 4 && ($n->{n} % 12) == 5;
}
ok($bar1_has_b, 'the Cmaj7 bar includes its major seventh (B)');
ok($bar2_has_f, 'the F bar includes its root (F)');
my $key_only = subs::studio_notes_companion(undef, key => 'C major', bars => 2, bpm => 120);
is($key_only->{followed}, 0, 'a key-only companion is not following a chart');
ok(scalar(@{ $key_only->{notes} }) > 0, 'the key-only fallback still writes notes');

my ($sum, $sum_err) = subs::studio_notes_chart_merge(undef, $chart, { take_key => '1:0', channel => 1, take => 0, start => 0 });
is($sum_err, undef, 'the song summary merges without error');
is_deeply($sum->{progression}, [ 'Cmaj7', 'F' ], 'the song summary keeps the progression');
is($sum->{chord_chart}[0]{symbol}, 'Cmaj7', 'the summary chord chart lists each chord once');
my $summary_comp = subs::studio_notes_companion($sum, bpm => 120, beats_per_bar => 4, bars => 2);
is($summary_comp->{followed}, 1, 'the companion follows a song summary progression too');

# ---- guitar fingerings -----------------------------------------------------
for my $case (@cases) {
	my ($label, $notes, $bass, $want) = @$case;
	next if $label =~ /slash/;
	my $c = chord_of($notes, $bass);
	my $f = subs::studio_notes_guitar_fingering($c);
	is(scalar @{ $f->{frets} }, 6, "$label has six guitar strings");
	my $sounding = grep { $_ >= 0 } @{ $f->{frets} };
	cmp_ok($sounding, '>=', 2, "$label fingering sounds at least two strings");
	cmp_ok($f->{base_fret}, '>=', 1, "$label base fret is valid");
	my $expected = {};
	for my $iv (@{ $c->{intervals} }) { $expected->{ ($c->{root} + $iv) % 12 } = 1; }
	$expected->{ $c->{bass} } = 1 if defined $c->{bass};
	my $all_in = 1;
	for my $m (@{ $f->{midi} }) {
		$all_in = 0 unless $expected->{ $m % 12 };
	}
	my %got = map { $_ => 1 } @{ $f->{covered} || [] };
	my $covered = scalar keys %got;
	ok($all_in, "$label fingering uses only the chord's pitch classes");
	cmp_ok($covered, '>=', 2, "$label fingering covers chord tones");
}
my $c_fing = subs::studio_notes_guitar_fingering(chord_of([ 60, 64, 67 ], 60));
ok($c_fing->{bass_ok}, 'the C major fingering puts C in the bass');
my $weird = subs::studio_notes_guitar_fingering(chord_of([ 60, 61, 63, 66, 68, 71 ], 60));
is(scalar @{ $weird->{frets} }, 6, 'a cluster chord still returns six strings');

# ---- key signatures and spelling -------------------------------------------
my $c_sig = subs::studio_sheet_key_signature({ tonic => 0, mode => 'major' });
is($c_sig->{fifths}, 0, 'C major has no accidentals');
is($c_sig->{label}, 'C major', 'C major is labelled');
my $g_sig = subs::studio_sheet_key_signature({ tonic => 7, mode => 'major' });
is($g_sig->{fifths}, 1, 'G major has one sharp');
is($g_sig->{accidentals}[0], 5, 'G major sharpens F');
my $f_sig = subs::studio_sheet_key_signature({ tonic => 5, mode => 'major' });
is($f_sig->{fifths}, -1, 'F major has one flat');
is($f_sig->{accidentals}[0], 11, 'F major flats B');
is($f_sig->{flat}, 1, 'F major spells flats');
my $bb_sig = subs::studio_sheet_key_signature({ tonic => 10, mode => 'major' });
is($bb_sig->{fifths}, -2, 'Bb major has two flats');
my $amin_sig = subs::studio_sheet_key_signature({ tonic => 9, mode => 'minor' });
is($amin_sig->{fifths}, 0, 'A minor has no accidentals');
my $dmin_sig = subs::studio_sheet_key_signature({ tonic => 2, mode => 'minor' });
is($dmin_sig->{fifths}, -1, 'D minor has one flat');
is(subs::_studio_sheet_spell(61, $f_sig)->{name}, 'Db4', 'F major spells MIDI 61 as Db4');
my $d_sig = subs::studio_sheet_key_signature({ tonic => 2, mode => 'major' });
is(subs::_studio_sheet_spell(61, $d_sig)->{name}, 'C#4', 'D major spells MIDI 61 as C#4');

# ---- sheet score, staff SVG and MusicXML -----------------------------------
my $score = subs::studio_sheet_score($chart, title => '<Test & Song>', bpm => 120, beats_per_bar => 4);
is(scalar @{ $score->{bars} }, 2, 'two bars of 4/4 cover the four seconds');
is($score->{bars}[0]{chord}{symbol}, 'Cmaj7', 'bar one carries Cmaj7');
is($score->{bars}[1]{chord}{symbol}, 'F', 'bar two carries F');
is(scalar @{ $score->{bars}[0]{events} }, 1, 'bar one has one stacked chord event');
is_deeply($score->{bars}[0]{events}[0]{midi}, [ 60, 64, 67, 71 ], 'bar one event holds the four chord notes');
is($score->{bars}[0]{events}[0]{names}[0], 'C4', 'the event names the note in the key');
is_deeply($score->{progression}, [ 'Cmaj7', 'F' ], 'the score progression matches the chart');
is(scalar @{ $score->{chords} }, 2, 'two unique chords have diagrams');
ok(ref $score->{chords}[0]{fingering}{frets} eq 'ARRAY', 'each sheet chord carries a guitar fingering');

my $svg = subs::studio_sheet_svg($chart, title => '<Test & Song>', bpm => 120, beats_per_bar => 4);
like($svg, qr/^<svg\b.*<\/svg>\s*\z/s, 'the staff sheet is one SVG document');
like($svg, qr/&lt;Test &amp; Song&gt;/, 'the title is XML-escaped in the SVG');
unlike($svg, qr/<Test & Song>/, 'the raw title never reaches the SVG');
like($svg, qr/studio_sheet_diagram/, 'the sheet draws guitar chord diagrams');
like($svg, qr/<ellipse/, 'the staff draws noteheads');
like($svg, qr/<line /, 'the staff draws staff/bar lines');
like($svg, qr/Cmaj7/, 'the chord symbol is drawn over the bar');
like($svg, qr/C major/, 'the key is shown');
my $diagrams = () = $svg =~ /class="studio_sheet_diagram"/g;
is($diagrams, 2, 'one guitar chord diagram per unique chord');
like($svg, qr/\x{1D11E}/, 'a treble clef is drawn');

my $xml = subs::studio_sheet_musicxml($chart, title => '<Test & Song>', bpm => 120, beats_per_bar => 4);
like($xml, qr/<score-partwise/, 'MusicXML is partwise');
like($xml, qr/&lt;Test &amp; Song&gt;/, 'the title is XML-escaped in MusicXML');
like($xml, qr/<fifths>0<\/fifths>/, 'MusicXML carries the key signature');
like($xml, qr/<harmony>.*<root-step>C<\/root-step>.*<\/harmony>/s, 'MusicXML carries the C chord harmony');
like($xml, qr/<kind text="">major<\/kind>/, 'MusicXML carries the chord quality');
like($xml, qr/<measure number="1">/, 'MusicXML has bar one');
like($xml, qr/<measure number="2">/, 'MusicXML has bar two');
like($xml, qr/<note>.*<pitch><step>C<\/step><octave>4<\/octave><\/pitch>/s, 'MusicXML writes a C4 pitch');

my $sum_score = subs::studio_sheet_score($sum, title => 'Summary Song', bpm => 120, beats_per_bar => 4);
is(scalar @{ $sum_score->{bars} }, 2, 'a song summary renders the same two bars');
is($sum_score->{bars}[0]{chord}{symbol}, 'Cmaj7', 'a summary sheet keeps its first chord');

# ---- the browser chord mirror under node -----------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 13 unless $node && -x $node;
	my $harness = <<'JS';
var fs = require('fs'), vm = require('vm');
var code = fs.readFileSync(process.argv[2], 'utf8');
var sandbox = {
	console: console, Math: Math, isFinite: isFinite, Number: Number,
	Object: Object, Array: Array, Float32Array: Float32Array,
	Float64Array: Float64Array, Uint16Array: Uint16Array, Date: Date,
	setTimeout: function (fn) { fn(); }
};
vm.createContext(sandbox); vm.runInContext(code, sandbox);
function chord(name, notes, bass) {
	var c = sandbox.studioNoteChartChordDetect(notes, { bass: bass });
	console.log(name + '|' + (c ? c.symbol : 'null'));
}
chord('maj7', [60, 64, 67, 71], 60);
chord('c9', [60, 64, 67, 70, 74], 60);
chord('c13', [60, 64, 67, 69, 70, 74], 60);
chord('sus2', [60, 62, 67], 60);
chord('m7b5', [54, 57, 60, 64], 54);
chord('slash', [55, 60, 64, 67], 55);
chord('c6', [60, 64, 67, 69], 60);
chord('am7', [57, 60, 64, 67], 57);
chord('maj7#11', [60, 64, 66, 67, 71], 60);
chord('single', [60], 60);
function tone(freqs, dur, rate) {
	var n = Math.floor(rate * dur), a = new Float32Array(n);
	for (var i = 0; i < n; i++) {
		var v = 0;
		for (var j = 0; j < freqs.length; j++) { v += 0.20 * Math.sin(2 * Math.PI * freqs[j] * i / rate); }
		a[i] = v;
	}
	return a;
}
function join(parts) {
	var total = 0, i;
	for (i = 0; i < parts.length; i++) { total += parts[i].length; }
	var all = new Float32Array(total), off = 0;
	for (i = 0; i < parts.length; i++) { all.set(parts[i], off); off += parts[i].length; }
	return all;
}
var rate = 4000;
var chart = sandbox.studioNoteChartAnalyzeSamples(join([
	tone([261.63, 329.63, 392.00, 493.88], 1, rate),
	tone([349.23, 440.00, 523.25], 1, rate)
]), rate);
console.log('progression|' + (chart.progression || []).join(','));
console.log('segments|' + chart.segments.length);
var merged = sandbox.studioNoteChartMerge(null, chart, { take_key: '1:0', channel: 1, take: 0, start: 0 });
console.log('merged|' + (merged.progression || []).join(','));
function realistic(kind, midis, dur) {
	var r = 4000, n = Math.floor(r * dur), out = new Float32Array(n);
	var h = kind === 'guitar' ? [1,0.72,0.52,0.38,0.26,0.18,0.12,0.08] : [1,0.62,0.35,0.22,0.14,0.09,0.06,0.04];
	var st = kind === 'guitar' ? 0.018 : 0.004, dec = kind === 'guitar' ? 1.8 : 1.1;
	var i = 0;
	midis.slice().sort(function (a, b) { return a - b; }).forEach(function (midi) {
		var f0 = 440 * Math.pow(2, (midi - 69) / 12), amp = 0.7 / (1 + 0.1 * i);
		var off = Math.floor(r * st * i); i++;
		for (var hi = 0; hi < h.length; hi++) {
			var harm = hi + 1, f = f0 * harm, a = amp * h[hi];
			if (f > r / 2 * 0.92) { break; }
			for (var j = 0; j < n && off + j < out.length; j++) {
				out[off + j] += a * Math.exp(-harm * dec * j / r) * Math.sin(2 * Math.PI * f * j / r);
			}
		}
	});
	return out;
}
var rchart = sandbox.studioNoteChartAnalyzeSamples(join([
	realistic('guitar', [43, 47, 50, 55, 59, 67], 1.4),
	realistic('guitar', [41, 48, 53, 57, 60, 65], 1.4),
	realistic('guitar', [45, 52, 57, 60, 64], 1.4)
]), rate);
console.log('realistic|' + (rchart.progression || []).join(','));
JS
	my ($hh, $hfile) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $hh $harness;
	close $hh;
	my @out = split /\n/, `"$node" "$hfile" "$root/public/js/manager/studio/18_note_chart.js" 2>&1`;
	my %got;
	for my $line (@out) {
		my ($k, $v) = split /\|/, $line, 2;
		$got{$k} = $v if defined $k;
	}
	is($got{maj7}, 'Cmaj7', 'JS chord mirror names Cmaj7');
	is($got{c9}, 'C9', 'JS chord mirror names C9');
	is($got{c13}, 'C13', 'JS chord mirror names C13');
	is($got{sus2}, 'Csus2', 'JS chord mirror names Csus2');
	is($got{m7b5}, 'F#m7b5', 'JS chord mirror names F#m7b5');
	is($got{slash}, 'C/G', 'JS chord mirror names the slash chord C/G');
	is($got{c6}, 'C6', 'JS chord mirror names C6');
	is($got{am7}, 'Am7', 'JS chord mirror names Am7');
	is($got{'maj7#11'}, 'Cmaj7#11', 'JS chord mirror names Cmaj7#11');
	is($got{single}, 'null', 'JS chord mirror refuses a single note');
	like($got{progression} // '', qr/Cmaj7.*F/, 'JS chart carries the Cmaj7 to F progression');
	like($got{merged} // '', qr/Cmaj7.*F/, 'JS chart merge keeps the progression');
	is($got{realistic} // '', 'G,F,Am', 'JS realistic guitar G-F-Am progression is right');
}

# ---- routes, controller, dialog, help and docs -----------------------------
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::StudioSheet/, 'Loader maps the StudioSheet module');
like($loader, qr/studio_notes_chord_detect/, 'Loader maps chord detection');
like($loader, qr/studio_sheet_svg/, 'Loader maps the staff SVG renderer');
like($loader, qr/studio_notes_guitar_fingering/, 'Loader maps the guitar fingering search');
my $routes = read_file("$root/lib/JawnOS/Routes/manager_studio_notes.pm");
like($routes, qr{44053.*'/manager/studio/sheet'}, 'GET sheet route is declared');
like($routes, qr{44054.*'/manager/studio/sheet'}, 'POST sheet route is declared');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_studio_notes.pm");
like($controller, qr/sub action_44053/, 'the sheet read action exists');
like($controller, qr/sub action_44054/, 'the sheet write action exists');
like($controller, qr/studio_notes_sheet_respond/, 'the controller renders the sheet response');
like($controller, qr/studio_notes_song_music/, 'the controller reads the song tempo/meter/key');
like($controller, qr/ref \$decoded->\{'takes'\} eq 'HASH'/, 'POST sheet accepts an unsaved song summary chart');
like($controller, qr/studio_notes_chart_bars/, 'the companion defaults to the chart progression length');
my $js_part = read_file("$root/public/js/manager/studio/26_sheet.js");
like($js_part, qr/#studio_sheet/, 'the Sheet button is installed in the dialog part');
like($js_part, qr{/manager/studio/sheet}, 'the dialog fetches the sheet route');
like($js_part, qr/data\.chart_json = JSON\.stringify\(chart\)/, 'the dialog sends the local chart for an unsaved song');
like($js_part, qr/#studio_sheet_download_svg/, 'the dialog has an SVG download');
like($js_part, qr/#studio_sheet_download_xml/, 'the dialog has a MusicXML download');
like($js_part, qr/studioSheetDownload\('musicxml'\)/, 'the MusicXML download is wired');
my $index = read_file("$root/public/js/manager/studio.js");
like($index, qr/26_sheet\.js\s+- the Sheet dialog/, 'the Studio manifest names the Sheet part');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/treble and bass grand staff/, 'the Studio help describes the grand staff');
like($help, qr/guitar chord diagrams/, 'the Studio help describes the guitar chord charts');
like($help, qr/Cmaj7, F#m7b5, Csus2/, 'the Studio help names non-standard chords');
like($help, qr/follows the detected chord progression/, 'the Studio help says the companion follows chords');
like($help, qr/MusicXML/, 'the Studio help names MusicXML');
like($help, qr/Sheet dialog downloads the same view as SVG and as MusicXML/, 'the Studio help describes the Sheet dialog');
my $doc = read_file("$root/docs/studio-audio-roadmap.md");
like($doc, qr/lib\/JawnOS\/Domain\/StudioSheet\.pm/, 'the roadmap names StudioSheet');
like($doc, qr/guitar chord diagrams/, 'the roadmap describes the guitar chord charts');

done_testing();
