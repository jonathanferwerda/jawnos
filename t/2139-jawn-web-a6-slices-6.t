# tests-for: engine/crates/jawn-web-host/src/process.rs engine/crates/jawn-web-host/src/ipc.rs engine/crates/jawn-web-host/src/content_process.rs engine/crates/jawn-web-host/src/permissions.rs engine/crates/jawn-web-net/src/update.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A6 jawn-web slices: crash relaunch after cooldown,
#            isolated-origin process isolation, content-process navigation
#            and document rendering, permission decision persistence and
#            update cadence state persistence. Crate tests (run by t/2105)
#            cover behavior; this pins the source and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $netdir = "$root/engine/crates/jawn-web-net";
my $host = "$root/engine/crates/jawn-web-host";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: crash relaunch.
my $process = read_file("$host/src/process.rs");
like($process, qr/pub fn relaunch_crashed\b/, 'the host relaunches a crashed process');
like($process, qr/restart_due\(id, now_ms\)/, 'honouring the restart cooldown');
like($process, qr/ProcessError::RestartLimitReached/, 'and the restart budget');
like($design, qr/crash relaunch landed 2026-12-24/, 'the design note records crash relaunch');
like($acceptance, qr/crash relaunch landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 2: isolated-origin process isolation.
like($process, qr/pub isolated_origins: Vec<String>/, 'policies list isolated origins');
like($process, qr/pub fn isolate_origin\b/, 'with a deduping helper');
like($process, qr/policy\.is_isolated_origin\(&site\.origin\)/, 'that forces a dedicated process key');
like($design, qr/isolated-origin process isolation landed 2026-12-24/, 'the design note records isolated origins');
like($acceptance, qr/isolated-origin process isolation landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 3: content-process navigation and rendering.
my $ipc = read_file("$host/src/ipc.rs");
my $content = read_file("$host/src/content_process.rs");
like($ipc, qr/Navigate \{\s*window_id: u64,\s*url: String,\s*html: String,/, 'the IPC carries a navigate message');
like($ipc, qr/"navigate" => Ok\(IpcMessage::Navigate/, 'and decodes it');
like($content, qr/pub fn document_url\b/, 'the session records the document URL');
like($content, qr/pub fn document_metrics\b/, 'and the rendered document metrics');
like($content, qr/let (?:mut )?page = Page::parse\(html\);/, 'parsing the navigated document');
like($design, qr/content-process navigation and rendering landed 2026-12-24/, 'the design note records navigation rendering');
like($acceptance, qr/content-process navigation and rendering landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 4: permission decision persistence.
my $permissions = read_file("$host/src/permissions.rs");
like($permissions, qr/pub fn export_decisions\b/, 'permission decisions export as lines');
like($permissions, qr/pub fn import_decisions\b/, 'and import atomically');
like($permissions, qr/InvalidStoredDecision/, 'with a typed refusal for bad lines');
like($design, qr/permission decision persistence landed 2026-12-24/, 'the design note records decision persistence');
like($acceptance, qr/permission decision persistence landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 5: update cadence state persistence.
my $update = read_file("$netdir/src/update.rs");
like($update, qr/pub fn to_record\b/, 'update cadence state serialises to a record');
like($update, qr/pub fn from_record\b/, 'and restores from one');
like($update, qr/InvalidState/, 'refusing bad state records');
like($design, qr/update state persistence landed 2026-12-24/, 'the design note records update state persistence');
like($acceptance, qr/update state persistence landed 2026-12-24/, 'and the acceptance plan records it');

done_testing();
