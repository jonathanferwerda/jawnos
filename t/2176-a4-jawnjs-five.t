# tests-for: engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/src/runtime_suspend.rs engine/crates/jawnjs/src/lib.rs engine/crates/jawnjs/examples/parse_corpus.rs engine/crates/jawn-web/tests/a4_house_smoke.rs engine/crates/jawn-web/examples/measure_page.rs engine/crates/jawn-web-measure/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md t/2176-a4-jawnjs-five.t
# covers:    A4.6/A4.5 five slices: jawnjs ES modules, class private fields and
#            field-init order, vendor/dos parse follow-ups and exclusions,
#            house WebUI full-page smoke expansion, per-machine runtime
#            measurements.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $ast = "$root/engine/crates/jawnjs/src/ast.rs";
my $parser = "$root/engine/crates/jawnjs/src/parser.rs";
my $runtime = "$root/engine/crates/jawnjs/src/runtime.rs";
my $suspend = "$root/engine/crates/jawnjs/src/runtime_suspend.rs";
my $lib = "$root/engine/crates/jawnjs/src/lib.rs";
my $corpus = "$root/engine/crates/jawnjs/examples/parse_corpus.rs";
my $smoke = "$root/engine/crates/jawn-web/tests/a4_house_smoke.rs";
my $measure = "$root/engine/crates/jawn-web/examples/measure_page.rs";
my $preload = "$root/engine/crates/jawn-web-measure/src/lib.rs";
my $design = "$root/docs/compositor-backed-engine.md";
my $acceptance = "$root/docs/engine-a-compatibility.md";

for my $path ($ast, $parser, $runtime, $suspend, $lib, $corpus, $smoke, $measure, $preload, $design, $acceptance) {
    ok(-f $path, "exists: " . ($path =~ s/^\Q$root\E\///r));
}

my $ast_src = read_file($ast);
like($ast_src, qr/Import \{/, 'module import AST exists');
like($ast_src, qr/ExportDecl/, 'module export AST exists');
like($ast_src, qr/DynamicImport\(Box<Expr>\)/, 'dynamic import AST exists');
like($ast_src, qr/ComputedMethod/, 'computed object method AST exists');
like($ast_src, qr/^\s+Or,/m, 'logical or assignment op exists');
like($ast_src, qr/^\s+Nullish,/m, 'nullish assignment op exists');

my $parser_src = read_file($parser);
like($parser_src, qr/fn parse_import_decl/, 'parser parses import declarations');
like($parser_src, qr/fn parse_export_decl/, 'parser parses export declarations');
like($parser_src, qr/fn vendor_bundle\(\)/, 'parser has an explicit vendor bundle budget');
like($parser_src, qr/AssignOp::Or/, 'parser handles logical assignment');

my $runtime_src = read_file($runtime);
for my $needle (qw(ModuleLoader eval_module_with_loader private_key rewrite_stmts_private)) {
    like($runtime_src, qr/\Q$needle\E/, "runtime provides $needle");
}
like($runtime_src, qr/modules_import_export_live_bindings_and_namespaces/, 'module import/export test exists');
like($runtime_src, qr/modules_reexports_cycles_dynamic_import_and_containment/, 'module reexport/cycle/dynamic import test exists');
like($runtime_src, qr/class_private_fields_methods_and_getters_are_isolated_per_class/, 'private isolation test exists');
like($runtime_src, qr/class_field_init_order_and_generators_use_private_brands/, 'field init/generator private test exists');
like($runtime_src, qr/logical_assignments_short_circuit/, 'logical assignment test exists');

like(read_file($lib), qr/ModuleLoader/, 'ModuleLoader is exported');
like(read_file($suspend), qr/ComputedMethod/, 'suspend walker handles computed object methods');

my $corpus_src = read_file($corpus);
like($corpus_src, qr/fn vendor_bundle_file/, 'corpus classifies vendor bundles');
like($corpus_src, qr/fn exclusion_reason/, 'corpus records exclusion reasons');
like($corpus_src, qr/\\"excluded\\"/, 'corpus JSON reports excluded bundles');

my $smoke_src = read_file($smoke);
like($smoke_src, qr/public\/js\/manager\/handlers\.js/, 'smoke covers form handlers');
like($smoke_src, qr/public\/js\/manager\/attributes\.js/, 'smoke covers form attributes');
like($smoke_src, qr/public\/js\/universal\/10_webui_dom\.js/, 'smoke covers universal pages');
like($smoke_src, qr/representative_form_and_universal_pages_load_under_the_shims/, 'smoke load test exists');

my $measure_src = read_file($measure);
like($measure_src, qr/\\"fps\\"/, 'measure_page records fps');
like($measure_src, qr/idle_cpu_ms/, 'measure_page records idle CPU');
like($measure_src, qr/pss_kb/, 'measure_page records PSS');
like($measure_src, qr/threads_ok/, 'measure_page records spawned callback results');
like(read_file($preload), qr/idle_cpu_ms/, 'preload runner records idle CPU');
like(read_file($preload), qr/threads_ok/, 'preload runner records spawned callback results');

my $design_src = read_file($design);
like($design_src, qr/A4\.5\/A4\.7 per-machine runtime measurements \(2026-12-25\)/, 'design doc has the runtime measurement table');
like($design_src, qr/A4\.6\/A4\.5 five slices landed 2026-12-25/, 'design doc records the five slices');
like($design_src, qr/\| Laptop \| jawnjs \|/, 'measurement table carries the laptop jawnjs row');
like($design_src, qr/\| phone \| jawnjs \|/, 'measurement table carries the phone jawnjs row');
my $acceptance_src = read_file($acceptance);
like($acceptance_src, qr/A4\.6\/A4\.5 five slices landed 2026-12-25/, 'compat doc records the five slices');
like($acceptance_src, qr/376 of\s+376 files parse, 0 failed, 0\s+excluded/, 'compat doc records the current corpus count');
like($acceptance_src, qr/347 files, 347 parse, 0 fail/, 'compat doc keeps the house parse coverage');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}
SKIP: {
    skip 'no cargo toolchain on this machine', 2 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $manifest = "$root/engine/Cargo.toml";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
    like($out, qr/modules_import_export_live_bindings_and_namespaces \.\.\. ok/, 'the module test ran');
}

done_testing();
