# tests-for: engine/crates/jawn-web/Cargo.toml engine/Cargo.lock engine/crates/jawn-web-host/src/process.rs engine/crates/jawn-web-host/src/content_process.rs engine/crates/jawn-web-host/src/sandbox.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web/src/bin/jawn_web.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A6 jawn-web sandbox-enforcement slices: the sandbox
#            limits/isolation model and launch flags, the content-process
#            argument round-trip and guest enforcement, OS rlimits and
#            no-new-privs at spawn, the guest sandbox audit and the process
#            host launch/spawn handshake. Crate tests (run by t/2105) cover
#            behavior; this pins the modules, binary and docs.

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

# Slice 1: sandbox limits/isolation model and launch flags.
like(read_file("$host/src/process.rs"), qr/pub struct SandboxLimits\b/,
	'the sandbox resource limits are modelled');
like(read_file("$host/src/process.rs"), qr/pub struct SandboxIsolation\b/,
	'with namespace/privilege isolation');
like(read_file("$host/src/process.rs"), qr/"--limit-memory"/,
	'and launch flags for the limits');
like(read_file("$host/src/process.rs"), qr/"--unshare-pid"/,
	'and namespace flags');
like(read_file("$host/src/process.rs"), qr/"--no-new-privs"/,
	'and no-new-privs');
like($design, qr/sandbox limits and isolation model landed 2026-12-24/,
	'the design note records the limits model');
like($acceptance, qr/sandbox limits and isolation model landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: content-process argument round-trip and guest enforcement.
like(read_file("$host/src/content_process.rs"), qr/"--limit-open-files"/,
	'the parser accepts limit flags');
like(read_file("$host/src/content_process.rs"), qr/"--unshare-mount"/,
	'and isolation flags');
like(read_file("$host/src/content_process.rs"), qr/pub fn enforce_sandbox\b/,
	'and the config enforces its sandbox');
like(read_file("$crate/src/bin/jawn_web.rs"), qr/\.enforce_sandbox\(\)/,
	'the binary calls guest enforcement');
like($design, qr/content-process sandbox argument round-trip landed 2026-12-24/,
	'the design note records the round-trip');
like($acceptance, qr/content-process sandbox argument round-trip landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: OS rlimits and no-new-privs at spawn.
like(read_file("$host/src/process.rs"), qr/command\.pre_exec/,
	'spawn applies sandbox rules in the child');
like(read_file("$host/src/process.rs"), qr/libc::setrlimit/,
	'setting OS resource limits');
like(read_file("$host/src/process.rs"), qr/PR_SET_NO_NEW_PRIVS/,
	'and no-new-privs');
like(read_file("$host/src/process.rs"), qr/pub fn enforce_sandbox_in_process\b/,
	'with a guest-side enforcement path');
like(read_file("$crate/Cargo.toml"), qr/^libc = "0\.2"$/m,
	'libc is a Unix dependency');
like($design, qr/OS resource limit and no-new-privs enforcement landed 2026-12-24/,
	'the design note records OS enforcement');
like($acceptance, qr/OS resource limit and no-new-privs enforcement landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: guest sandbox audit.
like(read_file("$host/src/sandbox.rs"), qr/pub struct SandboxAudit\b/,
	'the guest sandbox audit is present');
like(read_file("$host/src/sandbox.rs"), qr/pub fn allow_read\b/,
	'with path/device/network checks');
like(read_file("$host/src/sandbox.rs"), qr/pub struct SandboxViolation\b/,
	'and typed violation records');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/SandboxAudit, SandboxViolation/,
	'the audit API is re-exported');
like($design, qr/guest sandbox audit landed 2026-12-24/,
	'the design note records the audit');
like($acceptance, qr/guest sandbox audit landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: process host launch and spawn.
like(read_file("$host/src/process.rs"), qr/pub fn launch_plan\b/,
	'the host builds a launch plan');
like(read_file("$host/src/process.rs"), qr/pub fn spawn_launch\b/,
	'and spawns with handshake');
like(read_file("$host/src/process.rs"), qr/LaunchFailed/,
	'reporting launch failures');
like(read_file("$host/src/process.rs"), qr/SandboxEnforcement/,
	'and sandbox enforcement failures');
like($design, qr/process host launch and spawn landed 2026-12-24/,
	'the design note records host launch');
like($acceptance, qr/process host launch and spawn landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
