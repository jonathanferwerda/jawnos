# tests-for: public/css/universal.css public/js/manager/texture.js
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
is_deeply(\@textures, [qw(classic round soft sandglass glass paper fabric wood metal)],
	'the texture roster is the nine known materials');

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
like($stack{glass} // '', qr/linear-gradient\(115deg,/,
	'glass crosses its gloss with a diagonal pane of light');
like($stack{paper} // '', qr/repeating-linear-gradient\(62deg,/,
	'paper fibres cross the sheet diagonally');
like($stack{metal} // '', qr/linear-gradient\(180deg, rgba\(255,255,255,\.42\)/,
	'metal keeps its broad polished band');
ok(scalar(top_level_commas(($stack{sandglass} // '') =~ /--jawnos-texture:\s*(.+?);\s*\n\t--jawnos-texture-size:/s ? $1 : '')) >= 5,
	'sandglass scatters its crystals through the tile');
ok(scalar(top_level_commas(($stack{fabric} // '') =~ /--jawnos-texture:\s*(.+?);\s*\n\t--jawnos-texture-size:/s ? $1 : '')) >= 4,
	'fabric weaves warp, weft and a slub yarn');

# a light and a dark rim for every dressed material but the house default
foreach my $name (qw(sandglass glass paper fabric wood metal)) {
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
['sandglass', 'glass', 'paper', 'fabric', 'wood', 'metal'].forEach(function (k) {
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
	foreach my $k (qw(sandglass glass paper fabric wood metal)) {
		ok($r->{tiles}{$k}{built}, "the $k canvas tile builds in light and dark")
			or diag($json);
		ok($r->{tiles}{$k}{cached}, "the $k canvas tile is cached");
	}
	ok(($r->{tiles}{wood}{width} // 0) >= 256,
		'the wood canvas tile is plank-sized, so knots do not spot every pill')
		or diag($json);
	ok($r->{bare}, 'classic, round and soft build no canvas tile');
	is($r->{created}, 12, 'twelve tiles are built once: six materials, light and dark');
}
else {
	diag('node is not installed; the canvas tile check is skipped');
}

done_testing();
