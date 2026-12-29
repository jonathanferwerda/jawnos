# tests-for: engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawn-web-dom/src/canvas.rs engine/crates/jawn-ui/src/text.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five slices: A4.6 jawnjs default, rest and destructuring
#            parameters, A7 canvas drawImage/createImageData and A3 jawn-ui
#            text word spacing. The crate tests (run by t/2105/t/2101) cover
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
my $ui = "$root/engine/crates/jawn-ui";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

my $ast = read_file("$jawnjs/src/ast.rs");
my $parser = read_file("$jawnjs/src/parser.rs");
my $runtime = read_file("$jawnjs/src/runtime.rs");

# Slice 1: A4.6 jawnjs default parameters.
like($ast, qr/pub enum Param\b/, 'the parameter AST exists');
like($ast, qr/    Default\(String, Expr\),/, 'with a default-value variant');
like($parser, qr/Param::Default\(name, default\)/, 'the parser parses default parameters');
like($runtime, qr/Param::Default\(name, expr\)/, 'the runtime binds default parameters');
like($runtime, qr/fn default_parameters_apply_for_missing_or_undefined_arguments/,
	'with a default parameter test');
like($design, qr/A4\.6 jawnjs default parameters landed 2026-12-24/,
	'the design note records default parameters');
like($acceptance, qr/A4\.6 jawnjs default parameters landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A4.6 jawnjs rest parameters.
like($ast, qr/    Rest\(String\),/, 'the rest parameter variant exists');
like($parser, qr/self\.eat_punct\("\.\.\."\)/, 'the parser parses rest parameters');
like($runtime, qr/Param::Rest\(name\)/, 'the runtime collects rest arguments');
like($runtime, qr/fn rest_parameters_collect_remaining_arguments/,
	'with a rest parameter test');
like($design, qr/A4\.6 jawnjs rest parameters landed 2026-12-24/,
	'the design note records rest parameters');
like($acceptance, qr/A4\.6 jawnjs rest parameters landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A4.6 jawnjs destructuring parameters.
like($ast, qr/    Pattern\(Pattern, Option<Expr>\),/, 'the pattern parameter variant exists');
like($parser, qr/Param::Pattern\(pattern, default\)/, 'the parser parses pattern parameters');
like($runtime, qr/Param::Pattern\(pattern, default\)/, 'the runtime binds pattern parameters');
like($runtime, qr/fn destructuring_parameters_bind_objects_and_arrays/,
	'with a destructuring parameter test');
like($design, qr/A4\.6 jawnjs destructuring parameters landed 2026-12-24/,
	'the design note records destructuring parameters');
like($acceptance, qr/A4\.6 jawnjs destructuring parameters landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A7 canvas drawImage and createImageData.
my $canvas = read_file("$domdir/src/canvas.rs");
like($canvas, qr/pub fn draw_canvas\b/, 'canvas drawImage compositing is present');
like($canvas, qr/drawImage: function/, 'the JS shim exposes drawImage');
like($canvas, qr/createImageData: function/, 'and createImageData');
like($canvas, qr/__jawn_canvas_draw_canvas/, 'the drawImage host function is present');
like($canvas, qr/fn canvas_draw_canvas_scales_and_applies_global_alpha/,
	'with a drawImage test');
like($canvas, qr/fn canvas_draw_image_and_create_image_data_cross_the_seam/,
	'and a host seam test');
like($design, qr/A7 canvas `drawImage` and `createImageData` landed 2026-12-24/,
	'the design note records canvas drawImage');
like($acceptance, qr/A7 canvas `drawImage` and `createImageData` landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A3 jawn-ui text word spacing.
my $text = read_file("$ui/src/text.rs");
like($text, qr/pub word_spacing: i32/, 'text styles carry word spacing');
like($text, qr/pub fn with_word_spacing\b/, 'and set it with a builder');
like($text, qr/fn word_spacing_widens_spaces_in_measure_and_draw/,
	'with a word spacing test');
like($design, qr/A3 jawn-ui text word spacing landed 2026-12-24/,
	'the design note records word spacing');
like($acceptance, qr/A3 jawn-ui text word spacing landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
