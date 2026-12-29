# tests-for: engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/lexer.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/examples/runtime_probe.rs engine/crates/jawn-web-core/src/hardening.rs engine/crates/jawn-web-host/src/jawnjs_backend.rs engine/crates/jawn-web-host/src/jquery.rs engine/crates/jawn-web/tests/a4_house_smoke.rs engine/crates/jawn-web/tests/a4_host_boundary_audit.rs t/2163-jawnjs-house-js.t docs/engine-a-compatibility.md docs/compositor-backed-engine.md
# covers:    A4 next five slices 10: jawnjs async/await runtime and syntax breadth,
#            Symbol/WeakMap/WeakSet/BigInt, the house parse/run smoke harness,
#            and the A4.5 host-boundary audit for the newer host surfaces.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $js = "$root/engine/crates/jawnjs/src";
my $web = "$root/engine/crates/jawn-web";
my $ast = read_file("$js/ast.rs");
my $lexer = read_file("$js/lexer.rs");
my $parser = read_file("$js/parser.rs");
my $runtime = read_file("$js/runtime.rs");
my $hardening = read_file("$root/engine/crates/jawn-web-core/src/hardening.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $smoke = "$web/tests/a4_house_smoke.rs";
my $audit = "$web/tests/a4_host_boundary_audit.rs";

# Job 00000052: async/await runtime.
like($ast, qr/Await\(Box<Expr>\)/, 'the AST carries await');
like($parser, qr/Expr::Await/, 'the parser parses await in async bodies');
like($runtime, qr/is_async: bool/, 'async functions are marked in the runtime');
like($runtime, qr/fn await_value/, 'await unpacks promises and propagates rejections');
like($runtime, qr/async_functions_await_values_and_propagate_rejections/, 'with a unit test');
for my $doc ([$design, 'design'], [$acceptance, 'acceptance']) {
    like($doc->[0], qr/A4\.6 jawnjs async\/await runtime landed 2026-12-25/, "$doc->[1] records async/await");
}

# Job 00000071: await/class/async syntax breadth.
like($ast, qr/ClassField/, 'the AST carries class fields');
like($ast, qr/Yield\(Option<Box<Expr>>\)/, 'the AST carries yield');
like($ast, qr/Label\(String, Box<Stmt>\)/, 'the AST carries labeled statements');
like($parser, qr/fn parse_class_members/, 'class bodies parse members and fields');
like($parser, qr/fn parse_class_expr/, 'class expressions parse');
like($parser, qr/Expr::Class/, 'the parser builds class expressions');
like($parser, qr/async_depth/, 'the parser tracks async context for await');
like($parser, qr/generator_depth/, 'the parser tracks generator context for yield');
like($runtime, qr/class_async_fields_expressions_and_generator_syntax/, 'with a unit test');
for my $doc ([$design, 'design'], [$acceptance, 'acceptance']) {
    like($doc->[0], qr/A4\.6 jawnjs await and class\/async syntax breadth landed 2026-12-25/, "$doc->[1] records syntax breadth");
}

# Job 00000074: Symbol, WeakMap/WeakSet and BigInt.
like($lexer, qr/BigInt\(String\)/, 'the lexer emits BigInt tokens');
like($lexer, qr/Tok::BigInt/, 'BigInt literals lex with the n suffix');
like($ast, qr/BigInt\(String\)/, 'the AST carries BigInt literals');
like($runtime, qr/WeakMap\(Vec<\(ObjId, Value\)>\)/, 'WeakMap storage exists');
like($runtime, qr/WeakSet\(Vec<ObjId>\)/, 'WeakSet storage exists');
like($runtime, qr/Symbol\(u64, String\)/, 'Symbol values exist');
like($runtime, qr/fn symbol_constructor/, 'Symbol installs');
like($runtime, qr/fn weakmap_constructor/, 'WeakMap installs');
like($runtime, qr/fn bigint_constructor/, 'BigInt installs');
like($runtime, qr/symbol_weak_collections_and_bigint_work/, 'with a unit test');
for my $doc ([$design, 'design'], [$acceptance, 'acceptance']) {
    like($doc->[0], qr/A4\.6 jawnjs Symbol, WeakMap\/WeakSet and BigInt landed 2026-12-25/, "$doc->[1] records the built-ins");
}

# Job 00000077: house WebUI parse/run harness.
ok(-f $smoke, 'the house smoke harness test exists');
my $smoke_src = read_file($smoke);
like($smoke_src, qr/public\/js\/manager\/clock\.js/, 'the smoke harness runs the Clock helpers');
like($smoke_src, qr/public\/js\/manager\/manager\.js/, 'the smoke harness runs the manager boot index');
like($smoke_src, qr/representative_house_scripts_parse_on_jawnjs/, 'the smoke harness pins parse coverage');
like($smoke_src, qr/select_runtime\(Some\("jawnjs"\)\)/, 'the smoke harness runs on jawnjs');
like($design, qr/A4\.6 jawnjs house WebUI parse\/run harness landed 2026-12-25/, 'the design note records the harness');
like($acceptance, qr/A4\.6 jawnjs house WebUI parse\/run harness landed 2026-12-25/, 'the acceptance plan records the harness');
like($acceptance, qr/347 files, 347 parse, 0 fail/, 'the report pins 347/347 house parse coverage');
like($acceptance, qr/106 of 106 pass/, 'the report pins 102/102 runtime probes');

# Job 00000056: A4.5 host-boundary audit for newer host surfaces.
ok(-f $audit, 'the boundary audit test exists');
like($hardening, qr/pub fn guard_host/, 'guard_host is the shared boundary wrapper');
like($hardening, qr/pub const MAX_HOST_ARGS/, 'guard_host bounds the argument count');
my @audited = qw(xhr net canvas media audio rtc webauthn url_api trust indexeddb cache_storage service_worker history clipboard encoding);
for my $surface (@audited) {
    # The text layer lives in jawn-web-text, the network/storage layer in
    # jawn-web-net and the browser-feature leaves (media, audio, rtc,
    # clipboard, indexeddb) in jawn-web-leaf after the 00000652 crate split.
    my $dir = -f "$web/src/$surface.rs" ? "$web/src"
        : -f "$root/engine/crates/jawn-web-text/src/$surface.rs" ? "$root/engine/crates/jawn-web-text/src"
        : -f "$root/engine/crates/jawn-web-net/src/$surface.rs" ? "$root/engine/crates/jawn-web-net/src"
        : -f "$root/engine/crates/jawn-web-leaf/src/$surface.rs" ? "$root/engine/crates/jawn-web-leaf/src"
        : "$root/engine/crates/jawn-web-dom/src";
    my $path = "$dir/$surface.rs";
    my $src = read_file($path);
    my $registrations = () = $src =~ /define_host_function\(/g;
    my $guards = () = $src =~ /(?:crate|jawn_web_core)::hardening::guard_host\(/g;
    ok($registrations > 0, "$surface registers host functions");
    is($guards, $registrations, "$surface registers every host function through guard_host ($guards/$registrations)");
}
for my $doc ([$design, 'design'], [$acceptance, 'acceptance']) {
    like($doc->[0], qr/A4\.5 host-boundary audit for newer host surfaces landed 2026-12-25/, "$doc->[1] records the host-boundary audit");
}

# Run the crate and integration tests when this machine has cargo.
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
    my $js_out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($js_out);
    like($js_out, qr/async_functions_await_values_and_propagate_rejections/, 'the async/await test ran');
    my $web_out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --features jawnjs --test a4_house_smoke --test a4_host_boundary_audit 2>&1`;
    is($? >> 8, 0, 'the house smoke and boundary audit tests pass') or diag($web_out);
    like($web_out, qr/every_audited_surface_registers_guarded_host_functions/, 'the boundary audit test ran');
}

done_testing();
