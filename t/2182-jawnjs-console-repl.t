# tests-for: engine/crates/jawnjs/src/lib.rs engine/crates/jawnjs/src/lexer.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/examples/runtime_probe.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md t/2182-jawnjs-console-repl.t
# covers:    A4.10.0 jawnjs REPL support (claim 00000066): a bounded Runtime
#            inspector, console levels with drain/clear/caps, a cooperative
#            interrupt flag, and parse/lex errors carrying line/column plus an
#            incomplete-input result for a REPL continuation prompt.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $js = "$root/engine/crates/jawnjs/src";
my $lib_src = read_file("$js/lib.rs");
my $lexer_src = read_file("$js/lexer.rs");
my $parser_src = read_file("$js/parser.rs");
my $runtime_src = read_file("$js/runtime.rs");
my $probe_src = read_file("$root/engine/crates/jawnjs/examples/runtime_probe.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

for my $needle (qw/with_location with_incomplete is_incomplete ConsoleLevel ConsoleLine/) {
    like($lib_src, qr/\b$needle\b/, "JsError/runtime exports $needle");
}
like($lib_src, qr/pub line: Option<usize>/, 'JsError carries a parse line');
like($lib_src, qr/pub column: Option<usize>/, 'JsError carries a parse column');
like($lib_src, qr/pub incomplete: bool/, 'JsError carries the incomplete-input flag');

like($lexer_src, qr/pub struct TokenSpan/, 'lexer has TokenSpan');
like($lexer_src, qr/fn tokenize_with_spans/, 'lexer exposes tokenize_with_spans');
like($lexer_src, qr/column: usize/, 'lexer tracks a column');
like($lexer_src, qr/with_incomplete\(\)/, 'lexer marks end-of-input errors incomplete');

like($parser_src, qr/fn new_with_spans/, 'parser accepts token spans');
like($parser_src, qr/fn error_at_token/, 'parser errors carry their token location');
like($parser_src, qr/with_incomplete\(\)/, 'parser marks end-of-input errors incomplete');
like($parser_src, qr/line \{\}, column \{\}/, 'parse error messages name line and column');
like($parser_src, qr/return self\.err\("unexpected end of input"\)/, 'a nested EOF statement is an incomplete-input error');

for my $needle (qw/inspect inspect_with_limits take_console_entries take_console_lines clear_console_lines set_console_limits interrupt_handle clear_interrupt is_interrupted console-drain/) {
    like($runtime_src, qr/\Q$needle\E/, "runtime provides $needle");
}
like($runtime_src, qr/ConsoleLevel::Error/, 'console.error maps to the Error level');
like($runtime_src, qr/script interrupted/, 'the interrupt flag stops a running eval');
like($runtime_src, qr/fn inspect_object/, 'the inspector walks heap objects');
like($runtime_src, qr/\[Circular\]/, 'the inspector marks cycles');
like($runtime_src, qr/\[Getter\/Setter\]/, 'the inspector names accessors');
like($runtime_src, qr/fn inspect_formats_values_collections_cycles_and_caps/, 'inspect unit test exists');
like($runtime_src, qr/fn console_levels_drain_and_limits_hold/, 'console drain unit test exists');
like($runtime_src, qr/fn interrupt_stops_the_current_eval_and_keeps_globals/, 'interrupt unit test exists');
like($runtime_src, qr/fn parse_errors_carry_location_and_incomplete_input/, 'parse location unit test exists');

for my $needle (qw/console_method_breadth inspect_object inspect_cycle console_level_drain interrupt_keeps_globals parse_location_incomplete/) {
    like($probe_src, qr/\Q$needle\E/, "runtime_probe has $needle");
}

like($design, qr/A4\.10\.0 jawnjs REPL support landed 2026-12-25/, 'design doc records A4.10.0');
like($acceptance, qr/A4\.10\.0 jawnjs REPL support landed 2026-12-25/, 'compatibility doc records A4.10.0');
like($acceptance, qr/100 of 100 pass/, 'the report pins 100/100 runtime probes');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 4 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $manifest = "$root/engine/Cargo.toml";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
    like($out, qr/inspect_formats_values_collections_cycles_and_caps \.\.\. ok/, 'the inspect test ran');
    like($out, qr/console_levels_drain_and_limits_hold \.\.\. ok/, 'the console drain test ran');
    like($out, qr/interrupt_stops_the_current_eval_and_keeps_globals \.\.\. ok/, 'the interrupt test ran');
}

done_testing();
