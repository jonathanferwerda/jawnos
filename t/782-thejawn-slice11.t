# tests-for: public/js/chunks/assistant/01_conversation.js public/js/manager/help/01_music_speech.js public/js/manager/help/02_converse_coding_wiring.js lib/JawnOS/Controller/manager_help.pm
# covers:    Slice 11 of the personality roadmap: the continuation merge in
#             the Help window's converse loop too, rolling provisional
#             transcription while still listening (snapshots to the listen
#             route, no prosody row for provisionals) driving a variable
#             hangover (1700 / 2600 unfinished / 900 finished), and barge-in
#             recognition on the associate (mic opens early, real words
#             over the tail are noted and stand the scheduled listen down).

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JawnOSTest;

my $root = JawnOSTest::root();
my $converse  = read_file("$root/public/js/chunks/assistant/01_conversation.js");
my $recorder  = read_file("$root/public/js/manager/help/01_music_speech.js");
my $wiring    = read_file("$root/public/js/manager/help/02_converse_coding_wiring.js");
my $help_ctl  = read_file("$root/lib/JawnOS/Controller/manager_help.pm");

# ------------------------------------------------------------------- shape
like($recorder, qr/thejawnQuietLimitMs\(provisional\)/, 'the recorder hangover is variable');
like($recorder, qr/provisional: true/, 'snapshots are marked provisional');
like($recorder, qr/onProvisional/, 'provisional words are handed to the caller');
like($recorder, qr/prov_count < 8/, 'provisional snapshots are capped per clip');
like($wiring, qr/provisional=1/, 'provisional sends ride the listen route flag');
like($wiring, qr/jawnos_help_held_words/, 'the Help converse holds mid-thought segments');
like($wiring, qr/thejawnSpeechIncomplete\(joined\)/, 'the Help merge uses the same judge');
like($wiring, qr/onProvisional: function/, 'the Help composer fills provisionally');
like($converse, qr/onProvisional: function/, 'the associate composer fills provisionally');
like($recorder, qr/function jawnBetterTranscript/, 'a fragmentary final read yields to the rolling words');
like($wiring, qr/jawnBetterTranscript\(said, opts\.liveTranscript\)/, 'the final send keeps the rolling words when the read is a fragment');
like($wiring, qr/opts\.liveTranscript/, 'the recorder hands the final send the words it already showed');
like($recorder, qr/jawn_clip\.provisional = provisional/, 'the rolling words are kept on the clip');
like($help_ctl, qr/\$provisional/, 'the listen route reads the provisional flag');
like($help_ctl, qr/if \(!\$provisional\) \{/, 'a provisional read skips the prosody analysis');
like($help_ctl, qr/\$prosody_only/, 'a pause read can send the clip for prosody alone');
like($help_ctl, qr/if \(\$prosody_only\) \{/, 'a prosody-only clip is not transcribed again');
like($help_ctl, qr/!\$provisional && ref \$r/, 'a provisional never files a prosody row');
like($converse, qr/speaking_until/, 'the associate tracks the speaking window');
like($converse, qr/barged_at/, 'barge-in is stamped on the panel');
like($converse, qr/I heard you/, 'a barge-in is noted in the chat');
like($converse, qr/barged_recently\(\)/, 'the scheduled re-listen stands down after a barge');
like($converse, qr/Math\.min\(1800/, 'the mic opens up to 1.8s before the estimated end');
like($recorder, qr/^function thejawnQuietLimitMs\s*\(/m, 'the quiet-limit helper lives with the speech engine');

# ------------------------------------------------------------- pure helpers
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
function sandboxWith() {
	var s = {
		document: {},
		$: function () {
			return {
				on: function () { return this; },
				attr: function () { return ''; },
				length: 0,
				find: function () { return this; },
				trim: function (t) { return String(t == null ? '' : t).replace(/^\s+|\s+$/g, ''); }
			};
		}
	};
	s.window = s;
	vm.createContext(s);
	return s;
}
var conv = sandboxWith();
try { vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), conv); }
catch (e) { console.log('conversation module did not evaluate: ' + e.message); process.exit(1); }
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }
function eq(got, want, msg) { check(got === want, msg + ': got ' + JSON.stringify(got)); }
eq(typeof conv.thejawnQuietLimitMs, 'function', 'the quiet-limit helper loaded');
eq(conv.thejawnQuietLimitMs(''), 1700, 'no provisional yet waits the standing breath');
eq(conv.thejawnQuietLimitMs(null), 1700, 'null provisional waits the standing breath');
eq(conv.thejawnQuietLimitMs('turn on the lights and'), 2600, 'a still-going sentence gets the long wait');
eq(conv.thejawnQuietLimitMs('turn on the kitchen lights'), 900, 'a finished sentence lets go promptly');
eq(conv.thejawnQuietLimitMs('play some music,'), 2600, 'a trailing comma is still going');
eq(conv.thejawnQuietLimitMs('pause.'), 900, 'a stopped sentence lets go promptly');
eq(conv.jawnBetterTranscript('Q', 'turn on the kitchen lights'),
	'turn on the kitchen lights', 'a lone letter does not replace the rolling words');
eq(conv.jawnBetterTranscript('', 'turn on the kitchen lights'),
	'turn on the kitchen lights', 'a failed final read keeps the rolling words');
eq(conv.jawnBetterTranscript('Play music.', 'play music'),
	'Play music.', 'a real final read is the turn');
eq(conv.jawnTranscriptFragment('Q'), true, 'a lone letter is a fragment');
eq(conv.jawnTranscriptFragment('Thanks for watching'), true, 'a stock silence line is a fragment');
eq(conv.jawnTranscriptFragment('Pause.'), false, 'a one-word command is not a fragment');
if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$root/public/js/manager/help/01_music_speech.js" 2>&1`;
	is($? >> 8, 0, 'the variable hangover follows the provisional words') or diag($out);
	for my $file (qw(public/js/chunks/assistant/01_conversation.js public/js/manager/help/01_music_speech.js public/js/manager/help/02_converse_coding_wiring.js)) {
		my $syn_out = `$node --check "$root/$file" 2>&1`;
		is($? >> 8, 0, 'node --check parses ' . $file) or diag($syn_out);
	}
}
else {
	diag('node is not installed; the JS runtime checks are skipped');
	like($converse, qr/function thejawnQuietLimitMs\s*\(/, 'the module declares the quiet-limit helper');
}

done_testing();
