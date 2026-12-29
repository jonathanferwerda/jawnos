# tests-for: engine/crates/jawn-web/src/lib.rs engine/crates/jawn-web/Cargo.toml engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-host/src/page.rs engine/crates/jawn-web-host/src/exports.rs engine/crates/jawn-web-host/Cargo.toml docs/AGENTS-web.md docs/compositor-backed-engine.md t/2288-jawn-web-facade.t
# covers:    the jawn-web Page-spine cutover: jawn-web is now a thin facade
#            re-exporting jawn_web_host::* and keeping the host binaries,
#            examples and integration tests; jawn-web-host owns the live Page
#            (page.rs) with its export surface in exports.rs, and both
#            crates' features forward across the facade.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

my $web = read_file("$root/engine/crates/jawn-web/Cargo.toml");
my $web_lib = read_file("$root/engine/crates/jawn-web/src/lib.rs");
my $host = read_file("$root/engine/crates/jawn-web-host/Cargo.toml");
my $host_lib = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
my $page = read_file("$root/engine/crates/jawn-web-host/src/page.rs");
my $exports = read_file("$root/engine/crates/jawn-web-host/src/exports.rs");
my $agents_web = read_file("$root/docs/AGENTS-web.md");
my $design = read_file("$root/docs/compositor-backed-engine.md");

like($web, qr/jawn-web-host\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-web-host"/,
    'the facade crate depends on jawn-web-host');
like($web_lib, qr/^pub use jawn_web_host::\*;$/m,
    'the facade re-exports the whole host crate');
like($web_lib, qr/JawnOS's own web engine/,
    'the facade carries the engine crate documentation');
ok(!-e "$root/engine/crates/jawn-web/src/dom_bindings.rs",
    'the Page-bound modules left the facade crate');
ok(!-e "$root/engine/crates/jawn-web/src/process.rs",
    'including the process layer');
like($host_lib, qr/^mod page;$/m, 'the host crate declares the Page module');
like($host_lib, qr/^mod exports;$/m, 'and the export module');
like($host_lib, qr/pub use page::\{[^}]*\bPage\b/s,
    'the host crate re-exports Page from the Page module');
like($exports, qr/#\[cfg\(feature = "jawnjs"\)\]\npub use crate::jawnjs_backend::JawnJsRuntime;/,
    'the host export module keeps the feature-gated jawnjs runtime');
for my $needle ('pub struct Page', 'pub fn render_html', 'pub const ASYNC_POLL_MS',
    'pub struct SceneCache', 'pub struct ProfileBundleCounts', 'pub const DATE_COMPAT_JS') {
    like($page, qr/\Q$needle\E/, "page.rs defines $needle");
}
like($host, qr/^wayland = \["jawn-ui\/wayland"\]$/m,
    'the host crate carries the wayland feature');
like($host, qr/^native-tls = \["dep:native-tls", "jawn-web-net\/native-tls"\]$/m,
    'the host crate carries the native-tls feature');
like($web, qr/^wayland = \["jawn-ui\/wayland", "jawn-web-host\/wayland"\]$/m,
    'the facade forwards wayland to the host crate');
like($web, qr/^native-tls = \["jawn-web-host\/native-tls"\]$/m,
    'the facade forwards native-tls to the host crate');
like($web, qr/^jawnjs = \["dep:jawnjs", "jawn-web-host\/jawnjs"\]$/m,
    'the facade forwards jawnjs to the host crate');
like($agents_web, qr/jawn-web` is the public facade crate/,
    'AGENTS-web records that jawn-web is the facade');
like($design, qr/Slice 5d \(`jawn-web-host` Page spine/,
    'the design note records the Page-spine cutover');

done_testing();
