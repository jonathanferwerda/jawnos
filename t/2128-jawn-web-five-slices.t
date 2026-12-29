# tests-for: engine/crates/jawn-web-core/src/pins.rs engine/crates/jawn-web-net/src/storage.rs engine/crates/jawn-web-net/src/net.rs engine/crates/jawn-web-net/src/websocket.rs engine/crates/jawn-web-dom/src/canvas.rs engine/crates/jawn-web-host/src/modules.rs engine/crates/jawn-web-net/src/trust.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-core/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five jawn-web slices built from the B baseline: SameSite and
#            third-party cookie policy, fetch Headers/request headers, Canvas
#            2D affine transforms, literal dynamic import() and certificate
#            pins. The crate's own cargo tests (run by t/2105) exercise the
#            behavior; this pins the modules, host surfaces and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $netdir = "$root/engine/crates/jawn-web-net";
my $core = "$root/engine/crates/jawn-web-core";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: SameSite and third-party cookie policy.
like(read_file("$netdir/src/storage.rs"), qr/pub block_third_party: bool/,
	'the cookie policy carries a third-party block switch');
like(read_file("$netdir/src/storage.rs"), qr/pub fn cookies_for_request\b/,
	'and matches cookies for a request context');
like(read_file("$netdir/src/storage.rs"), qr/pub fn header_for_request\b/,
	'with a SameSite-aware header helper');
like(read_file("$netdir/src/storage.rs"), qr/pub fn is_same_site\b/,
	'and a schemeful same-site check');
like(read_file("$netdir/src/net.rs"), qr/cookies\.header_for_request\(/,
	'fetch applies the request-context cookie rules');
like(read_file("$netdir/src/websocket.rs"), qr/header_for_request\(&url, page_url/,
	'and WebSocket handshakes apply them too');
like($design, qr/A5 SameSite and third-party cookie policy landed 2026-12-24/,
	'the design note records SameSite/third-party cookies');
like($acceptance, qr/A5 SameSite and third-party cookie policy landed 2026-12-24/,
	'and the acceptance plan records them');

# Slice 2: fetch Headers and request headers.
like(read_file("$netdir/src/net.rs"), qr/globalThis\.Headers = Headers/,
	'the fetch shim installs a Headers constructor');
like(read_file("$netdir/src/net.rs"), qr/pub fn queue_request_header\b/,
	'request headers are validated and queued at the boundary');
like(read_file("$netdir/src/net.rs"), qr/pub fn is_forbidden_request_header\b/,
	'with forbidden request header names refused');
like(read_file("$netdir/src/net.rs"), qr/__jawn_fetch_header_lines/,
	'and the response header lines host function');
like($design, qr/fetch `Headers` and request headers landed 2026-12-24/,
	'the design note records fetch Headers/request headers');
like($acceptance, qr/fetch `Headers` and request headers landed 2026-12-24/,
	'and the acceptance plan records them');

# Slice 3: Canvas 2D affine transforms.
like(read_file("$domdir/src/canvas.rs"), qr/struct Affine\b/,
	'Canvas 2D carries an affine transform');
like(read_file("$domdir/src/canvas.rs"), qr/pub fn translate\b/,
	'with translate/scale/rotate/transform methods');
like(read_file("$domdir/src/canvas.rs"), qr/pub fn set_transform\b/,
	'and setTransform/resetTransform');
like(read_file("$domdir/src/canvas.rs"), qr/__jawn_canvas_set_transform/,
	'exposed through the canvas host functions');
like(read_file("$domdir/src/canvas.rs"), qr/translate: function/,
	'and the jawnosCanvas shim');
like($design, qr/Canvas 2D affine transforms landed 2026-12-24/,
	'the design note records canvas transforms');
like($acceptance, qr/Canvas 2D affine transforms landed 2026-12-24/,
	'and the acceptance plan records them');

# Slice 4: literal dynamic import().
like(read_file("$host/src/modules.rs"), qr/fn lower_dynamic_imports\b/,
	'modules lowers dynamic import calls');
like(read_file("$host/src/modules.rs"), qr/__jawn_import\(/,
	'to the preloaded promise helper');
like(read_file("$host/src/modules.rs"), qr/__JAWN_DEPS__/,
	'with a specifier-to-resolved-URL map in the module prelude');
like(read_file("$host/src/modules.rs"), qr/Promise\.reject\(new Error\(/,
	'and runtime specifiers reject instead of escaping');
like($design, qr/dynamic `import\(\)` landed 2026-12-24/,
	'the design note records dynamic import');
like($acceptance, qr/dynamic `import\(\)` landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: certificate pins.
like(read_file("$core/src/pins.rs"), qr/pub fn sha256\b/,
	'the pin module has a dependency-free SHA-256');
like(read_file("$core/src/pins.rs"), qr/pub struct CertificatePin\b/,
	'with a certificate/SPKI pin type');
like(read_file("$core/src/pins.rs"), qr/pub struct CertificatePins\b/,
	'and a host pin set with wildcards and a pin file loader');
like(read_file("$netdir/src/trust.rs"), qr/pub fn verify_certificate\b/,
	'the trust policy verifies certificates against pins');
like(read_file("$netdir/src/net.rs"), qr/pub fn with_pins\b/,
	'and the native-tls transport accepts a pin set');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub use pins::\{/,
	'the pin types are re-exported by the crate');
like($design, qr/certificate pins landed 2026-12-24/,
	'the design note records certificate pins');
like($acceptance, qr/certificate pins landed 2026-12-24/,
	'and the acceptance plan records them');

done_testing();
