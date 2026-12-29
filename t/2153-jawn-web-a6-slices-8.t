# tests-for: engine/crates/jawn-web-host/src/process.rs engine/crates/jawn-web-host/src/content_process.rs engine/crates/jawn-web-host/src/permissions.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A6 jawn-web slices: idle process eviction at the cap,
#            process policy validation, content-process resize repaint,
#            permission origin canonicalization and the due restart batch.
#            Crate tests (run by t/2105) cover behavior; this pins the
#            source and docs.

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
my $permissions = read_file("$host/src/permissions.rs");

# Slice 1: idle eviction at the process cap.
like($process, qr/fn bind_view_with_reap\b/, 'view binding reaps idle processes at the cap');
like($process, qr/self\.reap_idle_processes\(\)\.is_empty\(\)/, 'and retries only when something was reaped');
like($design, qr/idle eviction at the process cap landed 2026-12-24/, 'the design note records cap eviction');
like($acceptance, qr/idle eviction at the process cap landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 2: process policy validation.
like($process, qr/pub fn validate\(&self\) -> Result<\(\), ProcessError>/, 'policies validate themselves');
like($process, qr/ProcessError::InvalidPolicy/, 'with a typed refusal');
like($process, qr/policy\.validate\(\)\?;/, 'enforced when acquiring a process');
like($process, qr/let origin = crate::storage::origin_of\(&origin\)\.unwrap_or\(origin\);/, 'and origins canonicalize on entry');
like($design, qr/process policy validation landed 2026-12-24/, 'the design note records policy validation');
like($acceptance, qr/process policy validation landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 3: content-process resize repaint.
like($content, qr/pub fn redraws\(&self\) -> u64/, 'the session counts document redraws');
like($content, qr/fn render_page\b/, 'and renders documents through one helper');
like($content, qr/self\.redraws \+= 1;/, 'incremented when a surface resize repaints');
like($design, qr/content-process resize repaint landed 2026-12-24/, 'the design note records resize repaint');
like($acceptance, qr/content-process resize repaint landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 4: permission origin canonicalization.
like($permissions, qr/fn permission_origin\b/, 'origins are canonicalized');
like($permissions, qr/let origin = permission_origin\(origin\);/, 'on every decision entry point');
like($design, qr/permission origin canonicalization landed 2026-12-24/, 'the design note records origin canonicalization');
like($acceptance, qr/permission origin canonicalization landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 5: due restart batch.
like($process, qr/pub fn relaunch_due\b/, 'the host relaunches due crashed processes');
like($process, qr/let due = self\.due_restarts\(now_ms\);/, 'from the due restart list');
like($design, qr/due restart batch landed 2026-12-24/, 'the design note records the due restart batch');
like($acceptance, qr/due restart batch landed 2026-12-24/, 'and the acceptance plan records it');

done_testing();
