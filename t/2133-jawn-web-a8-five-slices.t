# tests-for: engine/crates/jawn-web-android/ engine/crates/jawn-web-leaf/src/media.rs engine/Cargo.toml engine/Cargo.lock scripts/build_engine.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the five A8 Android host slices: the NDK r30 cross-build of the
#            new jawn-web-android cdylib, the SurfaceView page host, touch
#            hit testing and pointer/click dispatch, IME and lifecycle with
#            background audio, and the existing Java JNI bridge contract.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawn-web-android";
my $engine_doc = "$root/docs/compositor-backed-engine.md";
my $compat_doc = "$root/docs/engine-a-compatibility.md";

# Slice 1: NDK r30 cross-build and the workspace/staging wiring.
for my $file (qw(Cargo.toml src/lib.rs src/host.rs src/input.rs src/ime.rs src/lifecycle.rs src/bridge.rs src/abi.rs tests/a8_android_five_slices.rs)) {
    ok(-f "$crate/$file", "jawn-web-android $file exists");
}
my $cargo_toml = read_file("$crate/Cargo.toml");
like($cargo_toml, qr/crate-type = \["rlib", "cdylib"\]/,
    'the Android host builds a cdylib alongside the rlib');
like($cargo_toml, qr/jawn-web = \{ path = "\.\.\/jawn-web", features = \["jawnjs"\] \}/,
    'and depends on jawn-web with the jawnjs runtime');
like($cargo_toml, qr/jawn-ui = \{ path = "\.\.\/jawn-ui", features = \["android"\] \}/,
    'and jawn-ui with the Android SurfaceView feature');
like(read_file($manifest), qr/"crates\/jawn-web-android"/,
    'the engine workspace includes jawn-web-android');
my $build_engine = read_file("$root/scripts/build_engine.pl");
like($build_engine, qr/-p', 'jawn-web-android'/, 
    'build_engine.pl cross-builds the Android web host');
like($build_engine, qr/libjawn_web_android\.so/,
    'and stages libjawn_web_android.so beside libjawn_ui.so');

# Slice 2: SurfaceView page host and process binding.
my $host_src = read_file("$crate/src/host.rs");
like($host_src, qr/pub struct AndroidPageHost/, 'the page host is public');
like($host_src, qr/pub trait FrameTarget/, 'frames present through a target seam');
like($host_src, qr/ProcessTable::new\(\)/, 'the host binds a content process');
like($host_src, qr/SiteKey::new\(origin, "android"\)/, 'bound to the page site');
like($host_src, qr/pub fn present_if_needed/, 'presentation is damage-driven');
like($host_src, qr/pub fn load_html/, 'and a reload rebinds the process');
like($host_src, qr/fn script_failure_summary/, 'contained script failures are summarized in last_error');
like($host_src, qr/Ok\(report\) => script_failure_summary\(&report\)/,
    'the page run records its script report');
like($host_src, qr/fn load_result_abi/, 'the host maps a load result to the ABI code and error');
like(read_file("$crate/src/abi.rs"), qr/crate::load_result_abi\(result, summary\.as_deref\(\)\)/,
    'the C ABI publishes the failure summary after loadHtml');
like(read_file("$crate/tests/a8_android_five_slices.rs"), qr/load_result_abi_reports_code_and_summary/,
    'and a host test pins the result mapping');
like(read_file("$crate/src/abi.rs"), qr/jawn_web_android_attach/,
    'the C ABI attaches an ANativeWindow Surface');
like(read_file("$crate/src/abi.rs"), qr/jawn_web_android_present/,
    'and presents frames');

# Slice 3: touch hit testing and pointer/click dispatch.
my $input_src = read_file("$crate/src/input.rs");
like($input_src, qr/pub fn hit_test/, 'touch hit-tests laid-out element boxes');
like($input_src, qr/pub fn node_from_element_path/, 'and maps element paths to DOM nodes');
like($input_src, qr/pub enum AndroidTouchPhase/, 'Android touch phases are modelled');
like($input_src, qr/pub const TAP_SLOP_PX/, 'with a tap slop');
like($input_src, qr/with_pointer\(touch\.pointer_id\.max\(0\) as u32, "touch", true\)/,
    'pointer events carry pointer type touch');
like($input_src, qr/page\.dom\.click_at\(node, touch\.x, touch\.y, 0\)/,
    'a tap clicks form controls with their default actions');

# Slice 4: IME and lifecycle/background audio.
my $ime_src = read_file("$crate/src/ime.rs");
like($ime_src, qr/pub enum AndroidImeEvent/, 'IME events are modelled');
like($ime_src, qr/composition_start_to_js\(runtime, node\)/, 'composition begins on the focused control through the JS-forwarding wrapper');
like($ime_src, qr/composition_commit_to_js\(runtime, node, &text\)/, 'and commits text through the JS-forwarding wrapper');
like($ime_src, qr/insert_text_to_js\(runtime, node/, 'text and key inserts use the JS-forwarding wrappers');
like($ime_src, qr/fn handle_key/, 'hardware keys go through keydown');
my $life_src = read_file("$crate/src/lifecycle.rs");
like($life_src, qr/BackgroundAudio/, 'background audio is a lifecycle state');
like($life_src, qr/pub struct LifecycleController/, 'the controller is pure state');
like(read_file("$root/engine/crates/jawn-web-leaf/src/media.rs"),
    qr/pub fn pause_all_playing/, 'MediaHub pauses playing media on background');
like(read_file("$crate/src/abi.rs"), qr/jawn_web_android_ime_commit/,
    'the C ABI exports the IME surface');
like(read_file("$crate/src/abi.rs"), qr/jawn_web_android_lifecycle/,
    'and the lifecycle surface');

# Slice 5: existing Java JNI bridge contract.
my $bridge_src = read_file("$crate/src/bridge.rs");
like($bridge_src, qr/pub const BRIDGE_CLASSES/, 'the JNI bridge contract is declared');
like($bridge_src, qr/com\/jawnos\/app\/JawnSms/, 'naming the existing Java bridge classes');
like($bridge_src, qr/ANDROID_BRIDGE_SHIM_JS/, 'the jawnos.android shim is present');
like($bridge_src, qr/jawnos\.android/, 'exposing jawnos.android.call');
like($bridge_src, qr/BridgeError::Refused/, 'untrusted content is refused');
like($bridge_src, qr/pub trait BridgeTransport/, 'calls cross a transport seam');
like(read_file("$crate/src/abi.rs"), qr/jawn_web_android_set_bridge/,
    'the app JNI shim installs the bridge callback');

# Docs record all five slices.
for my $needle (
    'A8 NDK r30 cross-build landed 2026-12-24',
    'A8 SurfaceView page host landed 2026-12-24',
    'A8 touch input landed 2026-12-24',
    'A8 IME, lifecycle and background audio landed 2026-12-24',
    'A8 existing JNI bridges landed 2026-12-24',
) {
    like(read_file($engine_doc), qr/\Q$needle\E/,
        "the engine design doc records: $needle");
    like(read_file($compat_doc), qr/\Q$needle\E/,
        "the compatibility doc records: $needle");
}
for my $doc_pair ([ 'the engine design doc', $engine_doc ], [ 'the compatibility doc', $compat_doc ]) {
    like(read_file($doc_pair->[1]),
        qr/A3\/A8 phone soft-keyboard IME run recorded 2026-12-25 \(job 00000231\)/,
        "$doc_pair->[0] records the phone soft-keyboard IME run");
}

# The crate tests run on the desktop (jawnjs runtime, pure host).
my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 4 unless length $cargo;

    my $target = tempdir(CLEANUP => 1);
    local $ENV{CARGO_TARGET_DIR} = $target;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web-android 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawn-web-android passes') or diag($out);
    like($out, qr/test result: ok/, 'the jawn-web-android tests ran');
    like($out, qr/jni_bridge_contract_validates_and_crosses_the_js_shim/,
        'the JNI bridge/JS shim test ran');
    like($out, qr/ime_composition_and_input_events_reach_js_listeners/,
        'the IME JS listener test ran');
}

done_testing();
