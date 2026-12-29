# tests-for: engine/crates/jawn-web-leaf/ engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-host/src/leaf_page_tests.rs engine/crates/jawn-web/Cargo.toml engine/Cargo.toml engine/Cargo.lock scripts/build_web.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md docs/AGENTS-web.md
# covers:    the jawn-web leaf crate split: WebAudio, media, WebRTC, clipboard
#            and IndexedDB move to engine/crates/jawn-web-leaf, re-exported at
#            the jawn-web crate root, with the Page-wiring tests kept in
#            leaf_page_tests.rs and build_web.pl watching the new crate.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

my $host = "$root/engine/crates/jawn-web-host";
my $workspace = read_file("$root/engine/Cargo.toml");
my $web = read_file("$root/engine/crates/jawn-web/Cargo.toml");
my $web_lib = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
my $leaf = read_file("$root/engine/crates/jawn-web-leaf/Cargo.toml");
my $leaf_lib = read_file("$root/engine/crates/jawn-web-leaf/src/lib.rs");
my $page_tests = read_file("$root/engine/crates/jawn-web-host/src/leaf_page_tests.rs");
my $build_web = read_file("$root/scripts/build_web.pl");
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");
my $agents_web = read_file("$root/docs/AGENTS-web.md");

like($workspace, qr/"crates\/jawn-web-leaf"/, 'the workspace lists jawn-web-leaf');
like(read_file("$host/Cargo.toml"), qr/jawn-web-leaf\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-leaf"/,
    'the host crate depends on its leaf crate');
like($leaf, qr/^name\s*=\s*"jawn-web-leaf"/m, 'the leaf crate is named');
like($leaf, qr/jawn-web-core\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-core"/,
    'the leaf crate depends on jawn-web-core');
for my $m (qw(audio clipboard indexeddb media rtc)) {
    like($leaf_lib, qr/^pub mod \Q$m\E;$/m, "the leaf crate declares $m");
    like($web_lib, qr/jawn_web_leaf::\{[^}]*\b\Q$m\E\b/s, "jawn-web re-exports $m from the leaf crate");
    ok(-f "$root/engine/crates/jawn-web-leaf/src/$m.rs", "$m.rs moved to the leaf crate");
    ok(!-e "$root/engine/crates/jawn-web/src/$m.rs", "$m.rs left the jawn-web crate");
}
like($leaf_lib, qr/pub use jawn_web_core::\{hardening, pins, runtime\}/,
    'the leaf crate re-exports the core modules its modules name');
like($web_lib, qr/^#\[cfg\(test\)\]\nmod leaf_page_tests;/m,
    'jawn-web includes the Page-wiring test module');
like($page_tests, qr/fn page_web_audio_wiring_exposes_the_context/,
    'the Page wiring tests include WebAudio');
like($page_tests, qr/fn page_media_wiring_exposes_the_hub/,
    'and media');
like($page_tests, qr/fn page_rtc_wiring_exposes_the_hub/,
    'and WebRTC');
like($page_tests, qr/fn page_clipboard_wiring_exposes_the_clipboard/,
    'and clipboard');
like($page_tests, qr/fn page_indexeddb_round_trips_through_the_page_api/,
    'and IndexedDB');
like($build_web, qr/engine\/crates\/jawn-web-leaf/, 'build_web.pl watches the leaf crate');
like($engine_doc, qr/jawn-web-leaf/, 'the engine design doc records the leaf crate');
like($compat_doc, qr/jawn-web-leaf/, 'the compatibility doc records the leaf crate');
like($agents_web, qr/jawn-web-leaf/, 'AGENTS-web records the leaf crate');

done_testing();
