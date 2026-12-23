# tests-for: engine/Cargo.toml engine/Cargo.lock engine/crates/jawn-ui/ docs/compositor-backed-engine.md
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
like(read_file("$crate/src/lib.rs"), qr/pub use renderer::RenderTarget/,
	'the scene paints through the render-target seam');
like(read_file("$crate/src/lib.rs"), qr/pub use wayland_buffer::\{argb_word, clip_damage, ShmBuffer\}/,
	'and exposes the Wayland buffer mapping');
like(read_file("$crate/src/renderer.rs"), qr/pub trait RenderTarget/,
	'the renderer seam is a small target trait');
like(read_file("$crate/src/gpu.rs"), qr/pub struct GpuRenderer/,
	'the optional wgpu renderer is present');
like(read_file("$crate/src/gpu.rs"), qr/fn gpu_renders_a_scene_when_an_adapter_is_available/,
	'and carries its own headless test');
like(read_file("$crate/src/wayland.rs"), qr/pub struct WaylandWindow/,
	'the optional Wayland surface adapter is present');
like(read_file("$crate/src/wayland_buffer.rs"), qr/pub struct ShmBuffer/,
	'and the wl_shm mapping is dependency-free');
like(read_file("$crate/examples/wayland_demo.rs"), qr/WaylandWindow::open/,
	'a bounded live-session demo exists for the adapter');
my $toml = read_file("$crate/Cargo.toml");
like($toml, qr/^gpu = \["dep:wgpu"\]$/m, 'the gpu feature is opt-in');
like($toml, qr/^wayland = \["dep:wayland-client", "dep:wayland-protocols", "dep:libc"\]$/m,
	'and the wayland feature carries its own dependencies');
like($toml, qr/name = "wayland_demo"[\s\S]*required-features = \["wayland"\]/,
	'the Wayland demo is gated on the wayland feature');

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
