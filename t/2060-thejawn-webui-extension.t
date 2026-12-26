# tests-for: public/js/manager/thejawn_companion.js public/js/manager/manager/07_timeshift.js public/js/chunks/assistant.js public/js/chunks/assistant/01_conversation.js templates/manager.html.ep perl/help/topics_apps.pl
# covers:    the WebUI side of the thejawn extension: circle capture with
#            Read/Copy/Screenshot/Translate/Detect chips (no model call on
#            capture), context-aware tap actions, the shared thejawn_bubble
#            thread with cross-device load, and the Guide panel's Back to
#            bubble control (restoring a circle capture instead of statements).

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use JawnOSTest;

my $root = JawnOSTest::root();
my $companion = js_source('public/js/manager/thejawn_companion.js');
my $timeshift = read_file("$root/public/js/manager/manager/07_timeshift.js");
my $assistant = read_file("$root/public/js/chunks/assistant.js");
my $converse  = read_file("$root/public/js/chunks/assistant/01_conversation.js");
my $manager_ep = read_file("$root/templates/manager.html.ep");
my $topic = read_file("$root/perl/help/topics_apps.pl");

# ------------------------------------------------------------------- circle capture
like($companion, qr/op:\s*'capture'/, 'the circle look posts op=capture first');
like($companion, qr/thejawnBubbleCapture = capture/, 'the capture is kept in memory');
like($companion, qr/origin:\s*'circle'/, 'the capture names its circle origin');
like($companion, qr/thejawnBubbleOrigin = 'circle'/, 'the bubble is marked as a circle capture');
like($companion, qr/function thejawnBubbleCaptureActive\s*\(/, 'capture mode has a guard');
like($companion, qr/if \(thejawnBubbleCaptureActive\(\)\) \{ disposition = 'hold'; \}/, 'the poll does not replace a capture bubble');
like($companion, qr/function thejawnBubbleCaptureAction\s*\(/, 'the capture action dispatcher exists');
like($companion, qr/op !== 'detect' && op !== 'read' && op !== 'translate'/, 'the capture actions keep detect, read and translate');
like($companion, qr/op === 'read' && r\.speak/, 'Read speaks only when the server allows it');
like($companion, qr/function thejawnBubbleSpeak\s*\(/, 'the shared house speech helper exists');
like($companion, qr{/manager/assistant/say}, 'house speech falls back to the say route');
like($companion, qr/function thejawnBubbleCopyCapture\s*\(/, 'Copy handles text and image captures');
like($companion, qr/navigator\.clipboard\.writeText/, 'text Copy uses the clipboard API');
like($companion, qr/ClipboardItem\(\{ 'image\/png': blob \}\)/, 'image Copy writes a PNG ClipboardItem');
like($companion, qr/canvas\.toBlob\(finish, 'image\/png'\)/, 'an image capture is converted to PNG through a canvas');
like($companion, qr/document\.execCommand\('copy'\)/, 'text Copy falls back to execCommand');
like($companion, qr{url: '/manager/thejawn/apps/suggest'}, 'Screenshot asks the app suggestion route');
like($companion, qr{url: '/manager/thejawn/capture/save'}, 'Screenshot saves through the capture route');
like($companion, qr/function thejawnBubbleScreenshotSave\s*\(/, 'the screenshot save helper exists');
like($companion, qr/No picture to save\./, 'a text capture with no picture says so');
like($companion, qr/Saved to/, 'a saved screenshot says where it went');
like($companion, qr/Camera/, 'an unnamed screenshot lands in Camera');
like($companion, qr/thejawn_screenshot_save/, 'the chooser has a Save button');
like($companion, qr/thejawn_screenshot_cancel/, 'the chooser has a Cancel button');

# ------------------------------------------------------------------- context-aware tap
like($companion, qr/function thejawnBubbleContextFetch\s*\(/, 'the tap asks for context');
like($companion, qr{url: '/manager/thejawn/context'}, 'the context route is posted');
like($companion, qr/context: JSON\.stringify\(ctx\)/, 'the context rides as JSON');
like($companion, qr/helpContextNow/, 'the context starts from the Help context');
like($companion, qr/\.web_browser_iframe/, 'the web iframe address is read');
like($companion, qr/\[id\^="browser_"\]/, 'a browser iframe address is read');
like($companion, qr/window\.getSelection\(\)\.toString\(\)/, 'the current selection is read');
like($companion, qr/thejawnCompanionCharacterId\(\)/, 'the active character rides the context');
like($companion, qr{url: '/manager/thejawn/context/act'}, 'context actions post to the act route');
like($companion, qr/op === 'reconcile'/, 'reconcile is a context action');
like($companion, qr/op !== 'save_transcript'/, 'save_transcript is a context action');
like($companion, qr/op !== 'save_selection'/, 'save_selection is a context action');
like($companion, qr/op === 'translate_selection'/, 'translate_selection is a context action');
like($companion, qr/op === 'read_selection'/, 'read_selection is a context action');
like($companion, qr/op === 'web_measure'/, 'web_measure is a context action');
like($companion, qr/op === 'web_save'/, 'web_save is a context action');
like($companion, qr/#web_measure_toggle/, 'web_measure triggers the existing measure picker');
like($companion, qr{url: '/manager/note_save'}, 'web_save saves selected text to Notes');
like($companion, qr/window\.jawnosWebMeasureOpen\(\{/, 'the bubble asks the manager page to open the web measure picker');
like($companion, qr/url: String\(action\.url \|\| ctx\.url \|\| ''\)/, 'the measure opener receives the context URL');
like($companion, qr/status === 'opening'/, 'the bubble says it is opening a site');
like($timeshift, qr/function jawnosWebMeasureOpen\s*\(/, 'the manager page declares the web measure opener');
like($timeshift, qr/window\.jawnosWebMeasureOpen = jawnosWebMeasureOpen/, 'the measure opener is exposed to the native WebView');
like($timeshift, qr/windowRestorer\(win\.attr\('timestamp'\), 'web'\)/, 'a hidden web window is restored before measuring');
like($timeshift, qr/pressWindow\(win\)/, 'the web window is raised to the front');
like($timeshift, qr/if \(!toggle\.length \|\| !toggle\.attr\('uuid'\) \|\| !toggle\.attr\('app'\)\) \{ return 'no_site'; \}/, 'a missing website reports no_site');
like($timeshift, qr/toggle\.trigger\('click'\);\s*return 'clicked';/, 'the real measure toggle is clicked');
like($timeshift, qr/function jawnosWebMeasureOpenSite\s*\(/, 'a missing Web window can be opened from the site URL');
like($timeshift, qr{url: '/manager/website_get'}, 'the opener fetches the site in a real Web window');
like($timeshift, qr/function jawnosWebMeasureBindSite\s*\(/, 'the new Web window binds the measure picker');
like($timeshift, qr/window\.jawnosWebMeasureOpening = key/, 'a site fetch is not started twice');
like($companion, qr/thejawnSuggestionsApply\(r\.suggestions\)/, 'reconcile suggestions join the companion suggestions');
like($companion, qr/function thejawnBubbleThreadMerge\s*\(/, 'the shared thread merge helper exists');
like($companion, qr/function thejawnBubbleThreadLoad\s*\(/, 'the bubble loads the shared thread');
like($companion, qr{url: '/manager/thejawn/thread'}, 'the thread route is called');
like($assistant, qr/function assistantGuideCharacter\s*\(/, 'the associate resolves the shared character');
like($assistant, qr/ctx\.character = String\(guide_character\)/, 'the associate sends the character with its turns');
like($assistant, qr/assistantThreadReplay\(panel, assistantConversation\(panel\)\)/, 'opening an unloaded associate reads the shared history');
like($converse, qr/request\.character = String\(character\)/, 'the shared thread fetch names the character');
like($converse, qr/'\/manager\/agents\/thread', request,/, 'the thread replay sends the character with the request');
like($companion, qr/limit: 6/, 'the bubble loads the last six turns');
like($companion, qr/thejawnBubbleThreadApply\(turns\)/, 'the loaded turns are applied to the bubble');
like($companion, qr/function thejawnBubbleFromPanel\s*\(/, 'the panel can return to the bubble');
like($companion, qr/thejawnBubbleOrigin === 'circle' && \(thejawnBubbleCapture \|\| thejawnBubbleLoading\)/, 'returning to a circle capture restores it');

# ------------------------------------------------------------------- template UI
like($manager_ep, qr/class="thejawn_bubble_capture"/, 'the bubble carries the capture action row');
like($manager_ep, qr/class="thejawn_capture_read"/, 'the bubble carries Read');
like($manager_ep, qr/class="thejawn_capture_copy"/, 'the bubble carries Copy');
like($manager_ep, qr/class="thejawn_capture_screenshot"/, 'the bubble carries Screenshot');
like($manager_ep, qr/class="thejawn_capture_translate"/, 'the bubble carries Translate');
like($manager_ep, qr/class="thejawn_capture_detect"/, 'the bubble carries Detect');
like($manager_ep, qr/class="thejawn_bubble_context"/, 'the bubble carries the context row');
like($manager_ep, qr/class="thejawn_bubble_screenshot"/, 'the bubble carries the screenshot chooser');
like($manager_ep, qr/class="thejawn_screenshot_suggestions"/, 'the chooser carries the suggestion list');
like($manager_ep, qr/class="thejawn_bubble_status"/, 'the bubble carries a polite status line');
like($manager_ep, qr/assistant_to_bubble/, 'the Guide panel header carries a Back to bubble control');
like($manager_ep, qr/Back to bubble/, 'the control names Back to bubble');
like($manager_ep, qr/<%= &subs::ui\('Read'\) %>/, 'Read is translated');
like($manager_ep, qr/<%= &subs::ui\('Copy'\) %>/, 'Copy is translated');
like($manager_ep, qr/<%= &subs::ui\('Screenshot'\) %>/, 'Screenshot is translated');
like($manager_ep, qr/<%= &subs::ui\('Translate'\) %>/, 'Translate is translated');
like($manager_ep, qr/<%= &subs::ui\('Detect'\) %>/, 'Detect is translated');

# ------------------------------------------------------------------- panel chunk
like($assistant, qr/function assistantToBubbleSync\s*\(/, 'the panel syncs the Back to bubble control');
like($assistant, qr/function assistantToBubbleClick\s*\(/, 'the Back to bubble handler exists');
like($assistant, qr/conversation'\) \|\| ''\) === 'thejawn_bubble'/, 'the control is shown for the shared bubble thread');
like($assistant, qr/ctx\.on\(document, 'click', '\.assistant_to_bubble', assistantToBubbleClick\)/, 'the control is bound');
like($assistant, qr/thejawnBubbleFromPanel\(thread\)/, 'the handler hands the live panel thread to the bubble');
like($assistant, qr/assistantThreadSave\(panel\)/, 'the live thread is saved before returning');
like($converse, qr/assistantToBubbleSync\(panel\)/, 'a fresh conversation hides the control');
like($converse, qr/\.assistant_to_bubble/, 'the drag cancel list keeps the control pressable');

# ------------------------------------------------------------------- help topic
like($topic, qr/Read, Copy, Screenshot, Translate and Detect/, 'the topic names the circle options');
like($topic, qr/save the picture to Camera/, 'the topic explains unnamed screenshots');
like($topic, qr/Reconcile for a ledger app such as Libro/, 'the topic names the ledger tap action');
like($topic, qr/Save this conversation for a transcript app such as Messenger/, 'the topic names the transcript tap action');
like($topic, qr/Use data as a measure or Save this data for a website/, 'the topic names the website tap actions');
like($topic, qr/Back to bubble/, 'the topic explains the panel return control');
like($topic, qr/thejawn_bubble conversation across devices/, 'the topic explains the shared cross-device conversation');

# ------------------------------------------------------------------- runtime helpers
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $check = <<'JS';
var fs = require('fs'), vm = require('vm');
var sandbox = {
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
sandbox.window = sandbox;
vm.createContext(sandbox);
try {
	vm.runInContext(fs.readFileSync(process.argv[2], 'utf8'), sandbox);
} catch (e) {
	console.log('the companion did not evaluate: ' + e.message);
	process.exit(1);
}
var bad = [];
function check(cond, msg) { if (!cond) { bad.push(msg); } }
function eq(got, want, msg) { check(got === want, msg + ': got ' + JSON.stringify(got)); }

var merge = sandbox.thejawnBubbleThreadMerge;
check(typeof merge === 'function', 'the thread merge helper loaded');
var remote = [
	{ role: 'user', content: 'old q' }, { role: 'assistant', content: 'old a' },
	{ role: 'user', content: 'new q' }, { role: 'assistant', content: 'new a' }
];
eq(merge([], remote).length, 4, 'an empty local thread takes the archive turns');
eq(merge(remote, []).length, 4, 'an empty archive keeps the local thread');
var localPair = [ { role: 'user', content: 'new q' }, { role: 'assistant', content: 'new a' } ];
eq(merge(localPair, remote).length, 4, 'a longer archive extends the same last pair');
eq(merge(remote, localPair).length, 4, 'a shorter archive does not replace the local thread');
var localNewer = remote.concat([ { role: 'user', content: 'later q' } ]);
eq(merge(localNewer, remote).length, 5, 'a local turn ahead of the archive stays');
eq(merge(localNewer, [{ role: 'user', content: 'laptop q' }])[0].content, 'laptop q',
	'a newer archive from another device wins');

sandbox.thejawnBubbleCapture = { kind: 'text', text: 'hello', shape: 'circle' };
var ptext = sandbox.thejawnBubbleCapturePayload('detect');
eq(ptext.op, 'detect', 'the payload names the operation');
eq(ptext.text, 'hello', 'a text capture sends text');
eq(ptext.shape, 'circle', 'the capture shape rides along');
check(!ptext.image, 'a text capture sends no image');
sandbox.thejawnBubbleCapture = { kind: 'image', image: { mime: 'image/webp', data: 'AAAA' }, shape: 'square' };
var pimg = sandbox.thejawnBubbleCapturePayload('read');
eq(pimg.image, 'data:image/webp;base64,AAAA', 'an image capture sends a data URI');
eq(pimg.shape, 'square', 'an image capture keeps its shape');
check(!pimg.text, 'an image capture sends no text');
eq(sandbox.thejawnBubbleCapturePayload('translate').op, 'translate', 'translate uses the same capture payload');

sandbox.thejawnBubbleOrigin = 'circle';
sandbox.thejawnBubbleLoading = true;
sandbox.thejawnBubbleCapture = null;
eq(sandbox.thejawnBubbleCaptureActive(), true, 'a capture in flight owns the bubble');
sandbox.thejawnBubbleLoading = false;
sandbox.thejawnBubbleCapture = { kind: 'text', text: 'x' };
eq(sandbox.thejawnBubbleCaptureActive(), true, 'a captured shape owns the bubble');
sandbox.thejawnBubbleOrigin = '';
eq(sandbox.thejawnBubbleCaptureActive(), false, 'an ordinary bubble is not a capture');

if (bad.length) { console.log(bad.join('\n')); process.exit(1); }
console.log('ok');
JS
	my ($ch, $checker) = tempfile(SUFFIX => '.js', UNLINK => 1);
	my ($cf, $compfile) = tempfile(SUFFIX => '.js', UNLINK => 1); print $cf $companion; close $cf;
	print $ch $check;
	close $ch;
	my $out = `$node "$checker" "$compfile" 2>&1`;
	is($? >> 8, 0, 'the capture and thread helpers behave') or diag($out);
	for my $rel (qw(public/js/manager/thejawn_companion.js public/js/chunks/assistant.js public/js/chunks/assistant/01_conversation.js)) {
		my $syn = `$node --check "$root/$rel" 2>&1`;
		is($? >> 8, 0, "node --check parses $rel") or diag($syn);
	}
}
else {
	diag('node is not installed; the JS runtime checks are skipped');
	like($companion, qr/function thejawnBubbleThreadMerge\s*\(/, 'the companion declares the thread merge helper');
}

done_testing();
