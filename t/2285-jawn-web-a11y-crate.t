# tests-for: engine/crates/jawn-web-a11y/ engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web/Cargo.toml engine/Cargo.toml engine/Cargo.lock scripts/build_web.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md docs/AGENTS-web.md t/2285-jawn-web-a11y-crate.t
# covers:    the jawn-web accessibility crate split: the accessibility tree
#            and the live AT-SPI bridge move to engine/crates/jawn-web-a11y,
#            re-exported at the jawn-web crate root, with build_web.pl watching
#            the new crate.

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
my $a11y = read_file("$root/engine/crates/jawn-web-a11y/Cargo.toml");
my $a11y_lib = read_file("$root/engine/crates/jawn-web-a11y/src/lib.rs");
my $build_web = read_file("$root/scripts/build_web.pl");
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");
my $agents_web = read_file("$root/docs/AGENTS-web.md");

like($workspace, qr/"crates\/jawn-web-a11y"/, 'the workspace lists jawn-web-a11y');
like(read_file("$host/Cargo.toml"), qr/jawn-web-a11y\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-a11y"/,
    'the host crate depends on its accessibility crate');
like($a11y, qr/^name\s*=\s*"jawn-web-a11y"/m, 'the accessibility crate is named');
like($a11y, qr/jawn-web-dom\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-dom"/,
    'the accessibility crate depends on jawn-web-dom');
for my $m (qw(accessibility atspi_bridge)) {
    like($a11y_lib, qr/^pub mod \Q$m\E;$/m, "the accessibility crate declares $m");
    like($web_lib, qr/jawn_web_a11y::\{[^}]*\b\Q$m\E\b/s, "jawn-web re-exports $m from the accessibility crate");
    ok(-f "$root/engine/crates/jawn-web-a11y/src/$m.rs", "$m.rs moved to the accessibility crate");
    ok(!-e "$root/engine/crates/jawn-web/src/$m.rs", "$m.rs left the jawn-web crate");
}
like($build_web, qr/engine\/crates\/jawn-web-a11y/, 'build_web.pl watches the accessibility crate');
like($engine_doc, qr/jawn-web-a11y/, 'the engine design doc records the accessibility crate');
like($compat_doc, qr/jawn-web-a11y/, 'the compatibility doc records the accessibility crate');
like($agents_web, qr/jawn-web-a11y/, 'AGENTS-web records the accessibility crate');

done_testing();
