# tests-for: engine/Cargo.toml engine/Cargo.lock engine/crates/jawn-ui/Cargo.toml engine/crates/jawn-ui/src/lib.rs engine/crates/jawn-ui/src/geometry.rs engine/crates/jawn-ui/src/pixel.rs engine/crates/jawn-ui/src/scene.rs docs/compositor-backed-engine.md
# covers:    the B engine spine: jawn-ui is a workspace member, its retained
#            scene/damage/idle model and CPU fallback build and pass their
#            tests, and the design note names B as the active checkpoint with A
#            as the long-term web-engine destination.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawn-ui";

my $workspace = read_file($manifest);
like($workspace, qr/"crates\/jawn-ui"/, 'jawn-ui is a Cargo workspace member');
like(read_file("$crate/Cargo.toml"), qr/^name = "jawn-ui"$/m,
	'the crate manifest names jawn-ui');
like(read_file("$crate/src/lib.rs"), qr/pub use scene::\{Node, NodeId, Scene\}/,
	'the public spine exposes the scene types');

my $doc = read_file("$root/docs/compositor-backed-engine.md");
like($doc, qr/\*\*A \(destination\):\*\*/, 'the design note names A as the destination');
like($doc, qr/\*\*B \(checkpoint\):\*\*/, 'and B as the active checkpoint');
like($doc, qr/Servo is the leading\s+candidate|Servo is the leading candidate/s,
	'and Servo as the leading candidate foundation for A');

# Prefer cargo on PATH, then the usual rustup location; skip when neither exists.
my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;

	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawn-ui 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawn-ui passes') or diag($out);
	like($out, qr/test result: ok\./, 'the scene model tests ran');
}

done_testing();
