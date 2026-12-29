# tests-for: engine/crates/jawn-web-host/src/process.rs engine/crates/jawn-web-host/src/content_process.rs engine/crates/jawn-web-host/src/sandbox.rs engine/crates/jawn-web-net/src/update.rs engine/crates/jawn-web-host/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A6 jawn-web slices: cross-site navigation process switch,
#            content-process surface/input frame replies, child health polling
#            and exit crashes, the sandbox audit host bridge and update
#            manifest staging with digest checks. Crate tests (run by t/2105)
#            cover behavior; this pins the source, exports and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $host = "$root/engine/crates/jawn-web-host";
my $netdir = "$root/engine/crates/jawn-web-net";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $lib = join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs));

# Slice 1: cross-site navigation and process switch.
my $process = read_file("$host/src/process.rs");
like($process, qr/pub fn navigate_view\b/, 'the process routes can navigate a view');
like($process, qr/pub struct ViewNavigation\b/, 'reporting the navigation outcome');
like($process, qr/released: Option<ProcessId>/, 'and the released orphan process');
like($lib, qr/ViewNavigation,/, 'the navigation type is exported');
like($design, qr/cross-site navigation and process switch landed 2026-12-24/, 'the design note records navigation');
like($acceptance, qr/cross-site navigation and process switch landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 2: content-process surface and input frames.
my $content = read_file("$host/src/content_process.rs");
like($content, qr/pub struct SurfaceInfo\b/, 'host surface configurations are recorded');
like($content, qr/pub fn frame_sequence\b/, 'with per-window frame numbering');
like($content, qr/Some\(self\.next_frame\(window_id\)\)/, 'and input/action replies emit frames');
like($lib, qr/SurfaceInfo,/, 'the surface record is exported');
like($design, qr/content-process surface and input frames landed 2026-12-24/, 'the design note records the surface/input frames');
like($acceptance, qr/content-process surface and input frames landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 3: child health polling and exit crashes.
like($process, qr/pub enum ChildHealth\b/, 'child health polling has a typed outcome');
like($process, qr/pub fn check_child\b/, 'the host can poll a spawned child');
like($process, qr/WaitFailed/, 'and wait failures carry a typed error');
like($lib, qr/ChildHealth,/, 'the health outcome is exported');
like($design, qr/child health polling and exit crashes landed 2026-12-24/, 'the design note records child health polling');
like($acceptance, qr/child health polling and exit crashes landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 4: sandbox audit host bridge.
my $sandbox = read_file("$host/src/sandbox.rs");
like($sandbox, qr/pub struct SandboxBridge\b/, 'the sandbox bridge is present');
like($sandbox, qr/JAWNOS_SANDBOX_SHIM_JS/, 'with a page shim');
like($sandbox, qr/__jawn_sandbox_read/, 'and host functions');
like($lib, qr/pub fn install_sandbox_host_functions\b/, 'the page installs the sandbox bridge');
like($lib, qr/pub fn sandbox_violations\b/, 'and drains its violations');
like($design, qr/sandbox audit host bridge landed 2026-12-24/, 'the design note records the sandbox bridge');
like($acceptance, qr/sandbox audit host bridge landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 5: update manifest staging and digest checks.
my $update = read_file("$netdir/src/update.rs");
like($update, qr/pub struct UpdateManifest\b/, 'the update manifest is modelled');
like($update, qr/pub fn verify_artifact\b/, 'with artifact digest checks');
like($update, qr/pub fn record_manifest\b/, 'and manifest staging on the cadence');
like($update, qr/pub fn take_staged_manifest\b/, 'with staged artifact access');
like($lib, qr/UpdateManifest,/, 'the manifest type is exported');
like($design, qr/update manifest staging and digest checks landed 2026-12-24/, 'the design note records manifest staging');
like($acceptance, qr/update manifest staging and digest checks landed 2026-12-24/, 'and the acceptance plan records it');

done_testing();
