# tests-for: engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web-core/src/lib.rs engine/crates/jawn-web-dom/src/events.rs engine/crates/jawn-web-net/src/csp.rs engine/crates/jawn-web-host/src/scripts.rs engine/crates/jawn-web-host/src/ipc.rs engine/crates/jawn-web-host/src/permissions.rs engine/crates/jawn-web-shims/src/timers.rs engine/crates/jawn-web-core/src/pins.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five more jawn-web slices: the Rust<->JS event field bridge,
#            CSP script nonces and SHA-256 hashes, content-process IPC line
#            framing, the permission prompt queue and the house clock/Date
#            shim. The crate tests (run by t/2105) cover behavior; this pins
#            the modules, exports and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $netdir = "$root/engine/crates/jawn-web-net";
my $shims = "$root/engine/crates/jawn-web-shims";
my $host = "$root/engine/crates/jawn-web-host";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: DOM event fields cross the JS bridge.
like(read_file("$host/src/dom_bindings.rs"), qr/this\.shiftKey = !!init\.shiftKey/,
	'the Event shim carries keyboard modifier fields');
like(read_file("$host/src/dom_bindings.rs"), qr/this\.pointerId = /,
	'and pointer fields');
like(read_file("$host/src/dom_bindings.rs"), qr/this\.relatedTarget = /,
	'and focus/submitter fields');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/optional_number\(event\.pointer_id\)/,
	'dispatch_event_to_js forwards the pointer fields');
like(read_file("$host/src/dom_bindings.rs"), qr/with_modifiers\(crate::events::Modifiers/,
	'and the native dispatch parses modifiers back');
like($design, qr/DOM event fields cross the JS bridge landed 2026-12-24/,
	'the design note records the event field bridge');
like($acceptance, qr/DOM event fields cross the JS bridge landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: CSP nonces and hashes.
like(read_file("$netdir/src/csp.rs"), qr/pub fn allows_inline_script_with\b/,
	'CSP answers per-script inline policy');
like(read_file("$netdir/src/csp.rs"), qr/'sha256-/,
	'with nonce and SHA-256 hash sources');
like(read_file("$host/src/scripts.rs"), qr/pub nonce: Option<String>/,
	'script specs carry the element nonce');
like(read_file("$host/src/scripts.rs"), qr/allows_inline_script_with\(spec\.nonce/,
	'inline scripts are checked against CSP');
like(read_file("$host/src/scripts.rs"), qr/script source is refused by Content Security Policy/,
	'and external scripts honour script-src');
like($design, qr/CSP script nonces and SHA-256 hashes landed 2026-12-24/,
	'the design note records CSP nonces/hashes');
like($acceptance, qr/CSP script nonces and SHA-256 hashes landed 2026-12-24/,
	'and the acceptance plan records them');

# Slice 3: content-process IPC framing.
like(read_file("$host/src/ipc.rs"), qr/pub enum IpcMessage\b/,
	'the IPC line message enum is present');
like(read_file("$host/src/ipc.rs"), qr/pub const MAX_IPC_LINE_BYTES/,
	'with a bounded line size');
like(read_file("$host/src/ipc.rs"), qr/pub fn from_line\b/,
	'and strict line decoding');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub use ipc::\{/,
	'the IPC types are re-exported');
like($design, qr/content-process IPC line framing landed 2026-12-24/,
	'the design note records IPC framing');
like($acceptance, qr/content-process IPC line framing landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: permission prompt queue.
like(read_file("$host/src/permissions.rs"), qr/pub struct PermissionPrompt\b/,
	'the permission prompt record is present');
like(read_file("$host/src/permissions.rs"), qr/pub fn request_with_prompt\b/,
	'with a request path that queues prompts');
like(read_file("$host/src/permissions.rs"), qr/pub fn answer_prompt\b/,
	'answers that store decisions');
like(read_file("$host/src/permissions.rs"), qr/pub fn expire_prompts\b/,
	'and timeout expiry');
like($design, qr/permission prompt queue landed 2026-12-24/,
	'the design note records permission prompts');
like($acceptance, qr/permission prompt queue landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: house clock and Date shim.
like(read_file("$shims/src/timers.rs"), qr/pub struct HouseClock\b/,
	'the house clock is present');
like(read_file("$shims/src/timers.rs"), qr/globalThis\.Date = HouseDate/,
	'and the Date shim installs the house clock');
like(read_file("$shims/src/timers.rs"), qr/__jawn_clock_now/,
	'over the clock host function');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn set_clock_fixed_ms\b/,
	'Page offers host-controlled clock fixes');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn advance_clock_ms\b/,
	'and advances');
like($design, qr/house clock and Date shim landed 2026-12-24/,
	'the design note records the house clock');
like($acceptance, qr/house clock and Date shim landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
