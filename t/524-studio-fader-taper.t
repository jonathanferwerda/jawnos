# tests-for: public/js/manager/studio.js public/js/manager/studio/04_knobs.js public/js/manager/studio/07_layout.js templates/studio/markup.html.ep templates/studio/style.html.ep lib/JawnOS/Controller/manager_misc9.pm engine/src/socket.rs engine/src/playback.rs
# covers:    The channel fader's taper: the slider is a position 0..100 with
#            unity at 87.5, -6 dB at 75 and +6 dB at 100; the song stores the
#            gain (gain * 100) and an old song loads through the inverse; the
#            strip's cap is painted in the track colour with a dark groove; the
#            markup carries the position and the new dB scale; and the manager
#            and engine accept the boost the taper can reach.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Temp qw(tempfile);
use JSON::PP ();

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $root = $FindBin::Bin;
$root =~ s{/t$}{};

my $studio     = slurp("$root/public/js/manager/studio.js");
my $knobs      = slurp("$root/public/js/manager/studio/04_knobs.js");
my $layout     = slurp("$root/public/js/manager/studio/07_layout.js");
my $markup     = slurp("$root/templates/studio/markup.html.ep");
my $style      = slurp("$root/templates/studio/style.html.ep");
my $controller = slurp("$root/lib/JawnOS/Controller/manager_misc9.pm");
my $help       = slurp("$root/perl/help/topics_apps.pl");
my $socket     = slurp("$root/engine/src/socket.rs");
my $playback   = slurp("$root/engine/src/playback.rs");

# --- the taper is one marked block, so it can be run for real ----------------
my ($taper) = $studio =~ /\/\/ fader taper\n(.*?)\n\/\/ end fader taper/s;
ok(defined $taper && length $taper, 'the fader taper is one marked block');
$taper = '' unless defined $taper;

like($taper, qr/function studioFaderUnityPosition\(\) \{ return 87\.5; \}/,
	'unity is at 87.5, not the top of the fader');
like($taper, qr/studioFaderK = Math\.log\(0\.5\) \/ Math\.log\(0\.75 \/ 0\.875\)/,
	'the power curve is built so three quarters is exactly -6 dB');
like($taper, qr/Math\.pow\(10, \(\(x - 0\.875\) \/ 0\.125\) \* 6 \/ 20\)/,
	'the last eighth of travel is the +6 dB boost');
like($taper, qr/if \(hundredths\) \{\s*g = g \/ 100;/,
	'the mixer2 marker divides the stored gain by 100');
like($taper, qr/else if \(g === 1\) \{[\s\S]*?g = 1;/,
	'a legacy stored 1 is unity, explicitly');
like($taper, qr/else if \(g > 1\) \{\s*g = g \/ 100;/,
	'a legacy value over 1 is a percentage');
like($taper, qr/Math\.log10\(g\)/, 'the inverse of the boost is a logarithm');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my ($fh, $file) = tempfile(SUFFIX => '.js');
	print $fh $taper, "\n", <<'JS';
const out = {
	unity: studioFaderUnityPosition(),
	g0: studioFaderGain(0),
	g75: studioFaderGain(75),
	g875: studioFaderGain(87.5),
	g100: studioFaderGain(100),
	p1: studioFaderPosition(1),
	p50: studioFaderPosition(50),
	p199: studioFaderPosition(199.526),
	pquarter: studioFaderPosition(0.25),
	pLegacyTwo: studioFaderPosition(2),
	pMarkerOne: studioFaderPosition(1, true),
	pMarkerHundred: studioFaderPosition(100, true),
	lowClamp: studioFaderGain(-10),
	highClamp: studioFaderGain(200)
};
console.log(JSON.stringify(out));
JS
	close $fh;
	my $json = `$node $file 2>&1`;
	unlink $file;
	my $got = eval { JSON::PP->new->decode($json) };
	ok($got && ref $got eq 'HASH', 'the taper runs in node')
		or diag("node said: $json");
	$got ||= {};

	is($got->{unity}, 87.5, 'unity position is 87.5');
	is($got->{g0}, 0, 'the foot of the fader is silence');
	cmp_ok($got->{g75}, '==', 0.5, '-6 dB at three quarters of the travel');
	cmp_ok(abs($got->{g875} - 1), '<', 1e-9, 'unity gain at 87.5');
	cmp_ok(abs($got->{g100} - 1.9952623), '<', 1e-4, '+6 dB at the top');
	cmp_ok(abs($got->{p1} - 87.5), '<', 1e-9, 'an old song\'s stored 1 is unity');
	cmp_ok(abs($got->{pLegacyTwo} - 36.66), '<', 0.05, 'an old stored 2 is gain 0.02, near the bottom');
	cmp_ok(abs($got->{pMarkerOne} - 31.42), '<', 0.05, 'the mixer2 marker reads a stored 1 as gain 0.01');
	cmp_ok(abs($got->{pMarkerHundred} - 87.5), '<', 1e-9, 'the mixer2 marker reads a stored 100 as unity');
	cmp_ok(abs($got->{p50} - 75), '<', 1e-6, 'a stored 50 (-6 dB) loads at three quarters');
	cmp_ok(abs($got->{p199} - 100), '<', 1e-3, 'a stored boost loads at the top');
	cmp_ok(abs($got->{pquarter} - 64.29), '<', 0.01, 'a legacy value under 1 is read as the gain itself');
	is($got->{lowClamp}, 0, 'a position below the foot clamps to silence');
	cmp_ok(abs($got->{highClamp} - 1.9952623), '<', 1e-4, 'a position above the top clamps to +6 dB');
}
else {
	SKIP: { skip 'node is not available', 15; }
}

# --- the song keeps the gain; an old song loads through the inverse ----------
like($knobs, qr/if \(control == 'volume'\) \{\s*value = studioFaderGain\(value\) \* 100;/,
	'the saver stores the fader position as gain * 100');
like($knobs, qr/fader_curve: 'mixer2'/,
	'the saver marks the song with the fader format');
like($knobs, qr/var fader_curve = \(song\['admin'\] && song\['admin'\]\['fader_curve'\]\) \|\| '';/,
	'the retriever reads that marker once before the tracks');
like($knobs, qr/if \(n == 'volume'\) \{\s*w = \(fader_curve === 'mixer2'\) \? studioFaderPosition\(w, true\) : studioFaderPosition\(w\);\s*\}/,
	'a marked song divides by 100; an old one uses the legacy rule');
like($knobs, qr/studioChannelFader\(ch, studioFaderGain\(value\)\)/,
	'one fader move writes the gain the position selects');
like($knobs, qr/studioKnobNumber\(value, studioFaderUnityPosition\(\)\)/,
	'the setter defaults to unity rather than the old 1');

# --- the strip (and the row) take the track colour --------------------------
like($layout, qr/var strip = strips \? strips\.querySelector\('\.channel_' \+ ch\) : null;/,
	'the track colour reaches the mixer strip');
like($layout, qr/strip\.style\.setProperty\('--studio-track-colour', hex\)/,
	'as the custom property the fader cap reads');
like($style, qr/\.channel_fader \.channel_volume::-webkit-slider-thumb\s*\{[^}]*width:\s*32px/s,
	'the cap box spans the long axis');
like($style, qr/\.channel_fader \.channel_volume::-webkit-slider-thumb\s*\{[^}]*height:\s*24px/s,
	'so a vertical range renders a tall 24x32 cap');
like($style, qr/\.channel_fader \.channel_volume::-webkit-slider-thumb\s*\{[^}]*repeating-linear-gradient/s,
	'with horizontal ridges cut into it');
like($style, qr/\.channel_fader \.channel_volume::-webkit-slider-thumb\s*\{[^}]*linear-gradient/s,
	'with a dark groove drawn through its middle');
like($style, qr/\.channel_fader \.channel_volume::-webkit-slider-thumb\s*\{[^}]*var\(--studio-track-colour, var\(--accent\)\)/s,
	'filled in the track colour, accent when none is set');
like($style, qr/\.channel_fader \.channel_volume::-moz-range-thumb\s*\{[^}]*width:\s*32px/s,
	'Firefox gets the same fader cap');
like($style, qr/\.studio_track_panel \.channel_volume::-webkit-slider-thumb\s*\{[^}]*var\(--studio-track-colour/s,
	'the track-row slider wears the same cap');
like($help, qr/Its ridged cap is painted in the track/,
	'the help describes the ridged cap');
like($style, qr/\.studio_strip_fader_group\s*\{[^}]*height:\s*calc\(100% - 24px\)/s,
	'the fader gives up a little height above mute and solo');
like($style, qr/\.studio_strip_fader_group\s*\{[^}]*flex:\s*0 0 auto;[^}]*margin-top:\s*auto;/s,
	'and sits at the foot of its control column');

# --- the markup ships a position and the new scale --------------------------
is(scalar(() = $markup =~ /value="87\.5"/g), 2, 'both faders default to the unity position');
is(scalar(() = $markup =~ /step="0\.1".*?class="channel_volume\b/g), 2, 'both faders take tenths of a position');
like($markup, qr/style="top:0%">\+6</, '+6 dB labels the top');
like($markup, qr/style="top:12\.5%">0\.0</, '0 dB sits at the unity position');
like($markup, qr/style="top:25%">-6</, '-6 dB at three quarters');
like($markup, qr/style="top:35\.6%">-12</, '-12 dB below that');
like($markup, qr/style="top:52\.5%">-24</, '-24 dB a little under halfway');
like($markup, qr/style="top:100%">&minus;&infin;</, 'and silence at the foot');

# --- the manager and the engine accept the boost the taper reaches ----------
is(scalar(() = $controller =~ /gain must be a number from 0 to 2/g), 2,
	'the manager bounds routing and synth-clip gains at 2');
like($socket, qr/Channel::MAX_GAIN as f64/, 'the socket accepts up to the channel maximum');
is(scalar(() = $socket =~ /Channel::MAX_GAIN as f64/g), 2,
	'both the routing taps and the synth clips use it');
like($playback, qr/route\.gain\.clamp\(0\.0, Channel::MAX_GAIN\)/,
	'an app strip clamps at the channel maximum');
like($playback, qr/clip\.gain\.clamp\(0\.0, Channel::MAX_GAIN\)/,
	'and a synth clip does too');

done_testing();
