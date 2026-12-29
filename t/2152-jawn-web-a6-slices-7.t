# tests-for: engine/crates/jawn-web-host/src/process.rs engine/crates/jawn-web-host/src/content_process.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A6 jawn-web slices: host IPC intake, crash reports and due
#            restarts, trusted-origin sandbox profiles, idle process reaping,
#            and content-process document text with a cross-site site guard.
#            Crate tests (run by t/2105) cover behavior; this pins the
#            source, exports and docs.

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
my $content = read_file("$host/src/content_process.rs");

# Slice 1: host IPC intake.
like($process, qr/pub fn ingest_message\b/, 'the host ingests content-process messages');
like($process, qr/pub enum HostMessageOutcome\b/, 'with a typed outcome');
like($process, qr/CrashSenderMismatch/, 'and rejects mismatched crash senders');
like($design, qr/host IPC intake landed 2026-12-24/, 'the design note records host IPC intake');
like($acceptance, qr/host IPC intake landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 2: crash reports and due restarts.
like($process, qr/pub struct ProcessCrashReport\b/, 'process health reports are modelled');
like($process, qr/pub fn crash_reports\b/, 'the host lists crash reports');
like($process, qr/pub fn due_restarts\b/, 'and crashed processes due to restart');
like($design, qr/crash reports and due restarts landed 2026-12-24/, 'the design note records crash reports');
like($acceptance, qr/crash reports and due restarts landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 3: trusted-origin sandbox profiles.
like($process, qr/pub trusted_origins: Vec<String>/, 'policies list trusted origins');
like($process, qr/pub fn trust_origin\b/, 'with a deduping helper');
like($process, qr/pub fn sandbox_for_origin\b/, 'and a per-origin sandbox profile');
like($process, qr/policy\.is_trusted_origin\(&site\.origin\)/, 'trusted origins get a dedicated process key');
like($design, qr/trusted-origin sandbox profiles landed 2026-12-24/, 'the design note records trusted origins');
like($acceptance, qr/trusted-origin sandbox profiles landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 4: idle process reaping.
like($process, qr/pub fn close_view_if_idle\b/, 'closing the last view reaps its process');
like($process, qr/pub fn reap_idle_processes\b/, 'and idle processes can be swept');
like($design, qr/idle process reaping landed 2026-12-24/, 'the design note records idle reaping');
like($acceptance, qr/idle process reaping landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 5: content-process document text and site guard.
like($content, qr/pub fn document_text\b/, 'the session exposes document text');
like($content, qr/pub fn refused_navigations\b/, 'and counts refused navigations');
like($content, qr/site isolation: content process for/, 'refusing cross-site navigations with a crash');
like($design, qr/content-process document text and site guard landed 2026-12-24/, 'the design note records the document text and guard');
like($acceptance, qr/content-process document text and site guard landed 2026-12-24/, 'and the acceptance plan records it');

done_testing();
