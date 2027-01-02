# tests-for: scripts/tinyasr_jni.c scripts/tinyasr_build.pl scripts/app_build.pl android/app/src/main/java/com/jawnos/app/JawnTinyAsr.java android/app/src/main/java/com/jawnos/app/JawnTinyAsrPacks.java android/app/src/main/java/com/jawnos/app/JawnDashboardActivity.java android/app/src/main/java/com/jawnos/app/JawnWebViewActivity.java android/app/src/main/java/com/jawnos/app/JawnAppActivity.java android/app/src/main/java/com/jawnos/app/JawnImeService.java android/app/src/main/java/com/jawnos/app/JawnWebBridges.java android/app/src/main/java/com/jawnos/app/JawnWebBridgeHost.java android/app/src/main/java/com/jawnos/app/JawnCompanionOverlay.java android/app/src/test/java/com/jawnos/app/JawnTinyAsrPacksTest.java android/scripts/t/sensors.t android/JAWNOS.md android/app/src/main/assets/licenses/NOTICE.md
# suite: slots 1
# covers: the tinyasr Android JNI offline dictation slice (job 00001325):
#         the JNI bridge's symbol contract with JawnTinyAsr.java, the
#         --android cross-build and its app_build hook, the app's bridge and
#         dashboard consent wiring, the manager's android:tinyasr client
#         service and Plat row, the page's two-service dispatcher, the help
#         topic and the docs/notice records.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

use JawnOSTest;

my $repo = root();

# ------------------------------------------------------------ the JNI bridge contract
my $jni    = read_file("$repo/scripts/tinyasr_jni.c");
my $bridge = read_file("$repo/android/app/src/main/java/com/jawnos/app/JawnTinyAsr.java");

like($jni, qr/#include "tinyasr\.h"/, 'the JNI bridge includes tinyasr.h');
like($jni, qr/#include <jni\.h>/, 'and jni.h');
like($jni, qr/tinyasr_load_file/, 'it loads the pack and VAD from disk');
like($jni, qr/tinyasr_session_new/, 'it opens a live session');
like($jni, qr/tinyasr_session_push/, 'pushes audio into it');
like($jni, qr/tinyasr_session_finish/, 'finishes it');
like($jni, qr/tinyasr_set_threads/, 'and pins the big cores for its threads');
like($jni, qr/pin_to_big_cores/, 'with the documented affinity helper');
like($jni, qr/32768\.0f/, 'it turns 16-bit PCM into tinyasr\'s float samples');
like($jni, qr/NewString\(/, 'it decodes UTF-8 JSON to UTF-16 Java strings');

my @native = $bridge =~ /\bprivate\s+static\s+native\s+[\w\[\]<>]+\s+(\w+)\s*\(/g;
ok(scalar(@native) >= 8, 'JawnTinyAsr declares the native methods (' . scalar(@native) . ')');
foreach my $name (@native) {
	like($jni, qr/JNIEXPORT\s+\w+\s+JNICALL\s+Java_com_jawnos_app_JawnTinyAsr_\Q$name\E\b/,
		"the C bridge exports Java_com_jawnos_app_JawnTinyAsr_$name for the Java method");
}
like($jni, qr/Java_com_jawnos_app_JawnTinyAsr_nativeSessionPush[^{]*jshortArray/,
	'the push export takes the short[] PCM array');
like($jni, qr/Java_com_jawnos_app_JawnTinyAsr_nativeLoad[^{]*jstring[^{]*jstring[^{]*jstring/,
	'and the load export takes the three model paths');
like($bridge, qr/System\.loadLibrary\("jawn_tinyasr"\)/, 'the Java bridge loads libjawn_tinyasr.so');

# ------------------------------------------------------------ the cross-build
my $builder = read_file("$repo/scripts/tinyasr_build.pl");
like($builder, qr/'android'\s*=>\s*\\\$opt\{'android'\}/, 'the builder accepts --android');
like($builder, qr/'out-dir=s'/, 'and --out-dir');
like($builder, qr/sub build_android/, 'with a cross-build routine');
like($builder, qr/aarch64-linux-android/, 'for the arm64-v8a target the APK ships');
like($builder, qr/'-shared', '-fPIC'/, 'linking the bridge as a shared library');
like($builder, qr/libjawn_tinyasr\.so/, 'named libjawn_tinyasr.so');
like($builder, qr/tinyasr_jni\.c/, 'from scripts/tinyasr_jni.c');
like($builder, qr/--features', 'c-api/, 'with the crate\'s C API feature');

my $bhelp = `$^X '$repo/scripts/tinyasr_build.pl' --help 2>&1`;
is($? >> 8, 0, 'the builder prints its help');
like($bhelp, qr/--android/, 'documenting --android');
like($bhelp, qr/--out-dir/, 'and --out-dir');

my $app_build = read_file("$repo/scripts/app_build.pl");
like($app_build, qr/tinyasr_build\.pl/, 'app_build runs the tinyasr builder');
like($app_build, qr/'--android', '--out-dir'/, 'with --android into the app jniLibs');
like($app_build, qr/--no-tinyasr/, 'and has a --no-tinyasr escape');
like($app_build, qr/libjawn_tinyasr\.so/, 'naming the staged library');

# ------------------------------------------------------------ the app bridge and the dashboard
like($bridge, qr/public final class JawnTinyAsr/, 'JawnTinyAsr is the app bridge class');
like($bridge, qr/window\.jawnSpeechState/, 'it posts the same state callback as JawnSpeech');
like($bridge, qr/window\.jawnSpeechResult/, 'and the same result callback');
like($bridge, qr/window\.jawnTinyAsrState/, 'with an install-progress callback beside them');
like($bridge, qr/AudioRecord\.getMinBufferSize\(RATE, AudioFormat\.CHANNEL_IN_MONO/, 'it records 16 kHz mono PCM16');
like($bridge, qr/Manifest\.permission\.RECORD_AUDIO/, 'asking for the microphone grant');
like($bridge, qr/EOU_SENTENCE = 0\.5/, 'an utterance ends at tinyasr\'s end-of-turn p > 0.5');
like($bridge, qr/"https:\/\/huggingface\.co\/TelegramMessenger\/TinyASR\/resolve\/main\/models\.json"/,
	'the manifest comes from tinyasr\'s models.json');
like($bridge, qr/startsWith\("https:\/\/"\)/, 'only https model URLs are accepted');
like($bridge, qr/new File\(context\.getFilesDir\(\), "tinyasr"\)/, 'models are cached in app-private storage');
like($bridge, qr/"languages", languages/, 'packs.json carries the manager\'s languages map');
like($bridge, qr/installAsync/, 'the dashboard download is a static entry point');

my $packs = read_file("$repo/android/app/src/main/java/com/jawnos/app/JawnTinyAsrPacks.java");
like($packs, qr/public final class JawnTinyAsrPacks/, 'the pure pack helpers are their own class');
like($packs, qr/static String languageCode\(/, 'mapping an Android locale tag to a tinyasr code');
like($packs, qr/Map<String, Resolved> resolve\(/, 'the version <= tinyasr_version() pack rule');
like($packs, qr/languageRowCodes\(/, 'and the one-row-per-language list');
like($packs, qr/static String helperFile\(/, 'the helper file names');
like($packs, qr/static String packIdFromUrl\(/, 'and the pack id from a model URL');

my $packs_test = read_file("$repo/android/app/src/test/java/com/jawnos/app/JawnTinyAsrPacksTest.java");
like($packs_test, qr/JawnTinyAsrPacks\.resolve/, 'the unit test exercises the pack rule');
like($packs_test, qr/JawnTinyAsrPacks\.languageCode\("zh-CN"\)/, 'and the house language variants');

my $sensors = read_file("$repo/android/scripts/t/sensors.t");
like($sensors, qr/JawnTinyAsrPacks\.java/, 'sensors.t compiles the pure pack helper');
like($sensors, qr/JawnTinyAsrPacksTest\.java/, 'and its test');
like($sensors, qr/com\.jawnos\.app\.JawnTinyAsrPacksTest/, 'and runs it with JUnit');

my $dashboard = read_file("$repo/android/app/src/main/java/com/jawnos/app/JawnDashboardActivity.java");
like($dashboard, qr/card\(root, "Dictation"\)/, 'the dashboard has a Dictation card');
like($dashboard, qr/JawnTinyAsrPacks\.HOUSE_LANGUAGES/, 'offering the house languages before a manifest');
like($dashboard, qr/Download offline dictation\?/, 'a download asks for consent first');
like($dashboard, qr/private storage/, 'saying where the models go');
like($dashboard, qr/huggingface\.co/, 'and where they come from');
like($dashboard, qr/JawnTinyAsr\.installAsync\(/, 'then runs the app install');
like($dashboard, qr/JawnTinyAsr\.remove\(/, 'and can remove a language pack');

# every WebView host that gives a page JawnSpeech also gives it JawnTinyAsr
for my $host (qw(JawnWebViewActivity JawnAppActivity JawnImeService JawnWebBridges JawnCompanionOverlay)) {
	my $src = read_file("$repo/android/app/src/main/java/com/jawnos/app/$host.java");
	like($src, qr/JawnTinyAsr/, "$host wires the tinyasr bridge");
}
like(read_file("$repo/android/app/src/main/java/com/jawnos/app/JawnWebBridges.java"),
	qr/bridges\.put\("JawnTinyAsr", new JawnTinyAsr/, 'the native web host maps the bridge object');
like(read_file("$repo/android/app/src/main/java/com/jawnos/app/JawnWebBridgeHost.java"),
	qr/case "JawnTinyAsr": return "JawnTinyAsr";/, 'and the engine bridge host names it');
like(read_file("$repo/android/app/src/main/java/com/jawnos/app/JawnWebViewActivity.java"),
	qr/bridges\.put\("JawnTinyAsr", tinyasr\)/, 'the manager WebView exposes window.JawnTinyAsr');
like(read_file("$repo/android/app/src/main/java/com/jawnos/app/JawnImeService.java"),
	qr/addJavascriptInterface\(tinyasr, "JawnTinyAsr"\)/, 'the keyboard IME exposes it too');

# ------------------------------------------------------------ the manager side
require($repo . '/lib/JawnOS/Domain/Ai.pm');
ok(subs::transcription_service_is_client('android:tinyasr'),
	'android:tinyasr is a client-only service the manager never runs');
ok(subs::transcription_service_is_client('android:oem'), 'and android:oem still is');
ok(!subs::transcription_service_is_client('local:whisper.cpp'), 'a local engine is not client-only');
ok(!subs::transcription_service_is_client('android:other'), 'an unknown android value is not offered');
like(read_file("$repo/lib/JawnOS/Domain/Ai.pm"), qr/\$service eq 'android:oem' \|\| \$service eq 'android:tinyasr'/,
	'the client service list names both phone services');

{
	&subs::setting_setter({ app => 'mail', setting => 'transcription_assistant', value => 'local:whisper.cpp' });
	&subs::setting_setter({ app => 'mail', setting => 'transcription_assistant_fallback', value => '' });
	&subs::setting_setter({ app => 'mail', setting => 'transcription_guide', value => 'android:tinyasr' });
	&subs::setting_setter({ app => 'mail', setting => 'transcription_guide_fallback', value => '' });
	is(subs::transcription_service_for('guide'), 'android:tinyasr',
		'the Guide row resolves to the concrete offline tinyasr service');
	my ($ok, $note) = subs::ai_transcribe_test('android:tinyasr');
	ok($ok, 'the Plat Test accepts the phone service');
	like($note, qr/offline|on the device/, 'and says it runs on the phone, not here');
	&subs::setting_setter({ app => 'mail', setting => 'transcription_guide', value => '' });
}

my $plat = read_file("$repo/templates/configure/plat_setting_list.html.ep");
like($plat, qr/value => 'android:tinyasr'/, 'the Plat panel offers android:tinyasr');
like($plat, qr/<option value="android:tinyasr"/, 'as a selectable option');
like($plat, qr/tinyasr offline · this phone · free/, 'labelled as this phone and free');
like($plat, qr/if \(\$oem_here\) \{[\s\S]*?android:tinyasr/,
	'only on the live phone rows, beside android:oem');

my $kb_js = read_file("$repo/public/js/manager/soft_keyboard/01_scroll_dictate.js");
like($kb_js, qr/function jawnSpeechOemBridge\(service\)/, 'the dictation dispatcher maps a service to a bridge');
like($kb_js, qr/service == 'android:tinyasr'/, 'naming the offline tinyasr service');
like($kb_js, qr/window\.JawnTinyAsr/, 'and reaching window.JawnTinyAsr');
like($kb_js, qr/jawnSpeechOemApi\(jawnSpeechOem\.bridge\)/, 'the stop path uses the bridge that started');

my $help = read_file("$repo/perl/help/topics_functions.pl");
like($help, qr/Android offline dictation \(tinyasr\)/, 'the help topic describes the offline dictation row');
like($help, qr/Dictation card/, 'and where the pack is downloaded');

my $roadmap = read_file("$repo/docs/transcription-roadmap.md");
like($roadmap, qr/Android offline dictation through tinyasr \(job 00001325\)/,
	'the roadmap records the Android slice');
my $voice = read_file("$repo/docs/voice-inputs.md");
like($voice, qr/Phone dictation on the device \(tinyasr/, 'voice-inputs records the flow');
like(read_file("$repo/android/JAWNOS.md"), qr/Offline dictation through tinyasr \(job 00001325/,
	'the app change record lists the delta');
like(read_file("$repo/android/app/src/main/assets/licenses/NOTICE.md"),
	qr/tinyasr \(https:\/\/github\.com\/dkaraush\/tinyasr\) — Apache-2\.0/,
	'the APK notice names tinyasr and its licence');

done_testing();
