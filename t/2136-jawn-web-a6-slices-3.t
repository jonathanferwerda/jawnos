# tests-for: engine/crates/jawn-web-host/src/process.rs engine/crates/jawn-web-host/src/content_process.rs engine/crates/jawn-web-host/src/permissions.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web/src/bin/jawn_web.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five more A6 jawn-web slices: content-process argument/sandbox
#            parsing, the stdio content-process binary entry, the spawned
#            child IPC channel, the process host coordinator and the
#            permission prompt pump. The crate tests (run by t/2105) cover
#            behavior; this pins the modules, binary mode, exports and docs.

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

# Slice 1: content-process argument and sandbox parsing.
like(read_file("$host/src/content_process.rs"), qr/pub struct ContentProcessConfig\b/,
	'the content-process config is present');
like(read_file("$host/src/content_process.rs"), qr/pub fn parse_content_process_args\b/,
	'with a launch-argument parser');
like(read_file("$host/src/content_process.rs"), qr/"--no-route-bridge"/,
	'that maps the sandbox flags');
like(read_file("$host/src/content_process.rs"), qr/config\.validate\(\)/,
	'and validates the parsed sandbox');
like($design, qr/content-process argument and sandbox parsing landed 2026-12-24/,
	'the design note records argument/sandbox parsing');
like($acceptance, qr/content-process argument and sandbox parsing landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: stdio binary entry.
like(read_file("$host/src/content_process.rs"), qr/pub struct StdioStream\b/,
	'the stdio stream is present');
like(read_file("$host/src/content_process.rs"), qr/pub fn run_content_process_stdio\b/,
	'with a stdio session runner');
like(read_file("$crate/src/bin/jawn_web.rs"), qr/CONTENT_PROCESS_FLAG/,
	'the host binary handles the content-process flag');
like(read_file("$crate/src/bin/jawn_web.rs"), qr/run_content_process_stdio/,
	'and runs the session over stdio');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/run_content_process_stdio/,
	'the runner is re-exported');
like($design, qr/content-process stdio binary entry landed 2026-12-24/,
	'the design note records the binary entry');
like($acceptance, qr/content-process stdio binary entry landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: spawned child IPC channel.
like(read_file("$host/src/content_process.rs"), qr/pub struct ChildStdio\b/,
	'the child stdio duplex is present');
like(read_file("$host/src/content_process.rs"), qr/pub struct SpawnedContentProcess\b/,
	'with a spawned-process wrapper');
like(read_file("$host/src/content_process.rs"), qr/pub fn spawn\(launch: &ProcessLaunch\)/,
	'spawning from a launch specification');
like(read_file("$host/src/content_process.rs"), qr/pub fn accept_handshake\b/,
	'and host-side handshake/ping plumbing');
like($design, qr/spawned child IPC channel landed 2026-12-24/,
	'the design note records spawned child IPC');
like($acceptance, qr/spawned child IPC channel landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 4: process host coordinator.
like(read_file("$host/src/process.rs"), qr/pub struct ProcessHost\b/,
	'the process host coordinator is present');
like(read_file("$host/src/process.rs"), qr/pub fn open_view\b/,
	'with view open/close');
like(read_file("$host/src/process.rs"), qr/pub fn process_crashed\b/,
	'crash handling');
like(read_file("$host/src/process.rs"), qr/pub fn restart_due\b/,
	'and restart scheduling');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/ProcessHost/,
	'the coordinator is re-exported');
like($design, qr/process host coordinator landed 2026-12-24/,
	'the design note records the coordinator');
like($acceptance, qr/process host coordinator landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 5: permission prompt pump.
like(read_file("$host/src/permissions.rs"), qr/state\.requests\.push\(PermissionRequest/,
	'expired prompts record a denied request');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn expire_permission_prompts\b/,
	'Page expires prompts on the house clock');
like(join('', map { read_file("$host/src/$_") } qw(lib.rs page.rs exports.rs)), qr/pub fn answer_permission_prompt\b/,
	'and answers them on the house clock');
like($design, qr/permission prompt pump landed 2026-12-24/,
	'the design note records the prompt pump');
like($acceptance, qr/permission prompt pump landed 2026-12-24/,
	'and the acceptance plan records it');

done_testing();
