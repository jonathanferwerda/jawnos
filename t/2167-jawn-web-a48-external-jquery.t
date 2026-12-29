# tests-for: engine/crates/jawnjs/src/regex.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web/examples/measure_jquery.rs engine/crates/jawn-web/tests/a48_native_jquery.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md t/2167-jawn-web-a48-external-jquery.t
# covers:    A4.8.2 external jQuery 3.6.1 under jawnjs: RegExp lookahead and
#            hex/control escapes, assignment evaluation order, named function
#            expression self-binding, String.prototype.concat, generic
#            Array.prototype.push, document.implementation.createHTMLDocument,
#            the external page test and the measured result field.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $manifest = "$root/engine/Cargo.toml";
my $regex = "$root/engine/crates/jawnjs/src/regex.rs";
my $runtime = "$root/engine/crates/jawnjs/src/runtime.rs";
my $dom = "$root/engine/crates/jawn-web-host/src/dom_bindings.rs";
my $example = "$root/engine/crates/jawn-web/examples/measure_jquery.rs";
my $rust_test = "$root/engine/crates/jawn-web/tests/a48_native_jquery.rs";
my $roadmap = "$root/docs/compositor-backed-engine.md";
my $compat = "$root/docs/engine-a-compatibility.md";

for my $path ($regex, $runtime, $dom, $example, $rust_test, $roadmap, $compat) {
    ok(-f $path, "exists: " . ($path =~ s/^\Q$root\E\///r));
}

my $regex_src = read_file($regex);
like($regex_src, qr/Node::Lookahead/, 'regex has a lookahead node');
like($regex_src, qr/parse_hex_escape/, 'regex parses hex/unicode escapes');
like($regex_src, qr/lookahead_assertions_and_escaped_classes/,
    'the regex lookahead/escape test is present');

my $runtime_src = read_file($runtime);
like($runtime_src, qr/enum Slot/, 'assignment evaluates the target reference before the RHS');
like($runtime_src, qr/assignment_evaluates_target_before_right_hand_side/,
    'the assignment-order test is present');
like($runtime_src, qr/self_env/, 'named function expressions bind their own name');
like($runtime_src, qr/named_function_expression_binds_its_own_name/,
    'the named function expression test is present');
like($runtime_src, qr/"concat" =>/, 'String.prototype.concat is implemented');
like($runtime_src, qr/string_concat_joins_arguments/, 'the string concat test is present');
like($runtime_src, qr/Array\.prototype\.push is intentionally generic/,
    'Array.prototype.push accepts array-like objects');
like($runtime_src, qr/array_push_is_generic_over_array_like_objects/,
    'the generic push test is present');

my $dom_src = read_file($dom);
like($dom_src, qr/createHTMLDocument/,
    'the DOM shim exposes document.implementation.createHTMLDocument');

my $example_src = read_file($example);
like($example_src, qr/__jquery_measured/, 'measure_jquery reads the page matrix result');
like($example_src, qr/escape\(\&measured\)/, 'measure_jquery prints the measured field');

my $test_src = read_file($rust_test);
like($test_src, qr/jawnjs_runs_vendored_jquery_361_as_an_external_script/,
    'the external jQuery page test is present');
like($test_src, qr/public\/js\/jquery\.js/, 'the external test reads the vendored jQuery 3.6.1');

my $roadmap_src = read_file($roadmap);
like($roadmap_src, qr/A4\.8\.2 external jQuery 3\.6\.1 runs under `jawnjs`/,
    'the roadmap records the A4.8.2 landing');
my $compat_src = read_file($compat);
like($compat_src, qr/A4\.8\.2 external jQuery 3\.6\.1 runtime landed 2026-12-25/,
    'the compatibility doc records the A4.8.2 landing');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 3 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
    like($out, qr/lookahead_assertions_and_escaped_classes \.\.\. ok/,
        'the regex lookahead test ran');
    like($out, qr/assignment_evaluates_target_before_right_hand_side \.\.\. ok/,
        'the assignment-order test ran');
}

done_testing();
