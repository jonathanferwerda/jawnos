# tests-for: engine/crates/jawn-web-net/src/update.rs engine/crates/jawn-web/examples/jawn_web_update.rs engine/crates/jawn-web/tests/a6_update_cadence.rs scripts/build_web.pl docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A6.4 update cadence: the staged host manifest sidecar written by
#            build_web.pl, the update.rs verify/apply/rollback path, the
#            jawn_web_update CLI and the digest/rollback integration test.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $build = read_file("$root/scripts/build_web.pl");
my $update = read_file("$root/engine/crates/jawn-web-net/src/update.rs");
my $example = "$root/engine/crates/jawn-web/examples/jawn_web_update.rs";
my $test = "$root/engine/crates/jawn-web/tests/a6_update_cadence.rs";
my $manifest = "$root/engine/Cargo.toml";
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

like($build, qr/use Digest::SHA qw\(sha256_hex\)/, 'build_web.pl hashes the staged host');
like($build, qr/jawn-web\.update/, 'build_web.pl writes the update manifest sidecar');
like($build, qr/update-manifest:/, 'build_web.pl reports the manifest it staged');
for my $name (qw(
    staged_host_manifest write_manifest_sidecar read_manifest_sidecar
    check_staged_host apply_staged_host_update rollback_staged_host
)) {
    like($update, qr/pub fn \Q$name\E/, "update.rs exports $name");
}
ok(-f $example, 'the jawn_web_update CLI example exists');
like(read_file($example), qr/apply_staged_host_update/, 'the CLI wires the apply path');
ok(-f $test, 'the update cadence integration test exists');
like(read_file($test), qr/update_applies_by_digest_and_rolls_back_on_failure/,
    'the test covers apply, refusal and rollback');
like($engine_doc, qr/A6\.4 update cadence/, 'the engine design doc records the update cadence');
like($compat_doc, qr/A6\.4 update cadence/, 'the compatibility doc records the update cadence');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 3 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-web --test a6_update_cadence 2>&1`;
    is($? >> 8, 0, 'cargo test a6_update_cadence passes') or diag($out);
    like($out, qr/staged_manifest_verifies_and_detects_tampering \.\.\. ok/,
        'the manifest verification test ran');
    like($out, qr/update_applies_by_digest_and_rolls_back_on_failure \.\.\. ok/,
        'the apply/rollback test ran');
}

done_testing();
