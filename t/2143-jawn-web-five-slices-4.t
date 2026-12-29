# tests-for: engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/lexer.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawn-web-dom/src/canvas.rs engine/crates/jawn-web-dom/src/style.rs engine/crates/jawn-web-text/src/encoding.rs engine/crates/jawn-web-host/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md engine/crates/jawn-web-text/src/lib.rs
# covers:    five jawn-web slices: A4.6 jawnjs switch, A4.6 jawnjs for...in
#            and for...of, A7 canvas 2D fillText/measureText, A5 web
#            encodings (atob/btoa, TextEncoder/TextDecoder) and A3 hsl()/hsla()
#            plus the full named CSS colour table. The crate tests (run by
#            t/2105) cover behaviour; this pins the modules, entry points and
#            docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $jawnjs = "$root/engine/crates/jawnjs";
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $jtext = "$root/engine/crates/jawn-web-text";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: A4.6 jawnjs switch statement.
my $ast = read_file("$jawnjs/src/ast.rs");
like($ast, qr/pub struct SwitchCase\b/, 'the switch case AST exists');
like($ast, qr/    Switch \{/, 'and the Switch statement variant');
my $lexer = read_file("$jawnjs/src/lexer.rs");
like($lexer, qr/"switch" => Kw::Switch/, 'the lexer tokenizes switch');
like($lexer, qr/"case" => Kw::Case/, 'and case');
like($lexer, qr/"default" => Kw::Default/, 'and default');
my $parser = read_file("$jawnjs/src/parser.rs");
like($parser, qr/fn parse_switch\b/, 'the parser parses switch statements');
my $runtime = read_file("$jawnjs/src/runtime.rs");
like($runtime, qr/Stmt::Switch \{ test, cases \}/, 'the runtime executes switch cases');
like($runtime, qr/fn switch_matches_cases_falls_through_and_runs_default/,
	'with a switch execution test');
like($design, qr/A4\.6 jawnjs `switch` statement landed 2026-12-24/,
	'the design note records the switch statement');
like($acceptance, qr/A4\.6 jawnjs `switch` statement landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A4.6 jawnjs for...in and for...of loops.
like($ast, qr/pub enum ForEachKind\b/, 'the for-each loop kind exists');
like($ast, qr/    ForEach \{/, 'and the ForEach statement variant');
like($parser, qr/fn try_parse_for_each\b/, 'the parser recognizes for in/of loops');
like($parser, qr/self\.at_ident\("of"\)/, 'and treats of contextually');
like($runtime, qr/fn for_each_keys\b/, 'the runtime walks object keys for for...in');
like($runtime, qr/fn for_each_values\b/, 'and iterable values for for...of');
like($runtime, qr/fn for_in_and_for_of_iterate_keys_and_values/,
	'with a loop iteration test');
like($design, qr/A4\.6 jawnjs `for\.\.\.in`\/`for\.\.\.of` loops landed 2026-12-24/,
	'the design note records the for-in/of loops');
like($acceptance, qr/A4\.6 jawnjs `for\.\.\.in`\/`for\.\.\.of` loops landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A7 canvas 2D text.
my $canvas = read_file("$domdir/src/canvas.rs");
like($canvas, qr/pub fn fill_text\b/, 'canvas text painting is present');
like($canvas, qr/pub fn measure_text\b/, 'canvas text measurement is present');
like($canvas, qr/pub fn set_font\b/, 'the canvas font setter parses sizes');
like($canvas, qr/pub fn set_text_align\b/, 'and text alignment');
like($canvas, qr/__jawn_canvas_fill_text/, 'the fillText host function is present');
like($canvas, qr/fillText: function/, 'the JS shim exposes fillText');
like($canvas, qr/measureText: function/, 'and measureText');
like($canvas, qr/impl jawn_ui::RenderTarget for Canvas/, 'Canvas paints through the jawn-ui text target');
like($canvas, qr/fn canvas_text_draws_glyphs_measures_and_aligns/,
	'with a canvas text test');
like($design, qr/A7 canvas 2D text \(`fillText`\/`measureText`\) landed 2026-12-24/,
	'the design note records canvas text');
like($acceptance, qr/A7 canvas 2D text \(`fillText`\/`measureText`\) landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: A5 web encodings.
my $encoding = read_file("$jtext/src/encoding.rs");
like($encoding, qr/pub fn base64_encode\b/, 'base64 encoding is present');
like($encoding, qr/pub fn base64_decode\b/, 'and decoding');
like($encoding, qr/pub fn btoa\b/, 'btoa is present');
like($encoding, qr/pub fn atob\b/, 'atob is present');
like($encoding, qr/pub fn text_encode\b/, 'TextEncoder support is present');
like($encoding, qr/pub fn text_decode\b/, 'TextDecoder support is present');
like($encoding, qr/globalThis\.TextEncoder = TextEncoder/, 'the shim installs TextEncoder');
like($encoding, qr/globalThis\.btoa = function/, 'and btoa');
my $lib = join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs));
like($lib, qr/jawn_web_text::\{[^}]*\bencoding\b/, 'the encoding module is wired in from jawn-web-text');
like($lib, qr/install_encoding_host_functions/, 'and installed on the page paths');
like($design, qr/A5 web encodings \(`atob`\/`btoa`, `TextEncoder`\/`TextDecoder`\) landed 2026-12-24/,
	'the design note records web encodings');
like($acceptance, qr/A5 web encodings \(`atob`\/`btoa`, `TextEncoder`\/`TextDecoder`\) landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: A3 CSS hsl and named colours.
my $style = read_file("$domdir/src/style.rs");
like($style, qr/fn hsl_to_rgb\b/, 'hsl converts to rgb');
like($style, qr/fn parse_hue\b/, 'hue units parse');
like($style, qr/fn named_color\b/, 'the named colour table exists');
like($style, qr/"rebeccapurple" => rgb/, 'and includes the extended CSS names');
like($style, qr/fn parses_hsl_and_full_named_colors/, 'with an hsl/named colour test');
like($design, qr/A3 CSS `hsl\(\)`\/`hsla\(\)` and full named colours landed 2026-12-24/,
	'the design note records hsl and named colours');
like($acceptance, qr/A3 CSS `hsl\(\)`\/`hsla\(\)` and full named colours landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
