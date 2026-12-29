# tests-for: engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/src/lexer.rs engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawn-web-net/src/policy.rs engine/crates/jawn-web-host/src/modules.rs engine/crates/jawn-web-host/src/scripts.rs scripts/jawn_web_harness.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4 tasks 51/54/55/57/60: jawnjs classes, typed arrays/DataView,
#            heap budgets and mark/sweep, harness --run rows, and the module
#            policy edge. Runs the crate unit tests for the new behavior.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $js = "$root/engine/crates/jawnjs/src";
my $web = "$root/engine/crates/jawn-web-host/src";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $runtime = read_file("$js/runtime.rs");
my $lexer = read_file("$js/lexer.rs");
my $ast = read_file("$js/ast.rs");
my $parser = read_file("$js/parser.rs");
my $policy = read_file("$root/engine/crates/jawn-web-net/src/policy.rs");
my $modules = read_file("$web/modules.rs");
my $scripts = read_file("$web/scripts.rs");
my $harness = read_file("$root/scripts/jawn_web_harness.pl");

# Slice 51: classes.
like($lexer, qr/Kw::Class\b/, 'the lexer knows class');
like($lexer, qr/Kw::Super\b/, 'and super');
like($ast, qr/Stmt::Class|Class \{/, 'the AST carries classes');
like($ast, qr/ClassMethodKind\b/, 'and class methods');
like($parser, qr/fn parse_class\b/, 'the parser builds classes');
like($runtime, qr/fn eval_class\b/, 'the runtime evaluates classes');
like($runtime, qr/classes_support_methods_statics_getters_inheritance_and_super/, 'with a unit test');
like($design, qr/A4\.6 jawnjs classes and inheritance landed 2026-12-24/, 'the design note records classes');
like($acceptance, qr/A4\.6 jawnjs classes and inheritance landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 54: typed arrays and DataView.
like($runtime, qr/pub enum TypedKind\b/, 'typed kinds exist');
like($runtime, qr/ObjKind::ArrayBuffer/, 'ArrayBuffer is a heap kind');
like($runtime, qr/fn typed_array_constructor\b/, 'typed constructors exist');
like($runtime, qr/fn data_view_constructor\b/, 'DataView constructor exists');
like($runtime, qr/fn call_typed_method\b/, 'typed methods are dispatched');
like($runtime, qr/fn call_dataview_method\b/, 'DataView methods are dispatched');
like($runtime, qr/typed_arrays_and_data_view_share_buffers_and_bounds/, 'with a unit test');
like($design, qr/A4\.6 jawnjs typed arrays and DataView landed 2026-12-24/, 'the design note records typed arrays');
like($acceptance, qr/A4\.6 jawnjs typed arrays and DataView landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 55: GC and heap budgets.
like($runtime, qr/pub fn heap_bytes\b/, 'heap byte accounting exists');
like($runtime, qr/pub fn set_max_heap_bytes\b/, 'the byte budget can be set');
like($runtime, qr/pub fn collect_garbage\b/, 'mark/sweep passes exist');
like($runtime, qr/ObjKind::Free/, 'swept slots are reused');
like($runtime, qr/heap_bytes_accounting_and_mark_sweep_reclaim_unreachable_objects/, 'with a unit test');
like($design, qr/A4\.6 jawnjs heap budgets and mark\/sweep landed 2026-12-24/, 'the design note records heap budgets');
like($acceptance, qr/A4\.6 jawnjs heap budgets and mark\/sweep landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 57: harness --run rows.
like($harness, qr/script_lifecycle => run_cargo_test/, 'harness runs script_lifecycle');
like($harness, qr/event_loop => run_cargo_test/, 'harness runs event_loop');
like($harness, qr/dom_forms_events => run_cargo_test/, 'harness runs dom_forms_events');
like($harness, qr/fetch_xhr_websocket => run_cargo_test/, 'harness runs fetch_xhr_websocket');
like($harness, qr/storage_cookies => run_cargo_test/, 'harness runs storage_cookies');
like($harness, qr/promises_timers_modules => run_cargo_test/, 'harness runs promises_timers_modules');
like($harness, qr/error_containment => run_cargo_test/, 'harness runs error_containment');
like($design, qr/A4\.7 harness executes all jawnjs rows landed 2026-12-24/, 'the design note records harness rows');
like($acceptance, qr/A4\.7 harness executes all jawnjs rows landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 60: module policy edge.
like($policy, qr/pub allow_remote_modules: bool/, 'ScriptPolicy carries allow_remote_modules');
like($policy, qr/deny_remote_modules\(/, 'a deny builder exists');
like($policy, qr/pub fn allows_module\b/, 'module policy checks exist');
like($modules, qr/allows_module\(/, 'module graph checks use the policy');
like($scripts, qr/allows_module\(/, 'external module scripts use the policy');
like($design, qr/A4\.1 module policy edge landed 2026-12-24/, 'the design note records module policy');
like($acceptance, qr/A4\.1 module policy edge landed 2026-12-24/, 'and the acceptance plan records it');

is(system($^X, '-c', "$root/scripts/jawn_web_harness.pl") >> 8, 0, 'the harness compiles');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 5 unless length $cargo;
	local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
	my $manifest = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
	like($out, qr/classes_support_methods_statics_getters_inheritance_and_super/, 'the class test ran');
	like($out, qr/typed_arrays_and_data_view_share_buffers_and_bounds/, 'the typed array test ran');
	like($out, qr/heap_bytes_accounting_and_mark_sweep_reclaim_unreachable_objects/, 'the GC test ran');
	my $web_out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web-host --features jawnjs module_policy 2>&1`;
	like($web_out, qr/test result: ok/, 'the module policy tests pass') or diag($web_out);
}

done_testing();
