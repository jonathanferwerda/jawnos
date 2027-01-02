# tests-for: public/js/manager/soft_keyboard/01_scroll_dictate.js public/js/manager/soft_keyboard/02_ime_input.js public/js/manager/soft_keyboard.js lib/JawnOS/Controller/manager_misc10.pm
# covers:    The soft keyboard's dictation prefers the browser recorder, whose
#            clip carries the audio (and so prosody) and posts to /manager/dictate
#            with the chosen language. When that recorder cannot start it tries
#            the APK's AudioRecord bridge (window.JawnRecorder) next: the bridge
#            posts a base64 segment that becomes a Blob on the same queue, so its
#            clip is punctuated and tagged as the keyboard source too. The
#            phone's text-only recogniser (JawnSpeech) is the last resort. The
#            desktop recorder path is unchanged.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use RepoSource;
use File::Slurp qw(read_file);

# The index reads the first segment plus every part, so this is the composed
# soft keyboard the manager actually serves. The part is read on its own for
# assertions that should not be fooled by another soft-keyboard script.
my $kb   = js_source('public/js/manager/soft_keyboard.js');
my $dict = js_source('public/js/manager/soft_keyboard/01_scroll_dictate.js');
my $root = "$FindBin::Bin/..";

# --- the recorder is tried first ---------------------------------------------
like(
	$dict,
	qr/function softKbDictateRecorderReady\(\) \{\s*return !!\(navigator\.mediaDevices && navigator\.mediaDevices\.getUserMedia && window\.MediaRecorder\);\s*\}/,
	'getUserMedia and MediaRecorder decide whether the recorder can start'
);
like(
	$dict,
	qr/var mode = softKbDictateMicMode\(\);\s*if \(mode === 'native'\) \{\s*if \(softKbDictateNativeReady\(\)\) \{ softKbDictateNativeStart\(\); return; \}\s*if \(softKbDictateRecorderReady\(\)\) \{ jawnDictate\.recorder_tried = true; softKbDictateBrowserStart\(\); return; \}\s*\}\s*else \{\s*if \(softKbDictateRecorderReady\(\)\) \{ jawnDictate\.recorder_tried = true; softKbDictateBrowserStart\(\); return; \}\s*if \(mode !== 'webview' && softKbDictateNativeReady\(\)\) \{ softKbDictateNativeStart\(\); return; \}\s*\}\s*if \(jawnSpeechOemReady\(softKbTranscriptionService\(\)\)\) \{ softKbDictateOemStart\(\); return; \}/,
	'the microphone choice orders native-first, browser-first, then the phone recogniser'
);
like(
	$dict,
	qr/function softKbDictateMicMode\(\) \{[\s\S]*?getAttribute\('data-dictate-mic'\)[\s\S]*?mode === 'webview' \|\| mode === 'native'/,
	'the keyboard reads the microphone choice from its template'
);
like(
	$dict,
	qr/jawnDictate\.oem_tried = false;\s*jawnDictate\.recorder_tried = false;\s*jawnDictate\.native_tried = false;/,
	'each press starts with all three paths available'
);

# --- the clip posts to help/listen with source=keyboard ----------------------
like(
	$dict,
	qr{url: '/manager/dictate\?lang='},
	'the clip is posted to /manager/help/listen with source=keyboard'
);
like($dict, qr/data: item\.blob,/, 'the raw clip is still the request body');
like($dict, qr/contentType: 'application\/octet-stream'/, 'and is still sent as raw bytes');

# --- the returned text keeps the ordinary insertion path ---------------------
like(
	$dict,
	qr/success: function \(r\) \{[\s\S]*?if \(r && r\.text\) \{[\s\S]*?softKbDictationAppend\(item\.target, r\.text\);/,
	'the returned text joins the field through the existing append path'
);
like(
	$dict,
	qr/function softKbDictationAppend\(target, text\) \{[\s\S]*?if \(jawnSoftIme\) \{[\s\S]*?softKbImeSend\(ime_sep \+ text\);[\s\S]*?softKbInsert\(sep \+ text, target, true\);/,
	'text insertion (the input method and an ordinary field) is unchanged'
);

# --- the phone recogniser is the fallback, guarded against a loop ------------
like(
	$dict,
	qr/function softKbDictateFallbackOem\(\) \{\s*if \(softKbDictateMicMode\(\) !== 'webview' && !jawnDictate\.native_tried && softKbDictateNativeReady\(\)\) \{\s*softKbDictateNativeStart\(\);\s*return true;\s*\}\s*if \(jawnDictate\.oem_tried\) \{ return false; \}\s*if \(!jawnSpeechOemReady\(softKbTranscriptionService\(\)\)\) \{ return false; \}\s*softKbDictateOemStart\(\);\s*return true;/,
	'a failed recorder tries the bridge unless the choice is the keyboard window, then the recogniser once'
);
like(
	$dict,
	qr/function softKbDictateUnavailable\(\) \{[\s\S]*?if \(softKbDictateFallbackOem\(\)\) \{ return; \}/,
	'a recorder that cannot start hands the press to the bridge'
);
like(
	$dict,
	qr/\}\)\.catch\(function \(\) \{\s*if \(session != jawnDictate\.session\) \{ return; \}[\s\S]*?if \(softKbDictateFallbackOem\(\)\) \{ return; \}/,
	'a refused microphone hands the press to the bridge'
);
like(
	$dict,
	qr/function softKbDictateOemStart\(\) \{\s*jawnDictate\.oem_tried = true;/,
	'an OEM attempt is marked so the two paths cannot loop'
);
like(
	$dict,
	qr/if \(jawnDictate\.recorder_tried\) \{\s*softKbDictateHint\(softKbLabel\('Dictation is not available in this browser'\)\);\s*return;\s*\}\s*softKbDictateBrowserStart\(\);/,
	'a failed bridge does not hand the press back to the recorder that already failed'
);
like($dict, qr/function jawnSpeechOemReady\(service\) \{[\s\S]*?jawnSpeechOemBridge\(service\)/,
	'the recogniser readiness goes through the service-to-bridge map');
like($dict, qr/service == 'android:oem'/,
	'the OEM branch is still there as the last resort');
like($dict, qr/service == 'android:tinyasr'/,
	'beside the app\'s offline tinyasr service');
like($dict, qr/audio clip for Plat, no punctuation pass and no clip kept/,
	'the recogniser path still records that it returns text only');

# --- the APK's AudioRecord bridge carries a real clip ------------------------
like(
	$dict,
	qr/if \(window\.jawnRecorderState && window\.jawnRecorderSegment\) \{ return; \}/,
	'the two recorder callbacks are installed once, like the recogniser\'s'
);
like(
	$dict,
	qr/function jawnRecorderNativeBytes\(base64\) \{[\s\S]*?window\.atob\([\s\S]*?new Uint8Array\(raw\.length\)/,
	'the segment is decoded from base64 into bytes'
);
like(
	$dict,
	qr/window\.jawnRecorderSegment = function \(base64, mime\) \{[\s\S]*?var type = mime \|\| 'audio\/wav';[\s\S]*?var blob = new Blob\(\[bytes\], \{ type: type \}\);[\s\S]*?jawnDictate\.segments\.push\(\{ blob: blob, target: o\.target, mime: type \}\);[\s\S]*?softKbDictateQueue\(\);/,
	'the native segment becomes a Blob with the started target and queues'
);
like(
	$dict,
	qr/function softKbDictateNativeReady\(\) \{[\s\S]*?window\.JawnRecorder[\s\S]*?typeof window\.JawnRecorder\.available === 'function'[\s\S]*?window\.JawnRecorder\.available\(\)/,
	'the bridge is ready only when the app says it can record'
);

# --- the soft keyboard's Enter is a send where Enter sends -------------------
# The bubble, the chat box and the guide all send on Enter by answering the
# keydown and taking the default; the dock's Enter must reach that handler
# rather than quietly typing a line break into the composer.
my $ime = js_source('public/js/manager/soft_keyboard/02_ime_input.js');
like(
	$ime,
	qr/var press = \$\.Event\('keydown', \{ key: 'Enter', keyCode: 13, which: 13 \}\);\s*\$\(el\)\.trigger\(press\);[\s\S]*?if \(press\.isDefaultPrevented\(\)\) \{ return; \}/,
	'Enter asks the field first, and a handler that takes the default sends without a newline'
);
like(
	$ime,
	qr/if \(press\.isDefaultPrevented\(\)\) \{ return; \}\s*if \(el\.tagName == 'TEXTAREA' \|\| el\.isContentEditable\) \{ softKbInsert\('\\n'\); return; \}/,
	'a field with no Enter handler still gets its ordinary line break'
);
like(
	$ime,
	qr/\$\(el\)\.trigger\(press\);\s*\$\(el\)\.trigger\(\$\.Event\('keyup', \{ key: 'Enter', keyCode: 13, which: 13 \}\)\);/,
	'the keyup follows the keydown so a field that listens on keyup still hears the send'
);
like(
	$dict,
	qr/function softKbDictateNativeStart\(\) \{\s*jawnDictate\.native_tried = true;[\s\S]*?jawnSoftListening = true;[\s\S]*?softKbDictateHint\(softKbLabel\('Listening…'\)\);[\s\S]*?try \{ window\.JawnRecorder\.start\(jawnDictate\.lang\); \}/,
	'the native start marks the attempt, captures a target and calls the bridge'
);
like(
	$dict,
	qr/function softKbDictateNativeStart\(\) \{[\s\S]*?catch \(err\) \{\s*jawnRecorderNative\.owner = null;[\s\S]*?if \(softKbDictateFallbackOem\(\)\) \{ return false; \}/,
	'a bridge that throws hands the press on to the recogniser'
);
like(
	$dict,
	qr/function softKbDictateStop\(\) \{[\s\S]*?softKbDictateNativeStop\(\);\s*softKbDictateCut\(\);/,
	'stopping the keyboard stops the native clip instead of discarding it'
);
like(
	$dict,
	qr/function softKbDictateNativeStop\(\) \{[\s\S]*?window\.JawnRecorder\.stop\(\);/,
	'the native stop asks the app to end the clip so it can post the segment'
);
like(
	$dict,
	qr/onError: function \(\) \{\s*jawnRecorderNative\.owner = null;[\s\S]*?if \(softKbDictateFallbackOem\(\)\) \{ return; \}/,
	'a native error falls through to the recogniser only while it is untried'
);

# --- the composed script carries the preference ------------------------------
like($kb, qr{/manager/dictate\?lang=}, 'the soft keyboard bundle serves the recorder POST');

# --- the dictate action keeps the language/punctuation and adds the clip ------
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_misc10.pm");
my ($act) = $ctrl =~ /(sub action_34739\b.*?)(?=\nsub |\z)/s;
ok(defined $act && length $act, 'the dictate action is defined');
like($act, qr/dictation_punctuate/, 'the dictate action keeps the punctuation pass');
like($act, qr/voice_prosody_wav/, 'and analyzes the clip for prosody');
like($act, qr/prosody_source\s*=>\s*'keyboard'/, 'and tags the keyboard source');
like($act, qr/render_in_subprocess/, 'in the off-request child');

done_testing;
