# tests-for: public/js/universal.js public/js/manager/manager/07_timeshift.js
# tests-for: public/js/chunks/backgroundprinter.js perl/help/topics_apps.pl
# covers:    the canvas-heavy Manager page pauses its appointment poll while the
#            window is unfocused, resumes the chrons/calculator/backdrop watchdog
#            on focus or visibility, and samples the backdrop watchdog every 30 s
#            instead of every 5 s (skipping a hidden page).

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JSON::PP qw(decode_json);
use RepoSource;

my $root = repo_root();
my $universal = read_file("$root/public/js/universal.js");
my $timeshift = read_file("$root/public/js/manager/manager/07_timeshift.js");
my $backdrop = read_file("$root/public/js/chunks/backgroundprinter.js");
my $help = read_file("$root/perl/help/topics_apps.pl");

# --- the painting gate and its resume hook ----------------------------------
like($universal, qr/function jawn_painting_resting\(\) \{/,
	'the repaint gate has one helper');
like($universal, qr/return typeof document !== 'undefined' && typeof document\.hasFocus === 'function' && !document\.hasFocus\(\);/,
	'it treats an unfocused window as resting');
like($universal, qr/window\.addEventListener\('focus', jawn_rest_change\);/,
	'focus resumes the paused repaint');
like($universal, qr/window\.addEventListener\('blur', jawn_rest_change\);/,
	'blur pauses the repaint');
like($universal, qr/document\.addEventListener\('visibilitychange', jawn_rest_change\);/,
	'visibility changes also resume the repaint');
like($universal, qr/if \(typeof backgroundWatchdog == 'function'\) \{ backgroundWatchdog\(\); \}/,
	'resume runs the backdrop watchdog immediately');
like($universal, qr/function jawn_resting\(\) \{\s*\n\s*return document\.hidden/,
	'jawn_resting stays the visibility-only test the websocket expects');

# --- the appointment poll asks the painting gate ----------------------------
like($timeshift, qr/var painting_resting = \(typeof jawn_painting_resting == 'function'\) \? jawn_painting_resting\(\) : jawn_resting\(\);/,
	'the poll reads the painting gate with a safe fallback');
like($timeshift, qr/if \(!painting_resting && clothesLineAtRest\(\)\) \{/,
	'and skips the appointment_viewer round trip while unfocused');

# --- the watchdog is slower and skips a hidden page -------------------------
like($backdrop, qr/backgroundWatchdogTimer = setInterval\(backgroundWatchdog, 30000\);/,
	'the backdrop pixel check runs every 30 s');
like($backdrop, qr/if \(typeof document !== 'undefined' && document\.hidden\) \{ return; \}/,
	'a hidden page skips the watchdog readback');

# --- the Clock help says the view pauses out of focus -----------------------
like($help, qr/and the view pauses that refresh while the JawnOS window is not in front and catches up when you return;/,
	'the Time machine help describes the paused refresh');

# --- the gate transitions, played in a bare context -------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to play the painting gate', 10 unless $node && -x $node;

	my ($fh, $harness) = tempfile(SUFFIX => '.js', UNLINK => 1);
	print $fh <<'JS';
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
function grab(name) {
	const re = new RegExp('function ' + name + '\\([^)]*\\) \\{\\n[\\s\\S]*?\\n\\}');
	const m = src.match(re);
	if (!m) { throw new Error('missing ' + name); }
	return m[0];
}
const fns = ['jawn_painting_resting', 'jawn_paint_resume', 'jawn_rest_change'].map(grab).join('\n');
const body = `
	var hidden = false, fullscreen = false, focused = false;
	var calls = { chron: 0, calculator: 0, watchdog: 0 };
	var document = { hasFocus: function () { return focused; } };
	function jawn_resting() { return hidden || fullscreen; }
	function appointment_chron() { calls.chron++; }
	function calculator() { calls.calculator++; }
	function backgroundWatchdog() { calls.watchdog++; }
	${fns}
	var jawn_was_painting_resting = jawn_painting_resting();
	var r = {};
	r.initial = jawn_painting_resting();
	jawn_rest_change();
	r.unfocused_calls = calls.calculator;
	focused = true; jawn_rest_change();
	r.focus_calls = calls.calculator + ':' + calls.chron + ':' + calls.watchdog;
	jawn_rest_change();
	r.second_focus_calls = calls.calculator;
	focused = false; jawn_rest_change();
	r.blur_calls = calls.calculator;
	hidden = true; focused = true; jawn_rest_change();
	r.hidden_focus_calls = calls.calculator;
	hidden = false; jawn_rest_change();
	r.visible_calls = calls.calculator;
	delete document.hasFocus;
	r.no_api = jawn_painting_resting();
	return JSON.stringify(r);
`;
console.log(new Function(body)());
JS
	close $fh;
	my $out = `$node $harness "$root/public/js/universal.js" 2>&1`;
	my $run = eval { decode_json($out) };
	ok(ref $run eq 'HASH', 'the painting gate harness answered JSON') or diag($out);
	if (ref $run eq 'HASH') {
		ok($run->{'initial'}, 'an unfocused page starts resting');
		is($run->{'unfocused_calls'}, 0, 'a no-op change while unfocused resumes nothing');
		is($run->{'focus_calls'}, '1:1:1', 'focus resumes the clock, calculator and backdrop watchdog once');
		is($run->{'second_focus_calls'}, 1, 'a repeated focus event does not resume again');
		is($run->{'blur_calls'}, 1, 'blur pauses without a resume');
		is($run->{'hidden_focus_calls'}, 1, 'a hidden page stays paused even when focused');
		is($run->{'visible_calls'}, 2, 'showing and focusing resumes the poll again');
		is($run->{'no_api'}, JSON::PP::false, 'a document without hasFocus is treated as focused');
	}
}

# --- the three files parse -------------------------------------------------
SKIP: {
	skip 'node is needed to check the scripts', 3 unless $node && -x $node;
	for my $file (qw(
		public/js/universal.js
		public/js/manager/manager/07_timeshift.js
		public/js/chunks/backgroundprinter.js
	)) {
		my $out = `$node --check "$root/$file" 2>&1`;
		my $status = $?;
		diag($out) if $status != 0;
		is($status, 0, "node --check accepts $file");
	}
}

done_testing();
