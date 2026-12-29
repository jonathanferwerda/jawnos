# tests-for: engine/crates/jawn-web-host/src/process.rs engine/crates/jawn-web-host/src/permissions.rs engine/crates/jawn-web-net/src/update.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A6 jawn-web slices: host window-state tracking, launch
#            failure crash recording, http(s)-only site keys, permission
#            file persistence and verified update activation. Crate tests
#            (run by t/2105) cover behavior; this pins the source and docs.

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
my $process = read_file("$host/src/process.rs");
my $permissions = read_file("$host/src/permissions.rs");
my $update = read_file("$netdir/src/update.rs");

# Slice 1: host window state.
like($process, qr/struct HostWindowState\b/, 'the host tracks per-window state');
like($process, qr/pub fn window_surface\b/, 'with surface access');
like($process, qr/pub fn window_frames\b/, 'frame sequence access');
like($process, qr/pub fn window_events\b/, 'and input/action counts');
like($design, qr/host window state landed 2026-12-24/, 'the design note records host window state');
like($acceptance, qr/host window state landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 2: launch failure crash recording.
like($process, qr/"launch failed: \{message\}"/, 'spawn failures record a crash reason');
like($process, qr/"handshake failed: \{message\}"/, 'handshake failures record a crash reason');
like($design, qr/launch failure crash recording landed 2026-12-24/, 'the design note records launch failure crashes');
like($acceptance, qr/launch failure crash recording landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 3: http/https site keys.
like($process, qr/origin\.starts_with\("http:\/\/"\)/, 'site keys accept http origins');
like($process, qr/origin\.starts_with\("https:\/\/"\)/, 'and https origins');
like($design, qr/http\/https site keys landed 2026-12-24/, 'the design note records site key schemes');
like($acceptance, qr/http\/https site keys landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 4: permission file persistence.
like($permissions, qr/pub fn save_to_file\b/, 'permission decisions save atomically');
like($permissions, qr/pub fn load_from_file\b/, 'and load from a file');
like($permissions, qr/PermissionError::Io\(/, 'with typed I/O failures');
like($design, qr/permission file persistence landed 2026-12-24/, 'the design note records permission file persistence');
like($acceptance, qr/permission file persistence landed 2026-12-24/, 'and the acceptance plan records it');

# Slice 5: verified update activation.
like($update, qr/pub fn activate_verified\b/, 'update activation verifies the artifact');
like($update, qr/ArtifactMismatch/, 'refusing digest mismatches');
like($design, qr/verified update activation landed 2026-12-24/, 'the design note records verified activation');
like($acceptance, qr/verified update activation landed 2026-12-24/, 'and the acceptance plan records it');

done_testing();
