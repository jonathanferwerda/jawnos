# tests-for: engine/crates/jawn-web-android/src/abi.rs engine/crates/jawn-web-android/src/bin/jawn_web_content.rs engine/crates/jawn-web-android/src/content_process.rs engine/crates/jawn-web-android/src/lib.rs engine/crates/jawn-web-android/Cargo.toml engine/crates/jawn-web-android/tests/a8_android_content_bin.rs scripts/build_engine.pl docs/engine-a-compatibility.md docs/compositor-backed-engine.md
# covers:    the A8.2 Android content-process ABI wiring: the
#            jawn_web_android_content_* C symbols, the jawn-web-content guest
#            binary and its staging as libjawn_web_host.so in the app's
#            jniLibs, and the docs recording the slice.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web-android";
my $abi = read_file("$crate/src/abi.rs");

for my $symbol (qw(
	jawn_web_android_content_attach
	jawn_web_android_content_load
	jawn_web_android_content_resize
	jawn_web_android_content_present
	jawn_web_android_content_input
	jawn_web_android_content_pump
	jawn_web_android_content_step
	jawn_web_android_content_json
	jawn_web_android_content_detach
)) {
	like($abi, qr/pub extern "C" fn $symbol\b/, "the C ABI exports $symbol");
}
like($abi, qr/AndroidContentHost::open_with_launch/, 'content_load opens the content-process host');
like($abi, qr/android_content_launch_for_url/, 'and keys the sandbox on the page url origin');
like($abi, qr/first_party != 0/, 'first_party selects the Manager sandbox');
like($abi, qr/ContentHostStep::Crashed/, 'step reports a crash');
like($abi, qr/ContentHostStep::Restarted/, 'and a relaunch');
like($abi, qr/framesPresented/, 'the content json carries the frame count');
like($abi, qr/jawn_web_android_content_detach/, 'and a detach shuts the guest down');

my $cargo = read_file("$crate/Cargo.toml");
like($cargo, qr/\[\[bin\]\]\s*\nname = "jawn-web-content"\s*\npath = "src\/bin\/jawn_web_content\.rs"/,
	'the crate declares the jawn-web-content guest binary');
my $guest = read_file("$crate/src/bin/jawn_web_content.rs");
like($guest, qr/parse_content_process_args/, 'the guest parses the content-process arguments');
like($guest, qr/config\.enforce_sandbox\(\)/, 'and applies the sandbox limits before serving');
like($guest, qr/run_content_process_stdio/, 'then serves the page window over stdio');

my $build = read_file("$root/scripts/build_engine.pl");
like($build, qr/'--bin',\s*'jawn-web-content'/, 'build_engine.pl --android builds the guest binary');
like($build, qr/libjawn_web_host\.so/, 'and stages it in the app jniLibs as libjawn_web_host.so');

my $lib = read_file("$crate/src/lib.rs");
like($lib, qr/android_content_launch_for_url/, 'the crate exports the url launch helper');
like($lib, qr/AndroidContentHost/, 'and the content-process host');

my $compat = read_file("$root/docs/engine-a-compatibility.md");
my $design = read_file("$root/docs/compositor-backed-engine.md");
for my $doc ([ 'engine-a-compatibility', $compat ], [ 'compositor-backed-engine', $design ]) {
	like($doc->[1], qr/A8\.2 Android content-process ABI wiring landed 2026-12-27/,
		"$doc->[0] records the A8.2 ABI wiring");
}

done_testing();
