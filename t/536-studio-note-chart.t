# tests-for: lib/JawnOS/Domain/StudioNotes.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_studio_notes.pm lib/JawnOS/Routes/manager_studio_notes.pm lib/JawnOS/Routes.pm lib/JawnOS/Controller/manager_misc9.pm public/js/manager/studio/18_note_chart.js public/js/manager/studio/01_transport.js public/js/manager/studio.js perl/help/topics_apps.pl docs/studio-audio-roadmap.md
# covers:    The invisible note chart behind a recorded Studio take: a WAV/PCM16
#            take is read into a note/key chart (notes played, chroma, Krumhansl
#            major/minor key), the chart is validated and merged per take, and
#            the companion generator writes a bass + chord pad in the detected
#            key. The browser's matching detector is run under node; the new
#            routes/controller and the save/decode hooks are pinned here.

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

# ---- a WAV fixture builder -------------------------------------------------
sub make_wav {
	my ($rate, $chords, %opts) = @_;
	my $channels = $opts{channels} || 1;
	my $bits = $opts{bits} || 16;
	my $float = $opts{float} ? 1 : 0;
	my $format = $float ? 3 : 1;
	my @mono;
	for my $ch (@$chords) {
		my ($freqs, $dur) = @$ch;
		my $n = int($rate * $dur);
		for my $i (0 .. $n - 1) {
			my $v = 0;
			for my $f (@$freqs) {
				$v += 0.25 * sin(2 * 3.141592653589793 * $f * $i / $rate);
			}
			push @mono, $v;
		}
	}
	my $packed = '';
	if ($float) {
		$packed = join('', map { pack('f<', $_) } @mono);
	}
	elsif ($bits == 16) {
		$packed = join('', map { pack('s<', int($_ * 32767)) } @mono);
	}
	elsif ($bits == 24) {
		$packed = join('', map {
			my $n = int($_ * 8388607);
			$n += 16777216 if $n < 0;
			pack('C3', $n & 0xFF, ($n >> 8) & 0xFF, ($n >> 16) & 0xFF);
		} @mono);
	}
	if ($channels > 1) {
		my $per = length($packed) / scalar(@mono);
		my $out = '';
		for my $i (0 .. $#mono) {
			$out .= substr($packed, $i * $per, $per) x $channels;
		}
		$packed = $out;
	}
	my $block = $channels * ($bits / 8);
	my $byte_rate = $rate * $block;
	my $fmt = pack('vvVVvv', $format, $channels, $rate, $byte_rate, $block, $bits);
	return "RIFF" . pack('V', 4 + 8 + 16 + 8 + length($packed)) . "WAVE"
		. "fmt " . pack('V', 16) . $fmt
		. "data" . pack('V', length($packed)) . $packed;
}

sub pcm16le {
	my ($rate, $chords) = @_;
	my @s;
	for my $ch (@$chords) {
		my ($freqs, $dur) = @$ch;
		my $n = int($rate * $dur);
		for my $i (0 .. $n - 1) {
			my $v = 0;
			for my $f (@$freqs) { $v += 0.25 * sin(2 * 3.141592653589793 * $f * $i / $rate); }
			push @s, $v;
		}
	}
	return join('', map { pack('s<', int($_ * 32767)) } @s);
}

my ($C4, $E4, $G4) = (261.63, 329.63, 392.00);
my ($F4, $A4n, $C5) = (349.23, 440.00, 523.25);
my ($G4c, $B4, $D5) = (392.00, 493.88, 587.33);
my ($A3, $A4m, $E4m) = (220.00, 440.00, 329.63);

# ---- WAV handling ----------------------------------------------------------
my $wav_major = make_wav(8000, [
	[ [ $C4, $E4, $G4 ], 1 ],
	[ [ $F4, $A4n, $C5 ], 1 ],
	[ [ $G4c, $B4, $D5 ], 1 ],
	[ [ $C4, $E4, $G4 ], 1 ],
]);
my ($info, $ierr) = subs::studio_notes_wav_info($wav_major);
ok($info, 'a 16-bit mono WAV parses') or diag($ierr // '');
is($info->{rate}, 8000, 'the WAV rate is read');
is($info->{channels}, 1, 'the WAV channels are read');
is($info->{bits}, 16, 'the WAV width is read');
is($info->{frames}, 32000, 'the WAV frame count is read');

my ($dec, $derr) = subs::studio_notes_wav_decode($wav_major, max_seconds => 1);
ok($dec && $dec->{rate} > 0, 'the WAV decodes to mono analysis samples') or diag($derr // '');
ok($dec->{rate} <= 4000, 'the decode decimates to 4 kHz or less');

my $wav_stereo = make_wav(16000, [ [ [$C4], 0.5 ] ], channels => 2, bits => 24);
my ($s24, $s24err) = subs::studio_notes_wav_info($wav_stereo);
ok($s24, 'a 24-bit stereo WAV parses') or diag($s24err // '');
is($s24->{channels}, 2, 'stereo channels are read');
is($s24->{bits}, 24, '24-bit width is read');

my $wav_float = make_wav(8000, [ [ [ $A4m ], 0.5 ] ], float => 1, bits => 32);
my ($sflt, $flterr) = subs::studio_notes_wav_info($wav_float);
ok($sflt, 'a 32-bit float WAV parses') or diag($flterr // '');
is($sflt->{format}, 3, 'the float format is recognised');

my ($bad, $bad_err) = subs::studio_notes_wav_info('not a wav at all');
ok(!$bad && $bad_err, 'a non-WAV is refused with a reason');
my ($not_wav, $nw_err) = subs::studio_notes_analyze_wav('RIFFxxxxWAVE');
ok(!$not_wav && $nw_err, 'a broken WAV is refused by the analyser');

# ---- the detector ----------------------------------------------------------
my ($chart, $cerr) = subs::studio_notes_analyze_wav($wav_major);
ok($chart, 'the C major progression is charted') or diag($cerr // '');
is($chart->{key}{label}, 'C major', 'the key is C major');
cmp_ok($chart->{key}{confidence}, '>', 0.6, 'the key confidence is strong');
is($chart->{key}{relative}{label}, 'A minor', 'C major names its relative A minor');
cmp_ok(scalar @{ $chart->{segments} }, '>=', 3, 'the chord changes are segments');
cmp_ok($chart->{duration}, '>=', 3.5, 'the chart covers the four seconds');
my %heard = map { $_->{name} => 1 } @{ $chart->{notes_heard} };
ok($heard{C4} && $heard{E4} && $heard{G4}, 'the C major triad notes are heard');
is(scalar @{ $chart->{chroma} }, 12, 'the chart carries twelve pitch classes');

my $wav_minor = make_wav(8000, [ [ [ $A3, $C4, $E4m ], 2 ] ]);
my ($minor, $merr) = subs::studio_notes_analyze_wav($wav_minor);
ok($minor, 'the A minor triad is charted') or diag($merr // '');
is($minor->{key}{label}, 'A minor', 'the key is A minor');
is($minor->{key}{relative}{label}, 'C major', 'A minor names its relative C major');
my %mheard = map { $_->{name} => 1 } @{ $minor->{notes_heard} };
ok($mheard{A3} && $mheard{C4} && $mheard{E4}, 'the A minor triad notes are heard');

my $wav_silent = make_wav(8000, [ [ [], 1 ] ]);
my ($silent, $serr) = subs::studio_notes_analyze_wav($wav_silent);
ok($silent, 'silence still returns a chart') or diag($serr // '');
is(scalar @{ $silent->{segments} }, 0, 'silence has no note segments');
ok(!defined $silent->{key}, 'silence has no key');

my ($c_pcm, $pcm_err) = subs::studio_notes_analyze_pcm16le(pcm16le(4000, [ [ [ $C4, $E4, $G4 ], 1.5 ] ]), 4000);
ok($c_pcm, 'raw PCM16 is charted') or diag($pcm_err // '');
is($c_pcm->{key}{label}, 'C major', 'raw PCM16 finds C major');

is(subs::studio_notes_note_name(60), 'C4', 'MIDI 60 is C4');
is(subs::studio_notes_note_name(69), 'A4', 'MIDI 69 is A4');
cmp_ok(abs(subs::studio_notes_midi_hz(69) - 440), '<', 0.001, 'MIDI 69 is 440 Hz');

# ---- key profiles and parsing ----------------------------------------------
my $key = subs::studio_notes_key([ 1, 0, 0.6, 0, 0.7, 0.5, 0.1, 0.7, 0, 0.1, 0, 0.1 ]);
is($key->{label}, 'C major', 'a C major chroma scores C major');
my $akey = subs::studio_notes_key([ 0.7, 0, 0.5, 0, 0.6, 0.4, 0, 0.6, 0.5, 1, 0, 0.2 ]);
is($akey->{label}, 'A minor', 'an A minor chroma scores A minor');

is(subs::studio_notes_parse_key('A minor')->{tonic}, 9, 'A minor parses tonic A');
is(subs::studio_notes_parse_key('A minor')->{mode}, 'minor', 'A minor parses the minor mode');
is(subs::studio_notes_parse_key('Eb major')->{tonic}, 3, 'Eb major parses E flat');
is(subs::studio_notes_parse_key('F#m')->{mode}, 'minor', 'F#m parses a minor key');
is(subs::studio_notes_parse_key('H major'), undef, 'an unknown key is refused');

# ---- chart validation and merge --------------------------------------------
my ($ec, $clean) = subs::studio_notes_chart_clean({
	duration => 2.5,
	segments => [ { t => 0, d => 1.2, notes => [ 60, 64, 200, 'bad' ], conf => 0.8 } ],
	chroma => [ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 ],
	key => { tonic => 0, mode => 'major', confidence => 0.9 },
});
is($ec, undef, 'a clean chart is accepted');
is_deeply($clean->{segments}[0]{notes}, [ 60, 64 ], 'out-of-range and non-number notes are dropped');
is($clean->{segments}[0]{names}[0], 'C4', 'names are added beside the MIDI notes');
is($clean->{key}{label}, 'C major', 'the key is kept');
($ec) = subs::studio_notes_chart_clean('not a chart');
like($ec, qr/object/, 'a non-object chart is refused');
($ec) = subs::studio_notes_chart_clean({ segments => [ { t => -1, d => 1, notes => [60] } ] });
is(scalar @{ $clean->{segments} }, 1, 'a valid segment survives cleaning');

my ($merged, $mrg_err) = subs::studio_notes_chart_merge(undef, $chart, {
	take_key => '1:0', channel => 1, take => 0, start => 4, source => 'audio/wav',
});
ok($merged, 'a first take merges into a song chart') or diag($mrg_err // '');
is($merged->{takes}{'1:0'}{start}, 4, 'the take start is kept on the take');
is($merged->{key}{label}, 'C major', 'the song chart keeps the key');
my ($merged2, $mrg2_err) = subs::studio_notes_chart_merge($merged, $minor, {
	take_key => '2:0', channel => 2, take => 0, start => 0,
});
ok($merged2, 'a second take merges into the song chart') or diag($mrg2_err // '');
is(scalar(keys %{ $merged2->{takes} }), 2, 'both takes are in the song chart');
is(scalar @{ $merged2->{chroma} }, 12, 'the merged chroma has twelve bins');
like(subs::studio_notes_describe($merged2), qr/Key of /, 'the chart describes its key for the AI');

# ---- companion music -------------------------------------------------------
my $comp = subs::studio_notes_companion($minor, bars => 2, beats_per_bar => 4, bpm => 120);
is($comp->{key}{label}, 'A minor', 'the companion uses the chart key');
is($comp->{bars}, 2, 'two bars are written');
is($comp->{beats}, 8, 'two 4/4 bars are eight beats');
is(scalar @{ $comp->{chords} }, 2, 'one chord per bar');
cmp_ok(scalar @{ $comp->{notes} }, '>=', 8, 'the clip has bass and pad notes');
my %ascale = map { $_ => 1 } ( 9, 11, 0, 2, 4, 5, 7 );
my $in_scale = 1;
my $valid_notes = 1;
for my $n (@{ $comp->{notes} }) {
	$in_scale = 0 unless $ascale{ $n->{n} % 12 };
	$valid_notes = 0 unless $n->{n} >= 0 && $n->{n} <= 127 && $n->{t} >= 0 && $n->{d} > 0 && $n->{v} >= 0 && $n->{v} <= 1;
}
ok($in_scale, 'every companion note is in the A minor scale');
ok($valid_notes, 'every companion note has a valid MIDI pitch, time, length and velocity');
cmp_ok(($comp->{notes}[0]{n} % 12), '==', 9, 'the bass starts on the A root');
ok(ref $comp->{patch} eq 'HASH' && $comp->{patch}{engine}, 'the companion carries a synth patch');
my $c_comp = subs::studio_notes_companion(undef, key => 'C major', bars => 1);
is($c_comp->{key}{label}, 'C major', 'a named key writes a companion without a chart');
my $valid_c = 1;
for my $n (@{ $c_comp->{notes} }) { $valid_c = 0 unless $n->{n} >= 0 && $n->{n} <= 127; }
ok($valid_c, 'a key-only companion has valid notes');

# ---- the browser copy runs under node --------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 12 unless $node && -x $node;
	my $harness = <<'JS';
var fs = require('fs'), vm = require('vm');
var code = fs.readFileSync(process.argv[2], 'utf8');
var sandbox = {
	console: console, Math: Math, isFinite: isFinite, Number: Number,
	Object: Object, Array: Array, Float32Array: Float32Array,
	Float64Array: Float64Array, Uint16Array: Uint16Array, Date: Date,
	setTimeout: function (fn) { fn(); }
};
vm.createContext(sandbox);
vm.runInContext(code, sandbox);
function tone(freqs, dur, rate) {
	var n = Math.floor(rate * dur), a = new Float32Array(n);
	for (var i = 0; i < n; i++) {
		var v = 0;
		for (var j = 0; j < freqs.length; j++) { v += 0.25 * Math.sin(2 * Math.PI * freqs[j] * i / rate); }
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
var major = join([
	tone([261.63, 329.63, 392.00], 1, rate),
	tone([349.23, 440.00, 523.25], 1, rate),
	tone([392.00, 493.88, 587.33], 1, rate),
	tone([261.63, 329.63, 392.00], 1, rate)
]);
var c = sandbox.studioNoteChartAnalyzeSamples(major, rate);
console.log('major|' + (c.key && c.key.label) + '|' + (c.key ? c.key.confidence : 0) + '|' + c.segments.length);
var m = sandbox.studioNoteChartAnalyzeSamples(tone([220, 261.63, 329.63], 1.5, rate), rate);
console.log('minor|' + (m.key && m.key.label));
var merged = sandbox.studioNoteChartMerge(null, c, { take_key: '1:0', channel: 1, take: 0, start: 0 });
console.log('merge|' + (merged.key && merged.key.label) + '|' + Object.keys(merged.takes).length);
console.log('names|' + sandbox.studioNoteChartNoteName(60));
var async_chart = null;
var buf = { sampleRate: rate, getChannelData: function () { return tone([261.63, 329.63, 392.00], 1.2, rate); } };
sandbox.studioNoteChartAnalyzeBuffer({}, buf, function (ch) { async_chart = ch; }, { max_seconds: 5 });
console.log('async|' + (async_chart && async_chart.key && async_chart.key.label));
JS
	my ($hh, $hfile) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $hh $harness;
	close $hh;
	my @out = split /\n/, `"$node" "$hfile" "$root/public/js/manager/studio/18_note_chart.js" 2>&1`;
	my %got;
	for my $line (@out) {
		my ($k, @rest) = split /\|/, $line;
		$got{$k} = \@rest if defined $k;
	}
	like($got{'major'}[0] // '', qr/C major/, 'the browser detector finds C major')
		or diag join("\n", @out);
	cmp_ok($got{'major'}[1] || 0, '>', 0.6, 'the browser key confidence is strong');
	cmp_ok($got{'major'}[2] || 0, '>=', 3, 'the browser detector finds the chord segments');
	like($got{'minor'}[0] // '', qr/A minor/, 'the browser detector finds A minor');
	like($got{'merge'}[0] // '', qr/C major/, 'the browser chart merge keeps the key');
	is($got{'merge'}[1] // 0, 1, 'the browser chart merge stores the take');
	is($got{'names'}[0] // '', 'C4', 'the browser names MIDI 60 C4');
	like($got{'async'}[0] // '', qr/C major/, 'the chunked buffer analyser returns a chart');
}

# ---- routes, controller, hooks, help and docs ------------------------------
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::StudioNotes/, 'Loader maps the StudioNotes domain module');
like($loader, qr/studio_notes_companion/, 'Loader qw list includes studio_notes_companion');
my $routes = read_file("$root/lib/JawnOS/Routes.pm");
like($routes, qr/manager_studio_notes/, 'Routes.pm @NAMES includes manager_studio_notes');
my $route_file = read_file("$root/lib/JawnOS/Routes/manager_studio_notes.pm");
like($route_file, qr{/manager/studio/chart}, 'the chart route is declared');
like($route_file, qr{/manager/studio/companion}, 'the companion route is declared');
like($route_file, qr/'action_44050'/, 'GET chart names its action');
like($route_file, qr/'action_44051'/, 'POST chart names its action');
like($route_file, qr/'action_44052'/, 'companion names its action');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_studio_notes.pm");
like($controller, qr/sub action_44050/, 'the chart read action exists');
like($controller, qr/sub action_44051/, 'the chart write action exists');
like($controller, qr/sub action_44052/, 'the companion action exists');
like($controller, qr/studio_notes_chart_merge/, 'the controller merges charts into the song');
like($controller, qr/studio_notes_song_write/, 'the controller writes the chart into the song row');
my $save = read_file("$root/lib/JawnOS/Controller/manager_misc9.pm");
like($save, qr/&studio_notes_song_attach\(\$data, \\\@files\)/, 'Save charts the song\\\'s take files');
like($save, qr/old_data.*note_chart/s, 'Save preserves the chart already on the song');
my $transport = read_file("$root/public/js/manager/studio/01_transport.js");
like($transport, qr/if \(typeof studioNoteChartTake === 'function'\) \{ studioNoteChartTake\(take\); \}/,
	'a decoded take is charted');
my $index = read_file("$root/public/js/manager/studio.js");
like($index, qr/18_note_chart\.js - the invisible chart of a recorded take/,
	'the Studio index names the new part in its split manifest');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/invisible note chart of it/, 'the Studio help describes the invisible chart');
like($help, qr{GET /manager/studio/chart}, 'the Studio help names the chart route');
like($help, qr{GET /manager/studio/companion}, 'the Studio help names the companion route');
my $doc = read_file("$root/docs/studio-audio-roadmap.md");
like($doc, qr/The recorded note chart/, 'the audio roadmap records the note chart');

done_testing();
