# tests-for: public/css/universal.css public/js/manager/texture.js public/js/manager/texture/01_clothesline_label.js lib/JawnOS/Domain/Name.pm
# covers:    every Misc -> Texture material is dressed in both renderers. The
#            CSS stack in universal.css paints buttons and surfaces; the canvas
#            tiles in texture.js paint the clothesline and the canvas printers.
#            A material that silently lost its layers (or its size/blend lists)
#            would show as a flat pane, and the wood grain once ran vertically
#            like blinds, so the identity of each material is pinned here: the
#            direction of the wood grain, the diagonal in the glass, the fibre
#            cross in the paper, and a tile at plank scale on the canvas.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use Mojo::JSON qw(decode_json);
use RepoSource;

my $root = repo_root();
my $css  = slurp("$root/public/css/universal.css");
my $js   = js_source('public/js/manager/texture.js');

sub slurp {
	my ($file) = @_;
	open(my $fh, '<', $file) or die "$file: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

# split a CSS value on the commas that sit outside any function call
sub top_level_commas {
	my ($value) = @_;
	my $depth = 0;
	my @parts;
	my $part = '';
	foreach my $ch (split //, $value) {
		if ($ch eq '(') { $depth++; }
		elsif ($ch eq ')') { $depth--; }
		if ($ch eq ',' && $depth == 0) { push @parts, $part; $part = ''; next; }
		$part .= $ch;
	}
	push @parts, $part if $part =~ /\S/;
	return @parts;
}

# the roster, read from the state file so a new material must dress itself too
my $state = slurp("$root/perl/gb/01_state_and_defaults.pl");
my ($roster) = $state =~ /our \@textures = qw\/([^\/]*)\//;
my @textures = split /\s+/, ($roster // '');
is_deeply(\@textures, [qw(classic round soft glass paper fabric wood metal)],
	'the texture roster is the eight known materials (sandglass was retired)');

# a desk still storing the retired material falls back to soft on the server,
# matching the canvas, instead of naming a material nothing dresses
my $name_pm = slurp("$root/lib/JawnOS/Domain/Name.pm");
like($name_pm, qr/\$value = 'soft' unless defined \$value && length \$value && grep \{ \$_ eq \$value \} \@gb::textures/,
	'a stored material off the roster falls back to soft in texture_name');
unlike($css, qr/data-texture="sandglass"/, 'no stylesheet dresses the retired sandglass');
unlike($js, qr/'sandglass'/, 'the canvas no longer names sandglass');

# --- every material has a coherent CSS stack --------------------------------

my %stack;
foreach my $name (@textures) {
	# plain, round and classic share one grouped bare block
	my ($block) = ($name eq 'classic' || $name eq 'round')
		? ($css =~ /(body\[data-texture="plain"\],\nbody\[data-texture="round"\],\nbody\[data-texture="classic"\] \{.*?\n\})/s)
		: ($css =~ /(body\[data-texture="$name"\] \{.*?\n\})/s);
	ok(defined $block, "$name is defined in the CSS");
	next unless defined $block;
	$stack{$name} = $block;
	my ($texture) = $block =~ /--jawnos-texture:\s*(.+?);\s*\n\t--jawnos-texture-size:/s;
	my ($size)    = $block =~ /--jawnos-texture-size:\s*(.+?);/s;
	my ($blend)   = $block =~ /--jawnos-texture-blend:\s*(.+?);/s;
	ok(defined $texture && defined $size && defined $blend, "$name sets texture, size and blend");
	next unless defined $texture && defined $size && defined $blend;
	if ($name eq 'classic' || $name eq 'round') {
		is($texture, 'none', "$name stays bare: no material layers");
		next;
	}
	my @layers = top_level_commas($texture);
	my @sizes  = top_level_commas($size);
	my @blends = top_level_commas($blend);
	is(scalar @sizes, scalar @layers, "$name has a size for every layer");
	is(scalar @blends, scalar @layers, "$name has a blend mode for every layer");
	ok(scalar @layers >= 2, "$name is layered, not a single flat wash")
		or diag("$name layers: " . join(' | ', @layers));
}

# --- each material keeps its signature --------------------------------------

like($stack{wood} // '', qr/repeating-linear-gradient\(0deg, rgba\(70,40,15,/,
	'wood grain runs along the piece (horizontal)');
unlike($stack{wood} // '', qr/repeating-linear-gradient\(90deg, rgba\(70,40,15,/,
	'wood no longer stripes vertically like blinds');
like($stack{wood} // '', qr/radial-gradient\(ellipse .* at \d+% \d+%,/,
	'wood carries a knot over its plank tile');
like($stack{wood} // '', qr/repeating-linear-gradient\(0deg, transparent 0 58px, rgba\(70,40,15,\.11\)/,
	'wood windows are boards: a quiet plank seam crosses the grain');
like($stack{glass} // '', qr/linear-gradient\(115deg,/,
	'glass crosses its gloss with a diagonal pane of light');
like($stack{glass} // '', qr/rgba\(140,210,255,\.10\)/,
	'glass fringes a whisper of spectrum at its edges');
like($stack{paper} // '', qr/repeating-linear-gradient\(62deg,/,
	'paper fibres cross the sheet diagonally');
like($stack{paper} // '', qr/radial-gradient\(ellipse 92% 82% at 50% 45%, transparent 55%,/,
	'paper ages toward its edges like a sheet');
like($stack{metal} // '', qr/repeating-linear-gradient\(90deg, rgba\(255,255,255,\.045\)/,
	'metal brushes across the grain as well as along it');
like($stack{metal} // '', qr/linear-gradient\(180deg, rgba\(255,255,255,\.42\)/,
	'metal keeps its broad polished band');
ok(scalar(top_level_commas(($stack{fabric} // '') =~ /--jawnos-texture:\s*(.+?);\s*\n\t--jawnos-texture-size:/s ? $1 : '')) >= 4,
	'fabric weaves warp, weft and a slub yarn');

# a light and a dark rim for every dressed material but the house default
foreach my $name (qw(glass paper fabric wood metal)) {
	my $edges = () = $css =~ /data-texture="$name"[^{]*\{[^}]*--jawnos-texture-edge:/g;
	ok($edges >= 2, "$name has both a light and a dark edge");
}

# --- the material answers the hand ------------------------------------------

like($css, qr/:hover[^\{]*\{\s*\n(?:[^\n]*\n){0,2}[^\n]*brightness\(1\.07\) saturate\(1\.06\)/,
	'a textured button lifts and brightens on hover');
like($css, qr/data-texture[^\n]*:focus-visible \{[^}]*outline: 2px solid Highlight/s,
	'a textured button rings on keyboard focus');
like($css, qr/data-texture[^\n]*:active \{[^}]*translateY\(1px\) scale\(0\.98\)/s,
	'a textured button still goes down when pressed');

# --- the canvas tiles build for every dressed material -----------------------

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $stub = <<'JS';
var __created = 0;
function __canvas() {
	var ctx = {
		createImageData: function (w, h) { return { data: new Array(w * h * 4).fill(0) }; },
		putImageData: function () {},
		createLinearGradient: function () { return { addColorStop: function () {} }; },
		fillRect: function () {}, fill: function () {}, stroke: function () {},
		beginPath: function () {}, moveTo: function () {}, lineTo: function () {},
		arc: function () {}, ellipse: function () {},
		save: function () {}, restore: function () {},
		fillStyle: '', strokeStyle: '', lineWidth: 1
	};
	return { width: 0, height: 0, getContext: function () { return ctx; } };
}
var document = {
	createElement: function (tag) {
		if (tag !== 'canvas') { throw new Error('unexpected element ' + tag); }
		__created++;
		return __canvas();
	}
};
JS
	my ($defs) = $js =~ /(var jawnosTextureTiles = \{\};\nvar jawnosTextureTileKinds = \{[^}]*\};\n)/;
	my ($fn)   = $js =~ /(function jawnosTextureTile\(kind, dark\) \{.*?\n\})/s;
	ok(defined $defs && defined $fn, 'the canvas tile cache and builder are found');
	my $harness = $stub . ($defs // '') . ($fn // '') . <<'JS';
var out = { tiles: {} };
['glass', 'paper', 'fabric', 'wood', 'metal'].forEach(function (k) {
	var a = jawnosTextureTile(k, false);
	var b = jawnosTextureTile(k, true);
	out.tiles[k] = {
		built: !!a && !!b,
		width: a ? a.width : 0,
		height: a ? a.height : 0,
		cached: a === jawnosTextureTile(k, false)
	};
});
out.bare = ['classic', 'round', 'soft'].every(function (k) {
	return jawnosTextureTile(k, false) === null;
});
out.created = __created;
console.log(JSON.stringify(out));
JS
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/tiles.js";
	open(my $fh, '>', $file) or die "$file: $!";
	print {$fh} $harness;
	close $fh;
	my $json = `$node "$file" 2>&1`;
	is($?, 0, 'every tile builder runs against a stub document') or diag($json);
	my $r = eval { decode_json($json) } || {};
	foreach my $k (qw(glass paper fabric wood metal)) {
		ok($r->{tiles}{$k}{built}, "the $k canvas tile builds in light and dark")
			or diag($json);
		ok($r->{tiles}{$k}{cached}, "the $k canvas tile is cached");
	}
	ok(($r->{tiles}{wood}{width} // 0) >= 256,
		'the wood canvas tile is plank-sized, so knots do not spot every pill')
		or diag($json);
	ok($r->{bare}, 'classic, round and soft build no canvas tile');
	is($r->{created}, 10, 'ten tiles are built once: five materials, light and dark');
}
else {
	diag('node is not installed; the canvas tile check is skipped');
}

# --- the clothesline name stays readable over the grain ----------------------
# A garment pill carries a printed name at 16px over grain that can be as
# coarse as eight pixels a thread (fabric): the pill's grain is walked back,
# most where it is coarsest, and the label lays a calm plate behind the name,
# strongest under that same coarse weave. Soft, with no grain to fight,
# barely plates at all.

like($js, qr/fabric:\s*0\.5, wood:\s*0\.72/,
	'the pill grain steps back, most under fabric weave');
like($js, qr/return '600 16px ' \+ family/,
	'a material label prints semibold, unlike the old plain tile');

$node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my @fns;
	foreach my $name (qw(jawnosTextureFont jawnosTextureSpacing jawnosTextureLabelText
			jawnosTextureTint jawnosTextureLabelScrim jawnosTextureLabel)) {
		my ($fn) = $js =~ /(function $name\(.*?\n\})/s;
		ok(defined $fn, "the label printer's $name is found");
		push @fns, $fn if defined $fn;
	}
	my $harness = <<'JS';
var jawnosTextureCurrent = 'fabric';
function jawnosFont() { return 'system-ui, sans-serif'; }
function jawnosContrastInk(c) { return '#000000'; }
function __ctx() {
	var ctx = {
		font: '', fillStyle: '', textBaseline: '', letterSpacing: '',
		events: [], lastGradient: null,
		save: function () {}, restore: function () {},
		measureText: function (t) { return { width: ('' + t).length * 8 }; },
		createLinearGradient: function () {
			var stops = [];
			var g = { stops: stops, addColorStop: function (o, c) { stops.push([o, c]); } };
			ctx.lastGradient = g;
			return g;
		},
		fillRect: function (x, y, w, h) {
			ctx.events.push({ what: 'rect', stops: ctx.lastGradient ? ctx.lastGradient.stops : [] });
		},
		fillText: function (t, x, y) {
			ctx.events.push({ what: 'text', font: ctx.font });
		}
	};
	return ctx;
}
JS
	$harness .= join("\n", @fns) . <<'JS';
function __probe(kind) {
	jawnosTextureCurrent = kind;
	var ctx = __ctx();
	jawnosTextureLabel(ctx, 'Settings', 0, 0, 160, 26, false, '#b5533c');
	var scrim = 0;
	var firstText = -1;
	ctx.events.forEach(function (e, i) {
		if (e.what === 'text' && firstText < 0) { firstText = i; }
		if (e.what === 'rect' && (firstText < 0 || i < firstText)) {
			e.stops.forEach(function (s) {
				var m = /rgba\([^,]+,[^,]+,[^,]+,([0-9.]+)\)/.exec(s[1]);
				if (m && parseFloat(m[1]) > scrim) { scrim = parseFloat(m[1]); }
			});
		}
	});
	var font = '';
	ctx.events.forEach(function (e) { if (e.what === 'text' && !font) { font = e.font; } });
	return { scrim: scrim, font: font, plated: firstText > 0 };
}
var out = {};
out.fabric = __probe('fabric');
out.soft = __probe('soft');
out.glass = __probe('glass');
console.log(JSON.stringify(out));
JS
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/label.js";
	open(my $fh, '>', $file) or die "$file: $!";
	print {$fh} $harness;
	close $fh;
	my $json = `$node "$file" 2>&1`;
	is($?, 0, 'the label printer runs against a stub context') or diag($json);
	my $r = eval { decode_json($json) } || {};
	ok(($r->{fabric}{scrim} // 0) >= 0.4, 'fabric lays a strong calm plate behind the name')
		or diag($json);
	ok($r->{fabric}{plated}, 'the plate is laid before the letters, not over them');
	like($r->{fabric}{font} // '', qr/^600 16px /, 'the fabric label prints semibold');
	ok(($r->{soft}{scrim} // 1) <= 0.15, 'soft, with no grain, barely plates at all')
		or diag($json);
	ok(($r->{glass}{scrim} // 1) < ($r->{fabric}{scrim} // 0),
		'glass plates less than fabric: the plate follows the grain');
}
else {
	diag('node is not installed; the label readability check is skipped');
}

done_testing();
