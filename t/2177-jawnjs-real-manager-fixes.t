# tests-for: engine/crates/jawnjs/src/lexer.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web-host/src/scripts.rs engine/crates/jawn-web-core/src/watchdog.rs engine/crates/jawn-web/tests/a49_real_manager_js.rs scripts/jawn_web_harness.pl docs/engine-a-compatibility.md docs/compositor-backed-engine.md t/2177-jawnjs-real-manager-fixes.t
# covers:    jobs 00000270 / 00000271: the real Manager page's vendored jQuery +
#            jQuery UI load under jawnjs and the real Manager bundle.js parses
#            under the house parse budget; the watchdog reports the real parse
#            error instead of "script interrupted by the watchdog".

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $lexer = "$root/engine/crates/jawnjs/src/lexer.rs";
my $parser = "$root/engine/crates/jawnjs/src/parser.rs";
my $runtime = "$root/engine/crates/jawnjs/src/runtime.rs";
my $dom = "$root/engine/crates/jawn-web-host/src/dom_bindings.rs";
my $scripts = "$root/engine/crates/jawn-web-host/src/scripts.rs";
my $watchdog = "$root/engine/crates/jawn-web-core/src/watchdog.rs";
my $test = "$root/engine/crates/jawn-web/tests/a49_real_manager_js.rs";
my $harness = "$root/scripts/jawn_web_harness.pl";
my $acceptance = "$root/docs/engine-a-compatibility.md";
my $design = "$root/docs/compositor-backed-engine.md";

for my $path ($lexer, $parser, $runtime, $dom, $scripts, $watchdog, $test, $harness, $acceptance, $design) {
    ok(-f $path, "exists: " . ($path =~ s/^\Q$root\E\///r));
}

my $lexer_src = read_file($lexer);
like($lexer_src, qr/fn regex_allowed\(tokens: &\[\(Tok, TokenSpan\)\]\)/,
    'the lexer sees token history when deciding regex vs division');
like($lexer_src, qr/Kw::If \| Kw::While \| Kw::For/,
    'a ) closing an if/while/for head allows a regex literal');
like($lexer_src, qr/regex_literal_may_start_a_statement_after_a_control_flow_head/,
    'lexer unit test for a regex after a control-flow head exists');
like($lexer_src, qr/slash_after_an_expression_is_division_not_a_regex/,
    'lexer unit test for division after an expression exists');

my $parser_src = read_file($parser);
like($parser_src, qr/max_source_bytes: 8_000_000/,
    'the house parse budget covers the real Manager bundle bytes');
like($parser_src, qr/max_tokens: 2_000_000/,
    'the house parse budget covers the real Manager bundle tokens');
like($parser_src, qr/parse error at token \{\} \(/,
    'a parse error names the token index');

my $runtime_src = read_file($runtime);
for my $needle ('collect_var_names', 'collect_pattern_names', 'fn var_env', 'var_scope') {
    like($runtime_src, qr/\Q$needle\E/, "runtime provides $needle");
}
like($runtime_src, qr/var_declarations_hoist_to_their_function_scope/,
    'var hoisting unit test exists');
like($runtime_src, qr/\.entry\(name\.clone\(\)\)[\s\S]{0,120}or_insert\(Value::Undefined\)/,
    'a bare var declaration keeps the existing binding');

my $dom_src = read_file($dom);
for my $needle (qw(STYLE_PROPERTY_NAMES styleProto styleCssName styleCamelName styleStore styleFind)) {
    like($dom_src, qr/\b\Q$needle\E\b/, "dom bindings provide $needle");
}
like($dom_src, qr/if \(nav\.userAgent === undefined\)/,
    'the navigator shim keeps an existing userAgent');

my $watchdog_src = read_file($watchdog);
like($watchdog_src, qr/lower\.contains\("parse error"\)/,
    'parse errors are not watchdog stops');
like($watchdog_src, qr/parse_budget_errors_are_not_watchdog_stops/,
    'watchdog unit test for parse-budget messages exists');

my $scripts_src = read_file($scripts);
like($scripts_src, qr/format!\("\{\}: \{\}", stop\.message\(\), failure\.message\)/,
    'module watchdog failures append the real error');
like($scripts_src, qr/format!\("\{\}: \{\}", stop\.message\(\), error\.message\)/,
    'classic watchdog failures append the real error');

my $test_src = read_file($test);
like($test_src, qr/fn jquery_ui_loads_under_jawnjs/, 'jQuery UI real-page test exists');
like($test_src, qr/fn house_parse_budget_covers_the_real_manager_bundle/,
    'real Manager bundle parse budget test exists');

my $harness_src = read_file($harness);
like($harness_src, qr/id => 'real_manager_js'/, 'harness has the real Manager js row');
like($harness_src, qr/a49_real_manager_js/, 'harness row runs a49_real_manager_js');

like(read_file($acceptance), qr/00000270/, 'the acceptance doc records job 00000270');
like(read_file($acceptance), qr/00000271/, 'the acceptance doc records job 00000271');
like(read_file($design), qr/00000270/, 'the design note records job 00000270');
like(read_file($design), qr/00000271/, 'the design note records job 00000271');

done_testing();
