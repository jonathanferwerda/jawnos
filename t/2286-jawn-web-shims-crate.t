# tests-for: engine/crates/jawn-web-shims/ engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-host/src/page_timers.rs engine/crates/jawn-web/Cargo.toml engine/Cargo.toml engine/Cargo.lock scripts/build_web.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md docs/AGENTS-web.md t/2286-jawn-web-shims-crate.t
# covers:    the jawn-web shims crate split: the timer/animation-frame queue
#            with the house clock and the WebGL core shim move to
#            engine/crates/jawn-web-shims, re-exported at the jawn-web crate
#            root, with the Page timer methods kept in page_timers.rs and
#            build_web.pl watching the new crate.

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
my $shims = read_file("$root/engine/crates/jawn-web-shims/Cargo.toml");
my $shims_lib = read_file("$root/engine/crates/jawn-web-shims/src/lib.rs");
my $page_timers = read_file("$root/engine/crates/jawn-web-host/src/page_timers.rs");
my $build_web = read_file("$root/scripts/build_web.pl");
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");
my $agents_web = read_file("$root/docs/AGENTS-web.md");

like($workspace, qr/"crates\/jawn-web-shims"/, 'the workspace lists jawn-web-shims');
like(read_file("$host/Cargo.toml"), qr/jawn-web-shims\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-shims"/,
    'the host crate depends on its shims crate');
like($shims, qr/^name\s*=\s*"jawn-web-shims"/m, 'the shims crate is named');
like($shims, qr/jawn-web-core\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-core"/,
    'the shims crate depends on jawn-web-core');
like($shims, qr/jawn-web-dom\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-dom"/,
    'the shims crate depends on jawn-web-dom');
for my $m (qw(timers webgl)) {
    like($shims_lib, qr/^pub mod \Q$m\E;$/m, "the shims crate declares $m");
    like($web_lib, qr/jawn_web_shims::\{[^}]*\b\Q$m\E\b/s, "jawn-web re-exports $m from the shims crate");
    ok(-f "$root/engine/crates/jawn-web-shims/src/$m.rs", "$m.rs moved to the shims crate");
    ok(!-e "$root/engine/crates/jawn-web/src/$m.rs", "$m.rs left the jawn-web crate");
}
like($page_timers, qr/^impl Page \{/m, 'the Page timer methods stay on the page crate');
like($build_web, qr/engine\/crates\/jawn-web-shims/, 'build_web.pl watches the shims crate');
like($engine_doc, qr/jawn-web-shims/, 'the engine design doc records the shims crate');
like($compat_doc, qr/jawn-web-shims/, 'the compatibility doc records the shims crate');
like($agents_web, qr/jawn-web-shims/, 'AGENTS-web records the shims crate');

done_testing();
