# tests-for: engine/crates/jawn-web-host/src/backend.rs engine/crates/jawn-web-host/src/jawnjs_backend.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web/Cargo.toml engine/crates/jawn-web/src/bin/jawn_web.rs engine/crates/jawn-web/tests/a47_jawnjs_wiring.rs desktop/jawnos_desktop/engine.py desktop/tests/test_jawn_web_runtime.py docs/compositor-backed-engine.md docs/engine-a-compatibility.md docs/webengine-interface.md
# covers:    A4.7 backend wiring: the JsRuntime backend registry/selection and
#            capability JSON, the jawnjs JsRuntime adapter behind its feature,
#            the host binary --runtime/--capabilities flags, the engine.py
#            degradation seam (js_runtime_status/jawn_web_capabilities, tested
#            by desktop/tests/test_jawn_web_runtime.py), and the docs that
#            record the slice. The real-page and
#            per-machine measurements remain later A4.7/A4.5 work; this pins
#            the selection, adapter and degradation contract.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $manifest = "$root/engine/Cargo.toml";
my $backend_rs = "$root/engine/crates/jawn-web-host/src/backend.rs";
my $adapter_rs = "$root/engine/crates/jawn-web-host/src/jawnjs_backend.rs";
my $lib_rs = "$root/engine/crates/jawn-web-host/src/lib.rs";
my $cargo_toml = "$root/engine/crates/jawn-web/Cargo.toml";
my $bin_rs = "$root/engine/crates/jawn-web/src/bin/jawn_web.rs";
my $wiring_test = "$root/engine/crates/jawn-web/tests/a47_jawnjs_wiring.rs";
my $py_test = "$root/desktop/tests/test_jawn_web_runtime.py";
my $engine_py = "$root/desktop/jawnos_desktop/engine.py";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";
my $webengine_doc = "$root/docs/webengine-interface.md";

# --- the Rust backend registry + adapter -----------------------------------
ok(-f $backend_rs, 'the backend selection module exists');
my $backend = read_file($backend_rs);
for my $needle (
    'pub fn select_runtime',
    'pub fn available_runtime_names',
    'pub fn runtime_capabilities_json',
    'pub fn normalize_runtime_name',
    'RUNTIME_BACKENDS',
    '"v8"',
    'NullRuntime',
) {
    like($backend, qr/\Q$needle\E/, "backend registry provides $needle");
}

ok(-f $adapter_rs, 'the jawnjs adapter exists');
my $adapter = read_file($adapter_rs);
for my $needle (
    'impl JsRuntime for JawnJsRuntime',
    'fn define_host_function',
    'fn call_global',
    'fn drain_jobs',
    'fn capabilities',
    'Runtime as JawnJs',
    'ObjId',
) {
    like($adapter, qr/\Q$needle\E/, "jawnjs adapter implements $needle");
}

my $lib = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
like($lib, qr/^pub mod backend;$/m, 'lib.rs declares the backend module');
like($lib, qr/#\[cfg\(feature = "jawnjs"\)\]\s*\npub mod jawnjs_backend;/,
    'the jawnjs adapter is feature-gated');
like($lib, qr/pub use backend::\{/, 'lib.rs re-exports the backend API');
like($lib, qr/select_runtime/, 'select_runtime is exported');
like($lib, qr/#\[cfg\(feature = "jawnjs"\)\]\s*\npub use (?:crate::)?jawnjs_backend::JawnJsRuntime;/,
    'JawnJsRuntime is exported under its feature');

my $toml = read_file($cargo_toml);
like($toml, qr/^jawnjs = \["dep:jawnjs", "jawn-web-host\/jawnjs"\]/m, 'the jawnjs cargo feature is declared');
like($toml, qr/jawnjs = \{ path = "\.\.\/jawnjs", optional = true \}/,
    'jawnjs is an optional path dependency');

ok(-f $bin_rs, 'the host binary exists');
my $bin = read_file($bin_rs);
like($bin, qr/--capabilities/, 'the host binary reports capabilities');
like($bin, qr/--runtime/, 'the host binary accepts --runtime');
like($bin, qr/select_runtime/, 'the host binary selects the JS backend');

ok(-f $wiring_test, 'the feature-gated wiring integration test exists');
my $wtest = read_file($wiring_test);
like($wtest, qr/#!\[cfg\(feature = "jawnjs"\)\]/, 'the integration test is feature-gated');
like($wtest, qr/jawnjs_runs_the_conformance_corpus_through_the_seam/,
    'the adapter runs the shared conformance corpus');

# --- the engine.py degradation seam ----------------------------------------
my $py = read_file($engine_py);
like($py, qr/JS_RUNTIME_BACKENDS = \("jawnjs", "v8", "none"\)/,
    'engine.py names the JS backend seam (jawnjs, v8, none)');
unlike($py, qr/spidermonkey/i, 'and has no SpiderMonkey backend or alias');
like($py, qr/def normalize_js_runtime/, 'engine.py normalizes JS runtime names');
like($py, qr/def js_runtime_status/, 'engine.py applies degradation status');
like($py, qr/def jawn_web_capabilities/, 'engine.py parses the host capability record');
like($py, qr/v8 backend is not built/, 'v8 degrades with an honest reason');
# The own engine is both a JS backend seam and (job 00000246) a selectable
# desktop engine, off by default and never chosen by auto; ladybird stays
# reserved/deferred.
like($py, qr/ENGINES = \("qt", "webkit", "jawn-web"\)/, 'qt, webkit and jawn-web are the desktop engines');
like($py, qr/DEFERRED = \("ladybird",\)/, 'ladybird stays reserved/deferred');

ok(-f $py_test, 'the python seam unittest file exists');
my $py_test_src = read_file($py_test);
like($py_test_src, qr/test_explicit_jawnjs_degrades/,
    'the python tests cover jawnjs degradation');
like($py_test_src, qr/test_v8_is_reserved_and_degrades_to_none/,
    'the python tests cover v8 reservation');

my $py_run = `cd "$root" && python3 -m unittest discover -s desktop/tests -p 'test_jawn_web_runtime.py' 2>&1`;
is($? >> 8, 0, 'engine.py JS seam python tests pass') or diag($py_run);
like($py_run, qr/OK/, 'the jawn-web runtime degradation unittest ran');

# --- docs ------------------------------------------------------------------
like(read_file($engine_doc), qr/A4\.7 backend wiring landed 2026-12-24/,
    'the engine design doc records the A4.7 wiring slice');
like(read_file($compat_doc), qr/A4\.7 wiring landed 2026-12-24/,
    'the compatibility doc records the A4.7 wiring');
like(read_file($webengine_doc), qr/jawn-web JS backend/,
    'the webengine interface note records the jawn-web JS backend seam');

# --- cargo: the jawnjs feature adapter test --------------------------------
my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 2 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    # Reuse the worktree target so the feature build is incremental; the gate's
    # t/2105 owns the clean full-suite run in its own temp target.
    my $out = `'$cargo' test --offline --manifest-path '$manifest' --features jawnjs -p jawn-web --test a47_jawnjs_wiring 2>&1`;
    is($? >> 8, 0, 'cargo test --features jawnjs a47 wiring passes') or diag($out);
    like($out, qr/jawnjs_runs_the_conformance_corpus_through_the_seam/,
        'the adapter conformance test ran');
}

done_testing();
