# tests-for: engine/crates/jawnjs/src/regex.rs engine/crates/jawnjs/src/lexer.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawn-web/tests/a47_jawnjs_wiring.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.6 jawnjs regex literals, the dependency-free RegExp matcher,
#            the RegExp object (.test/.exec and source/flags) and String.replace
#            with string/regexp search, capture expansion and callbacks; also
#            the A4.6 check that every house shim script parses on jawnjs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $regex = "$root/engine/crates/jawnjs/src/regex.rs";
my $lexer = "$root/engine/crates/jawnjs/src/lexer.rs";
my $parser = "$root/engine/crates/jawnjs/src/parser.rs";
my $runtime = "$root/engine/crates/jawnjs/src/runtime.rs";
my $wiring = "$root/engine/crates/jawn-web/tests/a47_jawnjs_wiring.rs";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

ok(-f $regex, 'the dependency-free regex module exists');
for my $needle ('pub fn compile', 'pub fn find_from', 'pub fn find_all', 'pub struct Flags') {
    like(read_file($regex), qr/\Q$needle\E/, "regex.rs provides $needle");
}
like(read_file($lexer), qr/fn regex_allowed\b/, 'the lexer disambiguates division from regex');
like(read_file($lexer), qr/fn read_regex\b/, 'the lexer scans regex literals');
like(read_file($parser), qr/Expr::Regex \{ pattern, flags \}/, 'the parser builds regex literals');
like(read_file($runtime), qr/RegExp\(Regex\)/, 'the runtime has a RegExp object kind');
like(read_file($runtime), qr/fn string_replace\b/, 'String.replace handles regex and string searches');
like(read_file($runtime), qr/fn call_regexp_method\b/, 'RegExp .test/.exec are dispatched');
like(read_file($runtime), qr/regex_literals_match_and_replace/,
    'the regex runtime unit test is present');
like(read_file($wiring), qr/fn jawnjs_parses_every_house_shim\b/,
    'the house shim parse check is present');
like(read_file($engine_doc), qr/A4\.6 jawnjs regex literals and RegExp landed 2026-12-24/,
    'the engine design doc records the regex slice');
like(read_file($compat_doc), qr/\*\*Regex literals and RegExp:\*\*/,
    'the compatibility doc records the regex slice');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 2 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
    like($out, qr/regex_literals_match_and_replace \.\.\. ok/, 'the regex test ran');
}

done_testing();
