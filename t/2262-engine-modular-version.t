# tests-for: engine/crates/jawn-video-core/ engine/crates/jawn-video/ engine/crates/jawn-audio-core/ engine/crates/jawn-audio-dsp/ engine/crates/jawnql-types/build.rs engine/Cargo.toml engine/build.rs engine/src/lib.rs engine/src/main.rs scripts/build_engine.pl scripts/build_video.pl docs/AGENTS-web.md docs/video-engine.md docs/studio-audio-roadmap.md
# covers:    the jawn-video and jawn-audio modular crate split (small core/DSP
#            crates re-exported at each engine's crate root), the engine version
#            numbers stamped from the repository VERSION, and the --version flags.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

my $workspace = read_file("$root/engine/Cargo.toml");
my $video = read_file("$root/engine/crates/jawn-video/Cargo.toml");
my $video_lib = read_file("$root/engine/crates/jawn-video/src/lib.rs");
my $video_core = read_file("$root/engine/crates/jawn-video-core/Cargo.toml");
my $video_core_lib = read_file("$root/engine/crates/jawn-video-core/src/lib.rs");
my $video_build = read_file("$root/engine/crates/jawn-video/build.rs");
my $video_bin = read_file("$root/engine/crates/jawn-video/src/bin/jawn_video.rs");
my $audio = read_file("$root/engine/Cargo.toml");
my $audio_lib = read_file("$root/engine/src/lib.rs");
my $audio_main = read_file("$root/engine/src/main.rs");
my $audio_build = read_file("$root/engine/build.rs");
my $audio_core = read_file("$root/engine/crates/jawn-audio-core/Cargo.toml");
my $audio_core_lib = read_file("$root/engine/crates/jawn-audio-core/src/lib.rs");
my $audio_dsp = read_file("$root/engine/crates/jawn-audio-dsp/Cargo.toml");
my $audio_dsp_lib = read_file("$root/engine/crates/jawn-audio-dsp/src/lib.rs");
my $build_engine = read_file("$root/scripts/build_engine.pl");
my $build_video = read_file("$root/scripts/build_video.pl");
my $agents_web = read_file("$root/docs/AGENTS-web.md");
my $video_doc = read_file("$root/docs/video-engine.md");
my $audio_doc = read_file("$root/docs/studio-audio-roadmap.md");
my $types_build = read_file("$root/engine/crates/jawnql-types/build.rs");

like($workspace, qr/"crates\/jawn-video-core"/, 'the workspace lists jawn-video-core');
like($workspace, qr/"crates\/jawn-audio-core"/, 'the workspace lists jawn-audio-core');
like($workspace, qr/"crates\/jawn-audio-dsp"/, 'the workspace lists jawn-audio-dsp');

like($video, qr/jawn-video-core\s*=\s*\{\s*path\s*=\s*"\.\.\/jawn-video-core"/,
    'jawn-video depends on its core crate');
like($video_lib, qr/pub use jawn_video_core::\*;/,
    'jawn-video re-exports the core crate at its root');
like($video_core, qr/^name\s*=\s*"jawn-video-core"/m, 'the core crate is named');
ok(-f "$root/engine/crates/jawn-video-core/src/sink.rs", 'sink moved to the video core crate');
ok(-f "$root/engine/crates/jawn-video-core/src/effects/mod.rs", 'effects moved to the video core crate');
ok(!-e "$root/engine/crates/jawn-video/src/sink.rs", 'sink left the video root crate');
like($video_core_lib, qr/pub mod mixer;/, 'the core crate compiles mixer')
    or diag('mixer should be a core module');
like($video_lib, qr/pub mod serve;/, 'serve stays on the feature-gated root crate');
like($video_lib, qr/pub const ENGINE_VERSION/, 'jawn-video exposes ENGINE_VERSION');
like($video_build, qr/JAWNOS_ENGINE_VERSION/, 'the video build script stamps the version');
like($video_build, qr/\.join\("VERSION"\)/, 'the video build script reads the repository VERSION');
like($video_build, qr/cargo:rerun-if-changed/, 'the video build script tracks VERSION changes');
like($video_bin, qr/"--version"/, 'jawn-video accepts --version');
like($video_bin, qr/println!\("jawn-video \{\}", jawn_video::ENGINE_VERSION\)/,
    'jawn-video --version prints the engine version');

like($audio, qr/jawn-audio-core\s*=\s*\{\s*path\s*=\s*"crates\/jawn-audio-core"/,
    'jawn-audio depends on its core crate');
like($audio, qr/jawn-audio-dsp\s*=\s*\{\s*path\s*=\s*"crates\/jawn-audio-dsp"/,
    'jawn-audio depends on its DSP crate');
like($audio_lib, qr/pub use jawn_audio_core::\{/, 'jawn-audio re-exports the core crate modules');
like($audio_lib, qr/pub use jawn_audio_dsp::\{/, 'jawn-audio re-exports the DSP crate modules');
like($audio_core, qr/^name\s*=\s*"jawn-audio-core"/m, 'the audio core crate is named');
like($audio_core, qr/^alsa\s*=\s*\["dep:alsa"\]$/m,
    'the audio core alsa feature links the alsa crate its backend probe uses');
like($audio_core, qr/^alsa\s*=\s*\{ version = "0\.9", optional = true \}$/m,
    'and the alsa dependency is optional');
like($audio_dsp, qr/^name\s*=\s*"jawn-audio-dsp"/m, 'the audio DSP crate is named');
ok(-f "$root/engine/crates/jawn-audio-core/src/proto.rs", 'proto moved to the audio core crate');
ok(-f "$root/engine/crates/jawn-audio-core/src/wav.rs", 'wav moved to the audio core crate');
ok(-f "$root/engine/crates/jawn-audio-dsp/src/effect/mod.rs"
    || -f "$root/engine/crates/jawn-audio-dsp/src/effect.rs",
    'effects moved to the audio DSP crate');
ok(-f "$root/engine/crates/jawn-audio-dsp/src/mixer.rs", 'mixer moved to the audio DSP crate');
ok(!-e "$root/engine/src/mixer.rs", 'mixer left the audio root crate');
ok(!-e "$root/engine/src/proto.rs", 'proto left the audio root crate');
like($audio_lib, qr/pub const ENGINE_VERSION/, 'jawn-audio exposes ENGINE_VERSION');
like($audio_build, qr/JAWNOS_ENGINE_VERSION/, 'the audio build script stamps the version');
like($audio_build, qr/\.join\("VERSION"\)/, 'the audio build script reads the repository VERSION');
like($audio_build, qr/cargo:rerun-if-changed/, 'the audio build script tracks VERSION changes');
like($audio_main, qr/println!\("jawn-audio \{\}", jawn_audio::ENGINE_VERSION\)/,
    'jawn-audio --version prints ENGINE_VERSION');

# The version stamping build scripts must read CARGO_MANIFEST_DIR at run time:
# a shared CARGO_TARGET_DIR can reuse a build-script binary compiled in another
# checkout, and a compile-time env!("CARGO_MANIFEST_DIR") would then point at
# that tree's VERSION (a removed worktree left BUILD_VERSION at 0.1.0).
for my $pair ( [ 'audio', $audio_build ], [ 'video', $video_build ], [ 'jawnql-types', $types_build ] ) {
	my ($name, $src) = @{$pair};
	unlike($src, qr/env!\("CARGO_MANIFEST_DIR"\)/,
		"$name build script does not embed the manifest path at compile time");
	like($src, qr/(?:env|std::env)::var\("CARGO_MANIFEST_DIR"\)/,
		"$name build script reads CARGO_MANIFEST_DIR at run time");
}

like($build_engine, qr/crates\/jawn-audio-core/, 'build_engine.pl watches the audio core crate');
like($build_engine, qr/crates\/jawn-audio-dsp/, 'build_engine.pl watches the audio DSP crate');
like($build_video, qr/crates\/jawn-video-core/, 'build_video.pl watches the video core crate');

like($build_engine, qr/use Digest::SHA qw\(sha256_hex\)/, 'build_engine.pl hashes the staged binary');
like($build_engine, qr/jawn-audio\.update/, 'build_engine.pl writes the update manifest sidecar');
like($build_engine, qr/JAWN_AUDIO_CHANNEL/, 'build_engine.pl takes a channel from the environment');
like($build_engine, qr/update-manifest:/, 'build_engine.pl reports the manifest it staged');
like($build_engine, qr/artifact=jawn-audio/, 'the audio manifest names its artifact');
like($build_video, qr/use Digest::SHA qw\(sha256_hex\)/, 'build_video.pl hashes the staged binary');
like($build_video, qr/jawn-video\.update/, 'build_video.pl writes the update manifest sidecar');
like($build_video, qr/JAWN_VIDEO_CHANNEL/, 'build_video.pl takes a channel from the environment');
like($build_video, qr/update-manifest:/, 'build_video.pl reports the manifest it staged');
like($build_video, qr/artifact=jawn-video/, 'the video manifest names its artifact');
like($agents_web, qr/\.update/, 'AGENTS-web records the engine update manifests');
like($video_doc, qr/\.update/, 'the video engine doc records the update manifest');
like($audio_doc, qr/\.update/, 'the audio roadmap records the update manifest');

like($agents_web, qr/jawn-video-core/, 'AGENTS-web records the video core crate');
like($agents_web, qr/jawn-audio-core/, 'AGENTS-web records the audio core crate');
like($video_doc, qr/jawn-video-core/, 'the video engine doc records the core crate');
like($video_doc, qr/--version/, 'the video engine doc records --version');
like($audio_doc, qr/jawn-audio-core/, 'the audio roadmap records the core crate');
like($audio_doc, qr/--version/, 'the audio roadmap records --version');

done_testing();
