# tests-for: engine/crates/jawn-web/src/atspi_bridge.rs engine/crates/jawn-web/src/lib.rs engine/crates/jawn-web/tests/a9_atspi_bridge.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A9.1 live AT-SPI bridge: the dependency-free D-Bus wire codec,
#            EXTERNAL auth and Hello/GetAddress helpers, the AtspiBridge tree
#            answers and the scripted-bus handshake/serve test.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $bridge = read_file("$root/engine/crates/jawn-web/src/atspi_bridge.rs");
my $lib = read_file("$root/engine/crates/jawn-web/src/lib.rs");
my $test = read_file("$root/engine/crates/jawn-web/tests/a9_atspi_bridge.rs");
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
    pub fn answer_call
    ATSPI_PREFIX
)) {
    like($bridge, qr/\Q$needle\E/, "atspi_bridge.rs has $needle");
}
like($lib, qr/pub use atspi_bridge::/, 'lib.rs re-exports the AT-SPI bridge');
like($lib, qr/connect_atspi_bus, serve, BusConnection/, 'and its unix connection helpers');
for my $case (qw(
    bridge_answers_children_role_name_state_and_action
    address_parsing_accepts_path_and_rejects_abstract
    handshake_and_serve_over_a_scripted_bus_socket
)) {
    like($test, qr/fn \Q$case\E/, "the bridge test covers $case");
}
like($engine_doc, qr/A9\.1 live AT-SPI bridge/, 'the engine design doc records the AT-SPI bridge');
like($compat_doc, qr/A9\.1 live AT-SPI bridge/, 'the compatibility doc records the AT-SPI bridge');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 3 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --test a9_atspi_bridge 2>&1`;
    is($? >> 8, 0, 'cargo test a9_atspi_bridge passes') or diag($out);
    like($out, qr/bridge_answers_children_role_name_state_and_action \.\.\. ok/,
        'the AT-SPI bridge answer test ran');
    like($out, qr/handshake_and_serve_over_a_scripted_bus_socket \.\.\. ok/,
        'the scripted-bus handshake and serve test ran');
}

done_testing();
