# tests-for: engine/crates/jawn-web-host/src/process.rs engine/crates/jawn-web-host/src/ipc.rs engine/crates/jawn-web-host/src/content_process.rs engine/crates/jawn-web-net/src/update.rs engine/crates/jawn-web-host/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five more A6 jawn-web slices: the content-process session loop,
#            IPC window ownership checks, sandbox path policy, crash
#            stability/reasons and the update cadence/rollback model. The
#            crate tests (run by t/2105) cover behavior; this pins the
#            modules, exports and docs.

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

# Slice 1: content-process session loop.
like(read_file("$host/src/content_process.rs"), qr/pub struct ContentProcessSession\b/,
	'the content-process session is present');
like(read_file("$host/src/content_process.rs"), qr/pub fn run\b/,
	'with a handshake-and-serve entry point');
like(read_file("$host/src/content_process.rs"), qr/pub enum ContentProcessOutcome\b/,
	'and typed stop outcomes');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/ContentProcessOutcome, ContentProcessSession/,
	'the session is re-exported');
like($design, qr/content-process session loop landed 2026-12-24/,
	'the design note records the content-process loop');
like($acceptance, qr/content-process session loop landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: IPC window ownership.
like(read_file("$host/src/ipc.rs"), qr/pub fn window_id\b/,
	'IPC messages report their window');
like(read_file("$host/src/process.rs"), qr/pub fn check_ipc_sender\b/,
	'and the process table checks the sender owns it');
like(read_file("$host/src/process.rs"), qr/WindowOwnership\s*\{/,
	'refusing cross-process window messages');
like(read_file("$host/src/process.rs"), qr/UnroutedWindow\s*\{/,
	'and unrouted windows');
like($design, qr/IPC window ownership check landed 2026-12-24/,
	'the design note records IPC window ownership');
like($acceptance, qr/IPC window ownership check landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: sandbox path policy.
like(read_file("$host/src/process.rs"), qr/pub fn allows_read_path\b/,
	'sandbox profiles check read paths');
like(read_file("$host/src/process.rs"), qr/pub fn allows_write_path\b/,
	'and write paths');
like(read_file("$host/src/process.rs"), qr/pub fn validate\b/,
	'and validate their roots and name');
like(read_file("$host/src/process.rs"), qr/MAX_SANDBOX_ROOTS/,
	'with root and device caps');
like($design, qr/sandbox path policy landed 2026-12-24/,
	'the design note records the sandbox path policy');
like($acceptance, qr/sandbox path policy landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: crash stability and reasons.
like(read_file("$host/src/process.rs"), qr/pub fn mark_crashed_at_with_reason\b/,
	'crashes record a reason');
like(read_file("$host/src/process.rs"), qr/pub fn observe_running_at\b/,
	'and stable uptime resets the crash budget');
like(read_file("$host/src/process.rs"), qr/pub fn with_stability\b/,
	'with a configurable stability window');
like(read_file("$host/src/process.rs"), qr/pub fn last_crash_reason\b/,
	'and a reason getter');
like($design, qr/crash stability and reasons landed 2026-12-24/,
	'the design note records crash stability');
like($acceptance, qr/crash stability and reasons landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: update cadence and rollback.
like(read_file("$netdir/src/update.rs"), qr/pub struct EngineVersion\b/,
	'engine versions parse numerically');
like(read_file("$netdir/src/update.rs"), qr/pub struct UpdatePolicy\b/,
	'update policies carry channel cadence');
like(read_file("$netdir/src/update.rs"), qr/pub struct UpdateCadence\b/,
	'and the cadence state machine is present');
like(read_file("$netdir/src/update.rs"), qr/pub fn record_startup_crash\b/,
	'with rollback after repeated startup crashes');
like(read_file("$netdir/src/update.rs"), qr/quarantined/,
	'and a quarantined bad build');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/UpdateCadence, UpdateChannel, UpdateError, UpdatePolicy/,
	'the update API is re-exported');
like($design, qr/update cadence and rollback landed 2026-12-24/,
	'the design note records update cadence');
like($acceptance, qr/update cadence and rollback landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
