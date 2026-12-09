# tests-for: public/js/manager/soft_keyboard/01_scroll_dictate.js public/js/manager/soft_keyboard.js lib/JawnOS/Controller/manager_misc10.pm
# covers:    The soft keyboard's dictation used to hand an android:oem role
#            straight to the phone's recogniser, whose result is text only.
#            The IME WebView is the manager's own HTTPS page and grants audio
#            capture, so the recorder is now preferred: its clip carries the
#            audio (and so prosody), posts to /manager/dictate with the chosen
#            language (that action keeps punctuation and tags the keyboard
#            source), and inserts the returned text through the same
#            path as before. The phone recogniser stays the fallback for a
#            WebView where getUserMedia/MediaRecorder cannot start, and the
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
	qr/if \(softKbDictateRecorderReady\(\)\) \{ jawnDictate\.recorder_tried = true; softKbDictateBrowserStart\(\); return; \}\s*if \(jawnSpeechOemReady\(softKbTranscriptionService\(\)\)\) \{ softKbDictateOemStart\(\); return; \}/,
	'the recorder is preferred and the phone recogniser answers only after it'
);
like(
	$dict,
	qr/jawnDictate\.oem_tried = false;\s*jawnDictate\.recorder_tried = false;/,
	'each press starts with both paths available'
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
	qr/function softKbDictateFallbackOem\(\) \{\s*if \(jawnDictate\.oem_tried\) \{ return false; \}\s*if \(!jawnSpeechOemReady\(softKbTranscriptionService\(\)\)\) \{ return false; \}\s*softKbDictateOemStart\(\);/,
	'the phone recogniser is the fallback only when it is present and untried'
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
like($dict, qr/function jawnSpeechOemReady\(service\) \{[\s\S]*?service != 'android:oem'/,
	'the OEM branch is still there as the fallback');
like($dict, qr/audio clip for Plat, no punctuation pass and no clip kept/,
	'the bridge path still records that it returns text only');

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
