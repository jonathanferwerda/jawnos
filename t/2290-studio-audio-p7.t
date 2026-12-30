# tests-for: engine/crates/jawn-audio-core/src/render.rs engine/crates/jawn-audio-core/src/lib.rs engine/src/lib.rs docs/studio-audio-roadmap.md
# covers:    P7 general audio (docs/studio-audio-roadmap.md): the render queue
#            accepts a job with format conversion and normalisation, a level
#            meter reports true (inter-sample) peaks, and the conversion matrix
#            is tested. The module is pure Rust in jawn-audio-core so its cargo
#            tests run without a sound card; this test pins the public surface
#            and the recorded normalisation rule.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root     = "$FindBin::Bin/..";
my $render   = read_file("$root/engine/crates/jawn-audio-core/src/render.rs");
my $core_lib = read_file("$root/engine/crates/jawn-audio-core/src/lib.rs");
my $eng_lib  = read_file("$root/engine/src/lib.rs");
my $doc      = read_file("$root/docs/studio-audio-roadmap.md");

# --- crate wiring -----------------------------------------------------------
like($core_lib, qr/^pub mod render;/m, 'jawn-audio-core compiles the render module');
like($eng_lib, qr/pipewire_guard, proto, render,/, 'the engine re-exports render from the core crate');
like($eng_lib, qr/pub use render::\{[\s\S]*?TruePeakMeter/, 'and names its public types');

# --- the meter reports true peaks -------------------------------------------
like($render, qr/pub struct TruePeakMeter/, 'the true-peak meter is a public type');
like($render, qr/pub fn sample_peak\(&self\) -> f32/, 'the meter reports the sample peak');
like($render, qr/pub fn true_peak\(&self\) -> f32/, 'and the true (inter-sample) peak');
like($render, qr/const OVERSAMPLE: usize = 4;/, 'inter-sample peaks are reconstructed at 4x');
like($render, qr/pub fn measure_true_peak\(/, 'a whole-buffer true-peak helper exists');
like($render, qr/fn the_meter_reports_a_true_peak_above_the_sample_peak/,
	'a cargo test observes a true peak above the sample peak');
like($render, qr/fn the_meter_is_independent_of_block_splitting/,
	'and that the reading does not depend on block splitting');

# --- format conversion and the matrix ---------------------------------------
like($render, qr/pub enum Encoding \{/, 'the sample encodings are an enum');
like($render, qr/Pcm16,[\s\S]*?Pcm24,[\s\S]*?Float32,/, 'covering 16-bit, 24-bit and float32');
like($render, qr/pub struct Format \{/, 'a format names rate, channels and encoding');
like($render, qr/pub fn convert\(audio: &Audio, target: Format\)/,
	'conversion takes an audio buffer to a target format');
like($render, qr/convert_channels\(input: &\[f32\], from: u16, to: u16\)/, 'channel conversion is its own step');
like($render, qr/fn resample\(/, 'and rate conversion its own step');
like($render, qr/fn the_conversion_matrix_keeps_the_signal_shape_and_level/,
	'a cargo test covers the conversion matrix');

# --- normalisation rule recorded --------------------------------------------
like($render, qr/pub enum Normalise \{[\s\S]*?TruePeakDbfs\(f32\)/,
	'normalisation is by true-peak target');
like($render, qr/pub fn normalise\(audio: &mut Audio, rule: Normalise\)/,
	'normalise applies the rule in place');
like($render, qr/one channel-linked linear gain|channel-linked linear gain/,
	'the rule is one channel-linked linear gain');
like($render, qr/let target = target\.min\(0\.0\);/, 'the target is clamped to 0 dBFS');
like($render, qr/fn normalise_pulls_a_sine_to_the_true_peak_target/,
	'a cargo test checks the target');
like($render, qr/fn normalise_never_asks_to_boost_above_full_scale/,
	'and the full-scale clamp');
like($doc, qr/Render queue, format conversion and true-peak meter landed/,
	'the roadmap records the landed slice');
like($doc, qr/The \*\*normalisation rule\*\* is peak normalisation by true peak/,
	'including the normalisation rule');

# --- the render queue -------------------------------------------------------
like($render, qr/pub struct RenderJob \{[\s\S]*?pub input: PathBuf,[\s\S]*?pub output: PathBuf,[\s\S]*?pub target: Format,[\s\S]*?pub normalise: Normalise,/,
	'a render job carries input, output, target format and normalisation');
like($render, qr/pub struct RenderQueue \{/, 'a render queue accepts jobs');
like($render, qr/pub fn push\(&mut self, job: RenderJob\) -> u64/, 'push returns a job id');
like($render, qr/pub fn run_next\(&mut self\)/, 'jobs run one at a time');
like($render, qr/pub fn run_all\(&mut self\)/, 'or drained together');
like($render, qr/pub struct RenderReport \{[\s\S]*?pub true_peak: f32/,
	'a report includes the true peak');
like($render, qr/pub fn encode_wav\(/, 'the queue writes a WAV in the target encoding');
like($render, qr/pub fn decode_wav\(/, 'and reads the source WAV');
like($render, qr/fn the_render_queue_converts_normalises_and_reports_true_peaks/,
	'a cargo test runs a job with conversion, normalisation and a true-peak report');

done_testing();
