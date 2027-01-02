# tests-for: engine/crates/jawn-web-a11y/src/atspi_bridge.rs engine/crates/jawn-web-a11y/src/atspi_host.rs engine/crates/jawn-web-a11y/src/accessibility.rs engine/crates/jawn-web-host/src/lib.rs engine/crates/jawn-web/tests/a9_atspi_bridge.rs engine/crates/jawn-web/tests/a9_atspi_host.rs engine/crates/jawn-web/tests/a9_accessibility_exit.rs engine/crates/jawn-web/examples/jawn_web_atspi.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A9.1 live AT-SPI bridge: the dependency-free D-Bus wire codec,
#            EXTERNAL auth and Hello/GetAddress helpers, the AtspiBridge tree
#            answers (including Component.GrabFocus), the scripted-bus
#            handshake/serve test and the jawn_web_atspi serve/probe example.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $a11ydir = "$root/engine/crates/jawn-web-a11y";
my $bridge = read_file("$a11ydir/src/atspi_bridge.rs");
my $ipc = read_file("$root/engine/crates/jawn-web-host/src/ipc.rs");
my $content_process = read_file("$root/engine/crates/jawn-web-host/src/content_process.rs");
my $host_bin = read_file("$root/engine/crates/jawn-web/src/bin/jawn_web.rs");
my $lib = join('', map { read_file("$root/engine/crates/jawn-web-host/src/$_") } qw(lib.rs page.rs exports.rs));
my $test = read_file("$root/engine/crates/jawn-web/tests/a9_atspi_bridge.rs");
my $a11y = read_file("$a11ydir/src/accessibility.rs");
my $host_service = read_file("$a11ydir/src/atspi_host.rs");
my $host_test = read_file("$root/engine/crates/jawn-web/tests/a9_atspi_host.rs");
my $exit_test = read_file("$root/engine/crates/jawn-web/tests/a9_accessibility_exit.rs");
my $example_path = "$root/engine/crates/jawn-web/examples/jawn_web_atspi.rs";
my $example = read_file($example_path);
my $manifest = "$root/engine/Cargo.toml";
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

for my $needle (qw(
    pub struct AtspiBridge
    pub struct DbusMessage
    pub fn to_bytes
    pub fn from_bytes
    fn dbus_auth
    pub fn connect_atspi_bus
    pub fn serve
    pub fn serve_with_actions
    pub fn answer_call
    GrabFocus
    ATSPI_PREFIX
)) {
    like($bridge, qr/\Q$needle\E/, "atspi_bridge.rs has $needle");
}
like($lib, qr/pub use atspi_bridge::/, 'lib.rs re-exports the AT-SPI bridge');
like($lib, qr/connect_atspi_bus, serve, serve_with_actions, BusConnection/,
    'and its unix connection helpers including serve_with_actions');
for my $needle (
    'connect_atspi_bus', 'org.a11y.atspi.Socket', 'Embed', 'DoAction',
    'GrabFocus', 'serve_with_actions'
) {
    like($example, qr/\Q$needle\E/, "the example has $needle");
}
ok($bridge =~ /GrabFocus/ && $test =~ /GrabFocus/, 'the bridge and test cover GrabFocus');
ok($test =~ /serve_with_actions/, 'the test covers serve_with_actions');
like($bridge, qr/pub focus: Option<usize>/, 'an AT-SPI reply carries the focus handle');
for my $case (qw(
    bridge_answers_children_role_name_state_and_action
    address_parsing_accepts_path_and_rejects_abstract
    handshake_and_serve_over_a_scripted_bus_socket
)) {
    like($test, qr/fn \Q$case\E/, "the bridge test covers $case");
}
like($engine_doc, qr/A9\.1 live AT-SPI bridge/, 'the engine design doc records the AT-SPI bridge');
like($compat_doc, qr/A9\.1 live AT-SPI bridge/, 'the compatibility doc records the AT-SPI bridge');
for my $needle (qw(haspopup aria-busy aria-haspopup has-popup expandable collapsed)) {
    like($a11y, qr/\Q$needle\E/, "accessibility.rs models $needle");
}
like($exit_test, qr/fn manager_page_aria_states_selected_expanded_busy_and_names_reach_snapshots/,
    'the A9 exit test covers manager ARIA states, selection, busy and names');
like($exit_test, qr/aria-selected/, 'the exit test drives aria-selected tabs');
like($host_service, qr/pub struct AtspiHost/, 'atspi_host.rs holds the host-side AT-SPI service (job 00001313)');
like($host_service, qr/pub fn serve_host/, 'the host service serves the accessibility bus');
like($host_service, qr/pub fn refresh/, 'the host loop publishes the page tree');
like($host_service, qr/pub fn take_request/, 'screen-reader actions are queued for the host loop');
like($host_test, qr/fn host_service_answers_from_the_latest_snapshot_and_records_requests/,
    'the host-service scripted-bus test is present');

# Job 00001428: content-process accessibility IPC and host binary AT-SPI bus thread.
like($ipc, qr/Accessibility \{/, 'ipc.rs has the host->content Accessibility request');
like($ipc, qr/AccessibilityTree \{/, 'and the content->host AccessibilityTree reply');
like($ipc, qr/"accessibilityTree" => Ok\(IpcMessage::AccessibilityTree/, 'the reply codec round-trips');
like($a11y, qr/fn to_wire\(&self\) -> String/, 'AtspiWalker serializes for the wire');
like($a11y, qr/fn from_wire\(text: &str\) -> Option<AtspiWalker>/, 'and parses back on the host');
like($a11y, qr/fn wire_name\(self\) -> &'static str/, 'roles have a unique wire name');
like($a11y, qr/fn walker_wire_round_trips_entries_and_rejects_malformed_text\(/, 'the wire round-trip test is present');
like($content_process, qr/pub fn accessibility_walker\(&mut self\)/, 'WindowContentHost asks the guest for the walker');
like($content_process, qr/pub fn send_accessibility_action\(/, 'and relays focus/activate actions to the guest');
like($content_process, qr/pub enum AccessibilityAction/, 'with an AccessibilityAction focus/activate enum');
like($content_process, qr/fn content_process_session_answers_accessibility_walker_and_applies_actions\(/, 'the content-session request/reply test is present');
like($content_process, qr/fn window_content_host_relays_accessibility_walker_and_actions\(/, 'the host action-relay test is present');
like($host_bin, qr/"--atspi" =>/, 'the host binary accepts --atspi');
like($host_bin, qr/JAWN_WEB_ATSPI/, 'and JAWN_WEB_ATSPI=1');
like($host_bin, qr/jawn_web::serve_host\(/, 'the host loop serves the AT-SPI bus on a thread');
like($host_bin, qr/org\.a11y\.atspi\.Socket/, 'embedding the window as an AT-SPI socket');
like($compat_doc, qr/A9: content-process accessibility IPC/, 'the compatibility doc records the content-process accessibility IPC');
like($engine_doc, qr/A9: content-process accessibility IPC/, 'the engine design doc records it too');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 9 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --test a9_atspi_bridge 2>&1`;
    is($? >> 8, 0, 'cargo test a9_atspi_bridge passes') or diag($out);
    like($out, qr/bridge_answers_children_role_name_state_and_action \.\.\. ok/,
        'the AT-SPI bridge answer test ran');
    like($out, qr/handshake_and_serve_over_a_scripted_bus_socket \.\.\. ok/,
        'the scripted-bus handshake and serve test ran');
    my $a11y_out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web-a11y 2>&1`;
    is($? >> 8, 0, 'cargo test jawn-web-a11y passes') or diag($a11y_out);
    my $exit_out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --features jawnjs --test a9_accessibility_exit 2>&1`;
    is($? >> 8, 0, 'cargo test a9_accessibility_exit passes') or diag($exit_out);
    like($exit_out, qr/manager_page_aria_states_selected_expanded_busy_and_names_reach_snapshots \.\.\. ok/,
        'the manager ARIA gap test ran');
    my $build = `'$cargo' build --offline --manifest-path '$manifest' -p jawn-web --example jawn_web_atspi 2>&1`;
    is($? >> 8, 0, 'the jawn_web_atspi example builds') or diag($build);
    my $host_out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --test a9_atspi_host 2>&1`;
    is($? >> 8, 0, 'cargo test a9_atspi_host passes') or diag($host_out);
    like($host_out, qr/host_service_answers_from_the_latest_snapshot_and_records_requests \.\.\. ok/,
        'the host-side AT-SPI service test ran');
}

done_testing();
