# tests-for: engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawn-web-dom/src/canvas.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five jawn-web slices: A4.6 jawnjs arrow functions, A4.6 jawnjs
#            destructuring declarations/loop targets, A4.6 jawnjs spread in
#            calls/arrays/objects, A7 canvas getImageData/putImageData and A7
#            canvas strokeText/ellipse. The crate tests (run by t/2105) cover
#            behaviour; this pins the modules, entry points and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $jawnjs = "$root/engine/crates/jawnjs";
my $crate = "$root/engine/crates/jawn-web";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: A4.6 jawnjs arrow functions.
my $ast = read_file("$jawnjs/src/ast.rs");
like($ast, qr/pub enum ArrowBody\b/, 'the arrow body AST exists');
like($ast, qr/    Arrow \{/, 'and the Arrow expression variant');
my $parser = read_file("$jawnjs/src/parser.rs");
like($parser, qr/if let Ok\(params\) = self\.parse_params\(\)/, 'the parser speculatively parses arrow params');
like($parser, qr/fn parse_arrow_body\b/, 'and parses expression and block bodies');
my $runtime = read_file("$jawnjs/src/runtime.rs");
like($runtime, qr/arrow: bool/, 'user functions record arrow lexical bindings');
like($runtime, qr/Expr::Arrow \{ params, body/, 'the runtime evaluates arrows');
like($runtime, qr/fn arrow_functions_parse_expressions_blocks_and_lexical_this/,
	'with an arrow function test');
like($design, qr/A4\.6 jawnjs arrow functions landed 2026-12-24/,
	'the design note records arrow functions');
like($acceptance, qr/A4\.6 jawnjs arrow functions landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A4.6 jawnjs destructuring.
like($ast, qr/pub enum Pattern\b/, 'the destructuring pattern AST exists');
like($ast, qr/    Destructure \{/, 'and the Destructure statement variant');
like($parser, qr/fn parse_pattern\b/, 'the parser parses binding patterns');
like($parser, qr/Stmt::Destructure \{ kind, pattern, init \}/,
	'and returns destructuring declarations');
like($runtime, qr/fn bind_pattern\b/, 'the runtime binds patterns');
like($runtime, qr/fn destructuring_binds_arrays_objects_and_loop_targets/,
	'with a destructuring test');
like($design, qr/A4\.6 jawnjs destructuring landed 2026-12-24/,
	'the design note records destructuring');
like($acceptance, qr/A4\.6 jawnjs destructuring landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A4.6 jawnjs spread.
like($ast, qr/    Spread\(Box<Expr>\),/, 'the spread expression exists');
like($ast, qr/    Spread\(Expr\),/, 'and object spread entries');
like($parser, qr/Expr::Spread\(Box::new/, 'the parser builds spread expressions');
like($runtime, qr/fn eval_args\b/, 'the runtime expands spread call arguments');
like($runtime, qr/fn spread_expands_call_args_arrays_and_objects/,
	'with a spread test');
like($design, qr/A4\.6 jawnjs spread expansion landed 2026-12-24/,
	'the design note records spread');
like($acceptance, qr/A4\.6 jawnjs spread expansion landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A7 canvas image data.
my $canvas = read_file("$domdir/src/canvas.rs");
like($canvas, qr/pub fn image_region\b/, 'canvas regions can be read');
like($canvas, qr/pub fn put_image_region\b/, 'and replaced');
like($canvas, qr/pub fn get_image_data\b/, 'getImageData is present');
like($canvas, qr/pub fn put_image_data\b/, 'putImageData is present');
like($canvas, qr/getImageData: function/, 'the JS shim exposes getImageData');
like($canvas, qr/putImageData: function/, 'and putImageData');
like($canvas, qr/fn canvas_image_data_reads_and_replaces_regions/,
	'with an image data test');
like($canvas, qr/fn canvas_image_data_host_functions_cross_the_seam/,
	'and a host seam test');
like($design, qr/A7 canvas image data \(`getImageData`\/`putImageData`\) landed 2026-12-24/,
	'the design note records canvas image data');
like($acceptance, qr/A7 canvas image data \(`getImageData`\/`putImageData`\) landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A7 canvas strokeText and ellipse.
like($canvas, qr/pub fn stroke_text\b/, 'canvas text stroking is present');
like($canvas, qr/pub fn ellipse\b/, 'canvas elliptical arcs are present');
like($canvas, qr/strokeText: function/, 'the JS shim exposes strokeText');
like($canvas, qr/ellipse: function/, 'and ellipse');
like($canvas, qr/__jawn_canvas_stroke_text/, 'the strokeText host function is present');
like($canvas, qr/__jawn_canvas_ellipse/, 'and the ellipse host function');
like($canvas, qr/fn canvas_stroke_text_and_ellipse_draw_outlines_and_ovals/,
	'with a stroke/ellipse test');
like($canvas, qr/fn canvas_stroke_text_and_ellipse_host_functions_cross_the_seam/,
	'and a host seam test');
like($design, qr/A7 canvas text stroke and ellipse landed 2026-12-24/,
	'the design note records strokeText and ellipse');
like($acceptance, qr/A7 canvas text stroke and ellipse landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
