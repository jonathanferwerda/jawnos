# tests-for: scripts/engine_tests.pl
# covers:    the engine counterpart of tests_for.pl - a staged/range/working
#            change maps to only the cargo test units its package affects
#            (integration test, lib module filter, or whole crate), a change
#            outside engine/ selects nothing, reverse path dependencies run
#            whole, and the audio (jawn-audio, jawn-synth, jawn-drums) and
#            video (jawn-video) engines are addressed by the same map.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root  = abs_path("$FindBin::Bin/..");
my $host = "$root/engine/crates/jawn-web-host";
my $script = "$root/scripts/engine_tests.pl";

sub run_script {
	my @args = @_;
	my $out = `'$^X' '$script' @args 2>&1`;
	return ($? >> 8, $out);
}

subtest 'a change outside engine selects nothing' => sub {
	my ($code, $out) = run_script('--files', 'docs/roadmap.md', 'public/js/manager/clock.js');
	is($code, 0, 'exits 0');
	like($out, qr/no engine test needs to run for this change/, 'says so plainly');
	unlike($out, qr/selected \d+ engine test/, 'selects no unit');
};

subtest 'a changed integration test selects only that target' => sub {
	my ($code, $out) = run_script('--files', 'engine/crates/jawn-web/tests/a5_five_slices.rs');
	is($code, 0, 'exits 0');
	like($out, qr/selected 1 engine test unit/, 'one unit');
	like($out, qr/jawn-web\s+--test a5_five_slices\b/, 'the integration test target alone');
	unlike($out, qr/--lib/, 'not the lib unit tests');
};

subtest 'a changed src module narrows to a lib filter, nested paths keep modules' => sub {
	my ($code, $out) = run_script('--files', 'engine/crates/jawn-web-leaf/src/audio.rs');
	is($code, 0, 'exits 0');
	like($out, qr/jawn-web-leaf\s+--lib audio\b/, 'one module filter in the leaf crate');

	my ($code2, $out2) = run_script('--files', 'engine/crates/jawn-web-net/src/net/content_encoding.rs');
	is($code2, 0, 'nested path exits 0');
	like($out2, qr/jawn-web-net\s+--lib net::content_encoding\b/, 'the module path is filtered in its own crate');
};

subtest 'manifest, lib root and deleted files run the whole crate' => sub {
	for my $path ('engine/crates/jawn-web-host/src/lib.rs', 'engine/crates/jawn-web/src/gone.rs') {
		my ($code, $out) = run_script('--files', $path);
		is($code, 0, "$path exits 0");
		like($out, qr/jawn-web\s+whole crate/, "$path runs the crate whole");
	}

	my ($code, $out) = run_script('--files', 'engine/Cargo.toml');
	is($code, 0, 'the workspace manifest exits 0');
	like($out, qr/jawn-audio\s+whole crate/, 'the audio engine runs whole');
	like($out, qr/jawn-video\s+whole crate/, 'the video engine runs whole');
};

subtest 'audio and video engines are addressed like jawn-web' => sub {
	my ($code, $out) = run_script('--files', 'engine/crates/jawn-audio-dsp/src/mixer.rs');
	is($code, 0, 'audio DSP source exits 0');
	like($out, qr/jawn-audio-dsp\s+--lib mixer\b/, 'the audio DSP crate narrows to its module');

	my ($code2, $out2) = run_script('--files', 'engine/crates/jawn-video-core/src/sink.rs');
	is($code2, 0, 'video core source exits 0');
	like($out2, qr/jawn-video-core\s+--lib sink\b/, 'the video core crate narrows to its module');

	my ($code3, $out3) = run_script('--files', 'engine/crates/jawn-video/src/serve.rs');
	is($code3, 0, 'video engine source exits 0');
	like($out3, qr/jawn-video\s+--lib serve\b/, 'the video engine narrows to its module');

	my ($code4, $out4) = run_script('--files', 'engine/crates/jawn-synth/src/synth.rs');
	is($code4, 0, 'synth crate source exits 0');
	like($out4, qr/jawn-synth\s+--lib synth\b/, 'the synth crate narrows to its module');
};

subtest 'reverse path dependencies narrow to the files that name the changed module' => sub {
	my ($code, $out) = run_script('--files', 'engine/crates/jawn-ui/src/text.rs');
	is($code, 0, 'exits 0');
	like($out, qr/jawn-ui\s+--lib text\b/, 'jawn-ui narrows to its module');
	like($out, qr/jawn-web-dom\s+--lib canvas\b/, 'jawn-web-dom runs only the modules that name jawn_ui text symbols');
	like($out, qr/jawn-web-dom\s+--lib layout\b/, 'layout names GLYPH_HEIGHT');
	unlike($out, qr/jawn-web\s+whole crate/, 'and jawn-web is not dragged in whole');
	unlike($out, qr/jawn-web-android/, 'jawn-web-android names none of it, so it is skipped');

	my ($code2, $out2) = run_script('--files', 'engine/crates/jawnjs/src/parser.rs');
	is($code2, 0, 'jawnjs exits 0');
	like($out2, qr/jawnjs\s+--lib parser\b/, 'jawnns narrows to its module');
	unlike($out2, qr/jawn-web\s+whole crate/, 'jawn-web is not dragged in whole by a parser change');
	unlike($out2, qr/jawn-web-android/, 'nor jawn-web-android');
};

subtest 'a changed module that no dependent names drags nothing in' => sub {
	my ($code, $out) = run_script('--files', 'engine/crates/jawn-web-net/src/net/content_encoding.rs');
	is($code, 0, 'exits 0');
	like($out, qr/selected 1 engine test unit/, 'just the one module unit');
	like($out, qr/jawn-web-net\s+--lib net::content_encoding\b/, 'jawn-web-net content_encoding only');
	unlike($out, qr/jawn-web-host\s+whole crate/, 'no dependent crate is dragged in whole');
	unlike($out, qr/jawn-web-android/, 'android is not dragged in by a word like `buffer`');
};

subtest 'a sibling module narrows through re-export aliases in the dependents' => sub {
	my ($code, $out) = run_script('--files', 'engine/crates/jawn-web-dom/src/canvas.rs');
	is($code, 0, 'canvas exits 0');
	like($out, qr/jawn-web-dom\s+--lib canvas\b/, 'the changed dom module runs');
	like($out, qr/jawn-web-host\s+--lib page\b/, 'host page names the CanvasHub re-export');
	like($out, qr/jawn-web-shims\s+--lib webgl\b/, 'shims webgl names crate::canvas');
	like($out, qr/jawn-web\s+--test canvas_path2d\b/, 'the facade test that names canvas runs');
	unlike($out, qr/jawn-web-host\s+whole crate/, 'the host crate is not dragged in whole');
	unlike($out, qr/jawn-web\s+whole crate/, 'nor the facade crate');

	my ($code2, $out2) = run_script('--files', 'engine/crates/jawn-web-leaf/src/audio.rs');
	is($code2, 0, 'audio exits 0');
	like($out2, qr/jawn-web-leaf\s+--lib audio\b/, 'the changed leaf module runs');
	like($out2, qr/jawn-web-host\s+--lib page\b/, 'host page names the audio re-export');
	unlike($out2, qr/jawn-web-host\s+whole crate/, 'host is not whole for an audio change');
};

subtest 'a manifest change still runs the dependent whole' => sub {
	my ($code, $out) = run_script('--files', 'engine/crates/jawn-ui/Cargo.toml');
	is($code, 0, 'exits 0');
	like($out, qr/jawn-web\s+whole crate/, 'the manifest links everything, so jawn-web runs whole');
	like($out, qr/jawn-web-android\s+whole crate/, 'and the Android crate too');
};

subtest 'six or more units in one crate collapse into one whole-crate run' => sub {
	my ($code, $out) = run_script(
		'--files',
		'engine/crates/jawn-web-host/src/dom_bindings.rs',
		'engine/crates/jawn-web-host/src/ipc.rs',
		'engine/crates/jawn-web-host/src/modules.rs',
		'engine/crates/jawn-web-host/src/dynamic_assets.rs',
		'engine/crates/jawn-web-host/src/process.rs',
		'engine/crates/jawn-web-host/src/scripts.rs',
	);
	is($code, 0, 'exits 0');
	like($out, qr/jawn-web-host\s+whole crate/, 'collapses to the crate');
	unlike($out, qr/--lib dom_bindings/, 'no per-module filters remain');
};

subtest '--dry-run prints the cargo command; --json is machine-readable' => sub {
	my ($code, $out) = run_script('--files', 'engine/crates/jawn-video/src/serve.rs', '--dry-run');
	is($code, 0, 'dry run exits 0');
	like($out, qr/cargo test --offline --manifest-path \S+engine\/Cargo\.toml -p jawn-video --lib serve/, 'the exact command');
	unlike($out, qr/engine: jawn-video/, 'nothing ran');

	my ($jcode, $jout) = run_script('--files', 'engine/crates/jawn-video/src/serve.rs', '--json');
	is($jcode, 0, 'json exits 0');
	like($jout, qr/^\{"changed":\["engine\/crates\/jawn-video\/src\/serve\.rs"\],"units":\[\{"package":"jawn-video","args":\["--lib","serve"\]/, 'one line: the unit and its args');
	like($jout, qr/,"selected":1,/, 'and the selected count');
};

done_testing();
