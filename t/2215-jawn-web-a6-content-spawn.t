# tests-for: engine/crates/jawn-web-host/src/process.rs engine/crates/jawn-web-host/src/content_process.rs engine/crates/jawn-web-host/src/ipc.rs engine/crates/jawn-web/src/bin/jawn_web.rs engine/crates/jawn-web/tests/a6_content_spawn.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A6.1 headless content-process spawn/IPC lifecycle. The host
#            ProcessHost/ProcessLaunch -> SpawnedContentProcess path spawns the
#            real `jawn-web --content-process --ipc-stdio` binary, completes the
#            hello/ready handshake, answers ping with pong, accepts clean
#            shutdown and records child crash/EOF with relaunch. The Rust
#            integration target engine/crates/jawn-web/tests/a6_content_spawn.rs
#            drives the real child with a permissive non-namespaced test profile
#            so it runs in the unprivileged gate; this pin records the source
#            contract, the integration test and the tracker docs. Crate
#            behavior runs under the a6_content_spawn cargo target and t/2105.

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
my $process = read_file("$host/src/process.rs");
my $content_process = read_file("$host/src/content_process.rs");
my $host_bin = read_file("$crate/src/bin/jawn_web.rs");
my $spawn_test = "$crate/tests/a6_content_spawn.rs";

ok(-f $spawn_test, 'the a6 content-process spawn integration test file exists');
my $test_src = (-f $spawn_test) ? read_file($spawn_test) : q{};

# Host-side spawn + launch + handshake entry points (process.rs).
like($process, qr/pub fn launch_plan\b/, 'ProcessHost builds a content-process launch plan');
like($process, qr/ProcessLaunch::for_content_process\b/, 'the launch is a content-process launch');
like($process, qr/pub fn spawn_launch\b/, 'ProcessHost spawns a content process from a launch');
like($process, qr/SpawnedContentProcess::spawn\b/, 'spawn_launch calls SpawnedContentProcess::spawn');
like($process, qr/\.accept_handshake\(/, 'the host completes the content-process handshake');
like($process, qr/pub fn ingest_message\b/, 'the host ingests content-process IPC messages');
like($process, qr/pub fn check_child\b/, 'the host polls child health and exit');
like($process, qr/pub fn relaunch_crashed\b/, 'a crashed content process can be relaunched');

# IPC lifecycle outcomes the host must handle (qualified in process.rs match).
like($process, qr/IpcMessage::Ping\b/, 'ping is handled on the host');
like($process, qr/IpcMessage::Pong\b/, 'the host replies pong');
like($process, qr/IpcMessage::Shutdown\b/, 'clean shutdown is handled on the host');
like($process, qr/IpcMessage::Crash\b/, 'a child crash notice is handled on the host');

# The spawned-child handle and the isolated host binary entry are public.
like($content_process, qr/SpawnedContentProcess\b/, 'the spawned content-process handle is defined');
like($host_bin, qr/fn run_isolated_host\b/, 'the jawn-web binary routes to the isolated content-process host');

# The real-binary integration test drives the child over stdio IPC.
like($test_src, qr/CARGO_BIN_EXE_jawn/, 'the integration test spawns the real jawn-web binary (CARGO_BIN_EXE_jawn_web)');
like($test_src, qr/content-process/, 'the child is started in content-process mode');
like($test_src, qr/ipc-stdio/, 'IPC runs over stdio lines');

# Tracker docs record the live content-process host/spawn wiring.
like($design, qr/live host content-process wiring landed 2026-12-26/, 'the design doc records live host content-process wiring');
like($acceptance, qr/live host content-process wiring landed 2026-12-26/, 'the acceptance doc records live host content-process wiring');

done_testing();
