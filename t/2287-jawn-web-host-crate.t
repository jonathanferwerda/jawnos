# tests-for: engine/crates/jawn-web-host/ engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web/Cargo.toml engine/Cargo.toml engine/Cargo.lock scripts/build_web.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md docs/AGENTS-web.md t/2287-jawn-web-host-crate.t
# covers:    the jawn-web host wiring crate split: the permission prompt queue,
#            Manager route bridge, backend selection/capability reporting and
#            jawnjs runtime adapter move to engine/crates/jawn-web-host,
#            re-exported at the jawn-web crate root, with build_web.pl watching
#            the new crate.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

my $workspace = read_file("$root/engine/Cargo.toml");
my $web = read_file("$root/engine/crates/jawn-web/Cargo.toml");
my $facade_lib = read_file("$root/engine/crates/jawn-web/src/lib.rs");
my $host = read_file("$root/engine/crates/jawn-web-host/Cargo.toml");
my $host_lib = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
my $build_web = read_file("$root/scripts/build_web.pl");
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");
my $agents_web = read_file("$root/docs/AGENTS-web.md");

like($workspace, qr/"crates\/jawn-web-host"/, 'the workspace lists jawn-web-host');
like($web, qr/jawn-web-host\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-host"/,
    'jawn-web depends on its host crate');
like($host, qr/^name\s*=\s*"jawn-web-host"/m, 'the host crate is named');
like($host, qr/jawn-web-core\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-core"/,
    'the host crate depends on jawn-web-core');
like($host, qr/jawn-web-net\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-net"/,
    'and jawn-web-net');
like($host, qr/jawn-web-shims\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-shims"/,
    'and jawn-web-shims');
like($host, qr/jawnjs\s*=\s*\{\s*path\s*=\s*"\.\.\/jawnjs",\s*optional\s*=\s*true\s*\}/,
    'and optional jawnjs behind the feature');
like($web, qr/jawnjs\s*=\s*\[[^\]]*"jawn-web-host\/jawnjs"/s,
    'jawn-web forwards its jawnjs feature to the host crate');
like($facade_lib, qr/pub use jawn_web_host::\*;/, 'jawn-web re-exports the whole host crate');
for my $m (qw(backend permissions route_bridge)) {
    like($host_lib, qr/^pub mod \Q$m\E;$/m, "the host crate declares $m");
    ok(-f "$root/engine/crates/jawn-web-host/src/$m.rs", "$m.rs moved to the host crate");
    ok(!-e "$root/engine/crates/jawn-web/src/$m.rs", "$m.rs left the jawn-web crate");
}
like($host_lib, qr/#\[cfg\(feature = "jawnjs"\)\]\npub mod jawnjs_backend;/,
    'the jawnjs adapter is feature-gated in the host crate');
ok(-f "$root/engine/crates/jawn-web-host/src/jawnjs_backend.rs",
    'jawnjs_backend.rs moved to the host crate');
ok(!-e "$root/engine/crates/jawn-web/src/jawnjs_backend.rs",
    'jawnjs_backend.rs left the jawn-web crate');
like($build_web, qr/engine\/crates\/jawn-web-host/, 'build_web.pl watches the host crate');
like($engine_doc, qr/jawn-web-host/, 'the engine design doc records the host crate');
like($compat_doc, qr/jawn-web-host/, 'the compatibility doc records the host crate');
like($agents_web, qr/jawn-web-host/, 'AGENTS-web records the host crate');

done_testing();
