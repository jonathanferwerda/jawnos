# tests-for: engine/crates/jawn-web-host/src/process.rs engine/crates/jawn-web-host/src/ipc.rs engine/crates/jawn-web-host/src/permissions.rs engine/crates/jawn-web-host/src/lib.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A6 jawn-web slices: URL site keys and view routing, the
#            content-process IPC line channel, the sandbox launch
#            specification, restart backoff and the permission host bridge.
#            The crate tests (run by t/2105) cover behavior; this pins the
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
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: URL site keys and view routing.
like(read_file("$host/src/process.rs"), qr/pub fn from_url\b/,
	'SiteKey builds from page URLs');
like(read_file("$host/src/process.rs"), qr/ProcessError::InvalidUrl/,
	'opaque or malformed URLs are refused');
like(read_file("$host/src/process.rs"), qr/pub fn acquire_url\b/,
	'processes are acquired by page URL');
like(read_file("$host/src/process.rs"), qr/pub fn bind_view\b/,
	'and windows bind to a content process');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/ProcessTable, SandboxProfile, SiteKey/,
	'the process API is re-exported');
like($design, qr/URL site keys and view routing landed 2026-12-24/,
	'the design note records URL site keys');
like($acceptance, qr/URL site keys and view routing landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: IPC line channel.
like(read_file("$host/src/ipc.rs"), qr/pub struct IpcChannel\b/,
	'the IPC line channel is present');
like(read_file("$host/src/ipc.rs"), qr/pub fn accept_handshake\b/,
	'with a host handshake check');
like(read_file("$host/src/ipc.rs"), qr/pub fn hello\b/,
	'and a content-process greeting');
like(read_file("$host/src/ipc.rs"), qr/IpcError::Closed/,
	'EOF becomes a typed error');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub use ipc::\{IpcChannel/,
	'the channel is re-exported');
like($design, qr/content-process IPC line channel landed 2026-12-24/,
	'the design note records the IPC channel');
like($acceptance, qr/content-process IPC line channel landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: sandbox launch spec.
like(read_file("$host/src/process.rs"), qr/pub struct ProcessLaunch\b/,
	'the launch specification is present');
like(read_file("$host/src/process.rs"), qr/pub const CONTENT_PROCESS_FLAG/,
	'with the content-process flag');
like(read_file("$host/src/process.rs"), qr/command\.env_clear\(\)/,
	'and a cleared environment');
like(read_file("$host/src/process.rs"), qr/pub fn spawn\b/,
	'and spawns with piped IPC stdio');
like($design, qr/sandbox launch specification landed 2026-12-24/,
	'the design note records the sandbox launch spec');
like($acceptance, qr/sandbox launch specification landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: restart backoff.
like(read_file("$host/src/process.rs"), qr/pub fn with_backoff\b/,
	'the supervisor configures exponential backoff');
like(read_file("$host/src/process.rs"), qr/pub fn mark_crashed_at\b/,
	'with timestamped crashes');
like(read_file("$host/src/process.rs"), qr/pub fn recover_at\b/,
	'and cooldown-aware recovery');
like(read_file("$host/src/process.rs"), qr/RestartCooldown/,
	'refusing until the cooldown elapses');
like($design, qr/restart backoff landed 2026-12-24/,
	'the design note records restart backoff');
like($acceptance, qr/restart backoff landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: permission host bridge.
like(read_file("$host/src/permissions.rs"), qr/pub const JAWNOS_PERMISSIONS_SHIM_JS/,
	'the permissions shim is defined');
like(read_file("$host/src/permissions.rs"), qr/__jawn_permission_request/,
	'with a permission request host function');
like(read_file("$host/src/permissions.rs"), qr/__jawn_permission_query/,
	'and a query host function');
like(read_file("$host/src/permissions.rs"), qr/pub fn check\b/,
	'with a non-recording check');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn install_permission_host_functions\b/,
	'Page installs the permission bridge');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub permissions: PermissionBroker/,
	'and owns the broker');
like($design, qr/permission host bridge landed 2026-12-24/,
	'the design note records the permission bridge');
like($acceptance, qr/permission host bridge landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
