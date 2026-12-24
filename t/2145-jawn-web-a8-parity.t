# tests-for: engine/crates/jawn-web-android/ docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the A8 Android parity five slices: notifications through the
#            JawnNotify contract, runtime permissions bridged to Android request
#            codes, the file chooser and download hand-off, the Android
#            accessibility tree and actions, and hardware Back/display metrics.
#            The crate tests run on the desktop; this pins the modules, exports,
#            ABI symbols and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawn-web-android";
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

for my $file (qw(src/notify.rs src/permissions.rs src/chooser.rs src/accessibility.rs src/system.rs tests/a8_android_parity.rs)) {
    ok(-f "$crate/$file", "jawn-web-android $file exists");
}

# Slice 1: notifications through the JawnNotify contract.
my $notify_src = read_file("$crate/src/notify.rs");
like($notify_src, qr/pub struct NotificationBridge/, 'the notification bridge is public');
like($notify_src, qr/pub trait NotificationTransport/, 'notices cross a transport seam');
like($notify_src, qr/jawn_notifications_silent/, 'the silent channel matches JawnNotify');
like($notify_src, qr/GROUP_PREFIX: &str = "com\.jawnos\.app:"/, 'and the app group prefix');
like($notify_src, qr/pub fn house_notice_url/, 'a notice destination must stay in the house Manager');
like($notify_src, qr/NotifyError::Refused/, 'untrusted content is refused');
like($notify_src, qr/globalThis\.Notification = Notification/, 'the Notification shim is installed');

# Slice 2: runtime permissions bridged to Android request codes.
my $perm_src = read_file("$crate/src/permissions.rs");
like($perm_src, qr/pub struct AndroidPermissionBridge/, 'the permission bridge is public');
like($perm_src, qr/pub fn manifest_permissions/, 'a capability names its manifest permissions');
like($perm_src, qr/pub const REQUEST_CAMERA: i32 = 7301/, 'request codes are distinct from the app codes');
like($perm_src, qr/pub fn on_permission_result/, 'and onRequestPermissionsResult answers the engine prompt');

# Slice 3: file chooser and download hand-off.
my $chooser_src = read_file("$crate/src/chooser.rs");
like($chooser_src, qr/pub struct FileChooserBridge/, 'the file chooser bridge is public');
like($chooser_src, qr/pub const REQUEST_FILE_CHOOSER: i32 = 7310/, 'with a picker request code');
like($chooser_src, qr/pub struct DownloadBridge/, 'the download bridge is public');
like($chooser_src, qr/pub trait DownloadTransport/, 'and deliveries cross a transport seam');
like($chooser_src, qr/sanitize_filename/, 'delivered filenames are sanitized');

# Slice 4: the Android accessibility tree and actions.
my $a11y_src = read_file("$crate/src/accessibility.rs");
like($a11y_src, qr/pub fn snapshot\(/, 'the Android accessibility snapshot is public');
like($a11y_src, qr/pub struct AndroidAccessibilityNode/, 'with a flat node type');
like($a11y_src, qr/pub fn perform_action\(/, 'and Android actions map onto the DOM');
like($a11y_src, qr/From::from|from_action\(/, 'decoding ACTION_* constants');
like($a11y_src, qr/AccessibilityActionError::NotScrollable/, 'and refusing a non-scrollable node');

# Slice 5: hardware Back, key codes and display metrics.
my $sys_src = read_file("$crate/src/system.rs");
like($sys_src, qr/pub struct BackController/, 'the Back controller is public');
like($sys_src, qr/pub enum BackOutcome/, 'with an explicit outcome');
like($sys_src, qr/page_claims_back/, 'the page can claim Back through windowFullViewportBack');
like($sys_src, qr/pub struct DisplayMetrics/, 'display metrics map physical pixels to CSS');
like($sys_src, qr/pub fn key_name/, 'and Android key codes map to engine keys');

# The C ABI exports the parity surface for the app's JNI shim.
my $abi = read_file("$crate/src/abi.rs");
for my $symbol (qw(
    jawn_web_android_set_notify
    jawn_web_android_permission_request
    jawn_web_android_permission_ask
    jawn_web_android_permission_result
    jawn_web_android_file_chooser_open
    jawn_web_android_file_chooser_result
    jawn_web_android_accessibility_json
    jawn_web_android_accessibility_action
    jawn_web_android_back
    jawn_web_android_set_display
)) {
    like($abi, qr/pub extern "C" fn \Q$symbol\E/, "the ABI exports $symbol");
}

# The docs record all five slices.
for my $needle (
    'A8 notifications landed 2026-12-24',
    'A8 runtime permissions landed 2026-12-24',
    'A8 file chooser and downloads landed 2026-12-24',
    'A8 accessibility bridge landed 2026-12-24',
    'A8 Back, key codes and display metrics landed 2026-12-24',
) {
    like($engine_doc, qr/\Q$needle\E/, "the engine design doc records: $needle");
    like($compat_doc, qr/\Q$needle\E/, "the compatibility doc records: $needle");
}

# The crate tests run on the desktop (jawnjs runtime, pure host state).
my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 3 unless length $cargo;

    my $target = tempdir(CLEANUP => 1);
    local $ENV{CARGO_TARGET_DIR} = $target;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web-android 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawn-web-android passes') or diag($out);
    like($out, qr/test result: ok/, 'the jawn-web-android tests ran');
    like($out, qr/accessibility_snapshot_maps_roles_states_bounds_and_actions/,
        'the Android parity test ran');
}

done_testing();
