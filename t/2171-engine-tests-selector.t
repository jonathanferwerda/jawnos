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
	my ($code, $out) = run_script('--files', 'engine/crates/jawn-web/src/audio.rs');
	is($code, 0, 'exits 0');
	like($out, qr/jawn-web\s+--lib audio\b/, 'one module filter');

	my ($code2, $out2) = run_script('--files', 'engine/crates/jawn-web/src/net/content_encoding.rs');
	is($code2, 0, 'nested path exits 0');
	like($out2, qr/jawn-web\s+--lib net::content_encoding\b/, 'the module path is filtered');
};

subtest 'manifest, lib root and deleted files run the whole crate' => sub {
	for my $path ('engine/crates/jawn-web/src/lib.rs', 'engine/crates/jawn-web/src/gone.rs') {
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
	my ($code, $out) = run_script('--files', 'engine/src/mixer.rs');
	is($code, 0, 'audio engine source exits 0');
	like($out, qr/jawn-audio\s+--lib mixer\b/, 'the audio engine narrows to its module');

	my ($code2, $out2) = run_script('--files', 'engine/crates/jawn-video/src/serve.rs');
	is($code2, 0, 'video engine source exits 0');
	like($out2, qr/jawn-video\s+--lib serve\b/, 'the video engine narrows to its module');

	my ($code3, $out3) = run_script('--files', 'engine/crates/jawn-synth/src/synth.rs');
	is($code3, 0, 'synth crate source exits 0');
	like($out3, qr/jawn-synth\s+--lib synth\b/, 'the synth crate narrows to its module');
};

subtest 'reverse path dependencies run whole' => sub {
	my ($code, $out) = run_script('--files', 'engine/crates/jawn-ui/src/text.rs');
	is($code, 0, 'exits 0');
	like($out, qr/jawn-ui\s+--lib text\b/, 'jawn-ui narrows to its module');
	like($out, qr/jawn-web\s+whole crate/, 'jawn-web runs whole because it links jawn-ui');
	like($out, qr/jawn-web-android\s+whole crate/, 'and jawn-web-android does too');

	my ($code2, $out2) = run_script('--files', 'engine/crates/jawnjs/src/parser.rs');
	is($code2, 0, 'jawnjs exits 0');
	like($out2, qr/jawnjs\s+--lib parser\b/, 'jawnjs narrows to its module');
	like($out2, qr/jawn-web\s+whole crate/, 'jawn-web runs whole because the jawnjs feature links it');
};

subtest 'three or more units in one crate collapse into one whole-crate run' => sub {
	my ($code, $out) = run_script(
		'--files',
		'engine/crates/jawn-web/src/audio.rs',
		'engine/crates/jawn-web/src/canvas.rs',
		'engine/crates/jawn-web/src/media.rs',
	);
	is($code, 0, 'exits 0');
	like($out, qr/jawn-web\s+whole crate/, 'collapses to the crate');
	unlike($out, qr/--lib audio/, 'no per-module filters remain');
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
