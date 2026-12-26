# tests-for: scripts/jawn_web_measure.pl engine/Cargo.toml engine/Cargo.lock engine/crates/jawn-web-measure/Cargo.toml engine/crates/jawn-web-measure/src/lib.rs t/2165-phone-measure-runner.t docs/compositor-backed-engine.md
# covers:    the A4.5/A4.8.5 durable Android preload measurement runner
#            (job slice 00000078).

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/jawn_web_measure.pl";
my $workspace = "$root/engine/Cargo.toml";
my $crate_toml = "$root/engine/crates/jawn-web-measure/Cargo.toml";
my $crate_src = "$root/engine/crates/jawn-web-measure/src/lib.rs";
my $doc = "$root/docs/compositor-backed-engine.md";

ok(-f $script, 'scripts/jawn_web_measure.pl exists');
ok(-f $workspace, 'the engine workspace manifest exists');
ok(-f $crate_toml, 'the jawn-web-measure crate manifest exists');
ok(-f $crate_src, 'the jawn-web-measure preload library exists');
ok(-f $doc, 'the compositor roadmap exists');

my $compile = `$^X -c '$script' 2>&1`;
is($? >> 8, 0, 'jawn_web_measure.pl compiles') or diag($compile);

my $help = `$^X '$script' --help 2>&1`;
is($? >> 8, 0, 'jawn_web_measure.pl --help exits 0');
like($help, qr/--preload/, 'the help documents --preload');
like($help, qr/--threads/, 'the help documents --threads');
like($help, qr/--ime/, 'the help documents --ime');
like($help, qr/--no-preload/, 'the help documents --no-preload');
like($help, qr/Android LD_PRELOAD runner/, 'the help names the Android LD_PRELOAD runner');

my $script_src = read_file($script);
like($script_src, qr/sub resolve_ndk/, 'the script resolves the Android NDK');
like($script_src, qr/sub ndk_host_bin/, 'the script finds the NDK host tools');
like($script_src, qr{/system/build\.prop}, 'the script detects an Android peer');
like($script_src, qr/aarch64-linux-android/, 'the script cross-builds for aarch64 Android');
like($script_src, qr/libjawn_web_measure\.so/, 'the script names the preload library');
like($script_src, qr/LD_PRELOAD=/, 'the script runs the library through LD_PRELOAD');
like($script_src, qr/JAWN_MEASURE_PRELOAD/, 'the script sets the preload opt-in flag');
like($script_src, qr/JAWN_MEASURE_MODE/, 'the script forwards the page mode');
like($script_src, qr/'--mode', 'threads'/, 'the script forwards the threads mode');
like($script_src, qr/\$opt\{ime\} \? 'ime'/, 'the script forwards the IME probe mode');
like($script_src, qr/llvm-strip/, 'the script strips the aarch64 library');
like($script_src, qr/base64 -d > "\$HOME\/libjawn_web_measure\.so"/, 'the script copies the library to the peer');

my $crate = read_file($crate_toml);
like($crate, qr/crate-type = \["cdylib"\]/, 'jawn-web-measure builds as a cdylib');
like($crate, qr/jawn-web = \{ path = "\.\.\/jawn-web", features = \["jawnjs"\] \}/,
    'the preload library links jawn-web with jawnjs');
like($crate, qr/jawn-web-android = \{ path = "\.\.\/jawn-web-android" \}/,
    'and the Android host for the IME probe');

my $source = read_file($crate_src);
like($source, qr/link_section = "\.init_array"/, 'the library runs from an init_array constructor');
like($source, qr/JAWN_MEASURE_PRELOAD/, 'the constructor is gated by JAWN_MEASURE_PRELOAD');
like($source, qr/JQueryPolicy::house\(\)/, 'the library runs the native jQuery page');
like($source, qr/measure_page\(/, 'the library records the shared Measurement shape');
like($source, qr/fn pss_kb/, 'the library records PSS beside RSS');
like($source, qr/android-preload/, 'the library tags its record with the preload runner');
like($source, qr/mode == "base"/, 'the library supports the base measurement page');
like($source, qr/fn measure_threads/, 'the library has a threads measurement');
like($source, qr/__threads\.done/, 'the threads page waits for spawned callbacks');
like($source, qr/threads_ok/, 'the threads record reports callback results');
like($source, qr/fn measure_ime/, 'the library has an IME composition/commit probe');
like($source, qr/AndroidImeEvent::BeginComposing/, 'which drives the Android IME bridge begin/update/commit');
like($source, qr/js_events_ok/, 'and checks the JS composition/input listeners saw the events');
like($source, qr/mode == "ime"/, 'the library supports the IME probe mode');
like($source, qr/std::process::exit\(0\)/, 'the constructor exits before the shell runs');

my $ws = read_file($workspace);
like($ws, qr/"crates\/jawn-web-measure"/, 'the preload crate is a workspace member');

my $doc_src = read_file($doc);
like($doc_src, qr/Phone measurement runner \(00000078, landed 2026-12-24\)/,
    'the roadmap records the landed phone runner');
like($doc_src, qr/engine\/crates\/jawn-web-measure/, 'the roadmap names the preload crate');
like($doc_src, qr/--peer phone --jquery\s+native/, 'the roadmap shows the phone measurement command');
like($doc_src, qr/JAWN_MEASURE_PRELOAD=1/, 'the roadmap documents the preload opt-in');
like($doc_src, qr/A4\.9\.5 per-machine thread measurements \(2026-12-25\)/,
    'the roadmap records the A4.9.5 thread measurements');
like($doc_src, qr/\| dev \| threads \|/, 'the thread measurement table has the dev row');
like($doc_src, qr/\| Laptop \| threads \|/, 'the thread measurement table has the laptop row');
like($doc_src, qr/\| phone \| threads \|/, 'the thread measurement table has the phone row');
like($doc_src, qr/A3\/A8 phone soft-keyboard IME run recorded 2026-12-25/,
    'the roadmap records the phone soft-keyboard IME run');
like($doc_src, qr/--peer phone --ime/, 'the roadmap shows the phone IME command');

done_testing();
