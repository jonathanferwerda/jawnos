# tests-for: lib/JawnOS/Domain/Voice.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_sound.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_sound.pm perl/help.pl perl/help/topics_features.pl docs/voice-inputs.md templates/apps/sound.html.ep templates/manager.html.ep templates/persona/face.html.ep templates/persona/face_semi_realistic.html.ep public/js/manager/sound.js public/js/manager/taskbar_sound.js public/js/manager/thejawn_companion.js public/js/manager/persona_face.js public/js/manager/windows/02_fit.js public/css/manager.css desktop/jawnos_desktop/voice.py desktop/jawnos_desktop/widget.py desktop/jawnos_desktop/pointer.py desktop/jawnos_desktop/placement.py desktop/jawnos_desktop/companion.py desktop/jawnos_desktop/voice_service.py desktop/jawnos_desktop/session.py desktop/jawnos_desktop/qt_shell.py desktop/jawnos_desktop/gtk_panel.py desktop/install.sh desktop/README.md
# covers:    the wake word in Sound - its one settings/state pair, the route,
#            the window's dropdown and the taskbar's row

use strict;
use warnings;

use FindBin;
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Test::More;

use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

my $root = "$FindBin::Bin/..";

my $tmp = tempdir(CLEANUP => 1);
local $ENV{XDG_CONFIG_HOME} = "$tmp/config";
local $ENV{XDG_STATE_HOME} = "$tmp/state";
local $ENV{JAWNOS_WAKEWORD} = "$tmp/jawnos-wakeword";

require JawnOS::Domain::Voice;
require './perl/help.pl';

is(JawnOS::Domain::Voice::voice_settings()->{only_me}, 0, 'the only-me gate starts off');
my $saved = JawnOS::Domain::Voice::voice_save({
	mode => 'vad',
	input => 'engine',
	cutoff => 0.4,
	duck => 0,
	filter_machine => 0,
	only_me => 1,
});
ok($saved->{ok}, 'the settings save');
is($saved->{settings}{mode}, 'vad', 'the mode is stored');
is($saved->{settings}{input}, 'engine', 'the engine input is stored');
is($saved->{settings}{cutoff}, 0.4, 'the cutoff is stored');
is($saved->{settings}{duck}, 0, 'the ducking choice is stored');
is($saved->{settings}{filter_machine}, 0, 'the machine-audio filter choice is stored');
is($saved->{settings}{only_me}, 1, 'the only-me gate choice is stored');
my $mode = (stat(JawnOS::Domain::Voice::voice_settings_path()))[2] & 07777;
is(sprintf('%o', $mode), '600', 'the settings file is private');

# Adaptive hands the face between the page and the native overlay. The
# overlay reports its spot here; the page reads it back on the wake reading
# so the one Jawn keeps one place.
my $spot_saved = JawnOS::Domain::Voice::voice_companion_spot_save({
	left => 640, top => 520, surface => 'adaptive',
});
ok($spot_saved->{ok}, 'the widget can report the face spot');
my $spot = JawnOS::Domain::Voice::voice_companion_spot_read();
is($spot->{left}, 640, 'the reported left is kept');
is($spot->{top}, 520, 'the reported top is kept');
is($spot->{surface}, 'adaptive', 'the surface it was reported for is kept');
ok(($spot->{at} || 0) > 1_700_000_000_000, 'the stamp is in milliseconds for the page to order');
my $spot_bad = JawnOS::Domain::Voice::voice_companion_spot_save({ left => 'middle', top => 20 });
ok(!$spot_bad->{ok}, 'a spot that is not a position is refused');
my $spot_mode = (stat(JawnOS::Domain::Voice::voice_companion_spot_path()))[2] & 07777;
is(sprintf('%o', $spot_mode), '600', 'the spot file is private');

my $status = JawnOS::Domain::Voice::voice_status({
	inputs => [ { id => 'mic0', name => 'Built-in Mic' } ],
});
ok($status->{ok}, 'the reading answers');
ok($status->{enabled}, 'the mode turns the listener on');
is($status->{mode_label}, 'Any speech', 'the dropdown label is the house label');
is($status->{filter_machine}, 0, 'the reading carries the machine-audio filter choice');
is($status->{only_me}, 1, 'the reading carries the only-me gate choice');
is(scalar(@{ $status->{modes} }), 4, 'four wake choices');
my @values = map { $_->{value} } @{ $status->{modes} };
is_deeply(\@values, [qw(off hey_jawn jawn_do vad)], 'off, Hey Jawn, Jawn Do, any speech');
my @inputs = map { $_->{value} } @{ $status->{inputs} };
is_deeply(\@inputs, ['', 'engine', 'mic0'], 'default, engine input, then the devices');
is_deeply($status->{widget_spot},
	{ left => 640, top => 520, at => $spot->{at}, surface => 'adaptive' },
	'the wake reading carries the overlay spot to the page');
JawnOS::Domain::Voice::voice_companion_spot_save({
	left => 10, top => 20, at => 1_800_000_000_123,
});
is(JawnOS::Domain::Voice::voice_companion_spot_read()->{at}, 1_800_000_000_123,
	'a reporter that knows when it moved keeps its stamp');

# The newest report wins, and a manual drop keeps its kind so an avoidance
# step never becomes the page's pin.
JawnOS::Domain::Voice::voice_companion_spot_save({
	left => 100, top => 200, surface => 'adaptive',
	at => 1_800_000_000_200, manual => 1,
});
is(JawnOS::Domain::Voice::voice_companion_spot_read()->{manual}, 1,
	'a manual drop is marked as such');
JawnOS::Domain::Voice::voice_companion_spot_save({
	left => 110, top => 210, surface => 'adaptive',
	at => 1_800_000_000_100, manual => 0,
});
my $spot_kept = JawnOS::Domain::Voice::voice_companion_spot_read();
is($spot_kept->{left}, 100, 'an older report does not roll the spot back');
is($spot_kept->{manual}, 1, 'nor drop its manual kind');
JawnOS::Domain::Voice::voice_companion_spot_save({
	left => 120, top => 230, surface => 'adaptive',
	at => 1_800_000_000_300, manual => 0,
});
is_deeply(JawnOS::Domain::Voice::voice_companion_spot_read(),
	{ left => 120, top => 230, at => 1_800_000_000_300,
	  surface => 'adaptive', manual => 0 },
	'an avoidance step is stored as automatic');

# An unchanged layout is not rewritten: the widget watches the file with
# inotify, so a heartbeat that only bumps the report clock must not wake it.
my $layout_path = JawnOS::Domain::Voice::voice_widget_layout_path();
ok(JawnOS::Domain::Voice::voice_widget_layout_save({
	at => 1000, status => 'calm', controls => [], spots => { at => 5 },
}), 'the page layout saves');
utime(1000000000, 1000000000, $layout_path) or die "utime: $!";
ok(JawnOS::Domain::Voice::voice_widget_layout_save({
	at => 2000, status => 'calm', controls => [], spots => { at => 5 },
}), 'an unchanged layout reports saved');
is((stat($layout_path))[9], 1000000000,
	'an unchanged layout is not rewritten (the widget watches the file)');
isnt(JawnOS::Domain::Voice::voice_widget_layout_beat_read(), 0,
	'even an unchanged report refreshes the separate page heartbeat file');
ok(JawnOS::Domain::Voice::voice_widget_layout_save({
	at => 2000, status => 'calm', controls => [], spots => { at => 6 },
}), 'a new page spot stamp saves');
isnt((stat($layout_path))[9], 1000000000,
	'a changed nested stamp is rewritten for the widget');
is(JawnOS::Domain::Voice::voice_widget_layout_read()->{spots}{at}, 6,
	'and the new spot stamp is kept');

# The control path talks to the desktop's own CLI. A fake records the two
# words instead of starting a listener or a service on the test box.
my $cli_log = "$tmp/cli.log";
my $cli = "$tmp/jawnosctl";
open my $cli_fh, '>', $cli or die $!;
print {$cli_fh} "#!/bin/sh\nprintf '%s\\n' \"\$*\" >> '$cli_log'\nexit 0\n";
close $cli_fh;
chmod 0755, $cli;
local $ENV{JAWNOSCTL} = $cli;
open my $helper_fh, '>', "$tmp/jawnos-wakeword" or die $!;
print {$helper_fh} "#!/bin/sh\nexit 0\n";
close $helper_fh;
chmod 0755, "$tmp/jawnos-wakeword";
my $enabled = JawnOS::Domain::Voice::voice_control('enable', { mode => 'hey_jawn' });
ok($enabled->{ok}, 'enable starts the listener through the CLI');
ok(JawnOS::Domain::Voice::voice_settings()->{enabled}, 'and leaves it enabled');
my $disabled = JawnOS::Domain::Voice::voice_control('disable', {});
ok($disabled->{ok}, 'disable stops it');
ok(!JawnOS::Domain::Voice::voice_settings()->{enabled}, 'and leaves it off');
my $logged = do { open my $fh, '<', $cli_log or die $!; local $/; <$fh> };
like($logged, qr/voice enable/, 'the CLI was asked to enable');
like($logged, qr/voice disable/, 'the CLI was asked to disable');

# "Stop the wake word" keeps listening without the phrase; "start/resume the
# wake word" requires it again, and "stop listening" turns the listener off.
my $vad = JawnOS::Domain::Voice::voice_control('enable', { mode => 'vad' });
ok($vad->{ok}, 'the any-speech mode is saved and started');
is(JawnOS::Domain::Voice::voice_settings()->{mode}, 'vad', 'stored as any speech');
my $wake_again = JawnOS::Domain::Voice::voice_control('enable', { mode => 'hey_jawn' });
ok($wake_again->{ok}, 'resuming the wake word saves');
is(JawnOS::Domain::Voice::voice_settings()->{mode}, 'hey_jawn', 'and requires the phrase again');
for my $q ('stop the wake word', 'Hey, Jon. Stop the wake word.', 'turn off the wake word',
		'stop saying hey jawn', 'no wake word', 'stop requiring the wake phrase') {
	my $plan = help::wake_word_plan($q);
	is(ref $plan, 'HASH', "plan for stop wake word: $q");
	is($plan && $plan->{mode}, 'vad', "it switches to any speech: $q");
}
for my $q ('start the wake word', 'resume the wake word', 'turn the wake word back on',
		'enable the wake phrase', 'start listening for hey jawn') {
	my $plan = help::wake_word_plan($q);
	is(ref $plan, 'HASH', "plan for start wake word: $q");
	is($plan && $plan->{mode}, 'hey_jawn', "it requires the phrase again: $q");
}
for my $q ('stop listening', 'turn off the wake listener', 'turn listening off') {
	my $plan = help::wake_word_plan($q);
	is(ref $plan, 'HASH', "plan for stop listening: $q");
	is($plan && $plan->{mode}, 'off', "it turns the listener off: $q");
}
ok(!defined help::wake_word_plan("what's the weather?"), 'an ordinary question is not a wake plan');
ok(!defined help::wake_word_plan('stop the music'), 'stopping the music is not a wake plan');
ok(!defined help::guide_intent_plan('stop the wake word', app => ''),
	'the generic intent chain leaves wake control to its own handler');

# The state file the listener writes is what the window reads back.
my $state_path = JawnOS::Domain::Voice::voice_state_path();
make_path("$tmp/state/jawnos");
open my $state_fh, '>', $state_path or die $!;
print {$state_fh} '{"running":0,"enabled":1,"gate_ready":0,"last_heard":"hello there","speaking":1,"engine":{"ok":1,"patching":1,"input":"alsa_input.usb-Mic"},"updated":1}';
close $state_fh;
my $heard = JawnOS::Domain::Voice::voice_status({ inputs => [ { id => 'mic0', name => 'Built-in Mic' } ] });
is($heard->{last_heard}, 'hello there', 'the last heard line rides the reading');
is($heard->{engine}{input}, 'alsa_input.usb-Mic', 'the engine input rides the reading');
is($heard->{speaking}, 1, 'the listener\'s speaking flag rides the reading');
is($heard->{failed}, 0, 'no error means the ring is not red');
open $state_fh, '>', $state_path or die $!;
print {$state_fh} '{"running":1,"enabled":1,"gate_ready":1,"error":"I did not hear anything.","error_at":' . time() . '}';
close $state_fh;
is(JawnOS::Domain::Voice::voice_status({ inputs => [] })->{failed}, 1,
	'a fresh failed listen asks for the red ring');
open $state_fh, '>', $state_path or die $!;
print {$state_fh} '{"running":1,"enabled":1,"gate_ready":1,"error":"I did not hear anything.","error_at":' . (time() - 60) . '}';
close $state_fh;
is(JawnOS::Domain::Voice::voice_status({ inputs => [] })->{failed}, 0,
	'the red ring settles back after a few seconds');

my $off = JawnOS::Domain::Voice::voice_save({ mode => 'off' });
ok($off->{ok}, 'off saves');
ok(!$off->{settings}{enabled}, 'off disables the listener');
my $bad = JawnOS::Domain::Voice::voice_save({ cutoff => 2 });
ok(!$bad->{ok}, 'a cutoff above one is refused');

# The per-device preference the arbiter applies when several listeners hear
# the same wake phrase; automatic is the default and is kept across a save.
my $prefs = JawnOS::Domain::Voice::voice_save({ preference => 'prefer' });
ok($prefs->{ok}, 'the preference saves');
is($prefs->{settings}{preference}, 'prefer', 'the prefer choice is stored');
my $pref_bad = JawnOS::Domain::Voice::voice_save({ preference => 'always' });
ok(!$pref_bad->{ok}, 'an unknown preference is refused');
is(JawnOS::Domain::Voice::voice_settings()->{preference}, 'prefer',
	'a refused save leaves the stored preference alone');
my $auto = JawnOS::Domain::Voice::voice_save({ preference => 'auto' });
ok($auto->{ok}, 'automatic saves');
is($auto->{settings}{preference}, 'auto', 'and is the stored choice');

my $routes = do { open my $fh, '<', "$root/lib/JawnOS/Routes/manager_sound.pm" or die $!; local $/; <$fh> };
like($routes, qr{/manager/sound/wake}, 'the wake route is registered');
like($routes, qr{/manager/sound/wake/notice}, 'the notice route is registered');
my $controller = do { open my $fh, '<', "$root/lib/JawnOS/Controller/manager_sound.pm" or die $!; local $/; <$fh> };
like($controller, qr{sub action_53050}, 'the reading route');
like($controller, qr{sub action_53051}, 'the write route');
like($controller, qr{sub action_53052}, 'the notice route');
like($controller, qr{JawnOS::Domain::Voice::voice_status}, 'the reading is carried in sound_status');
my ($wake_action) = $controller =~ /sub action_53050 \{(.*?)\n\}/s;
ok(defined $wake_action && length $wake_action, 'the wake reading action is found');
like($wake_action, qr/voice_status\(\{ inputs => \[\] \}\)/, 'the poll asks voice_status without enumerating devices');
unlike($wake_action, qr/sound_reading\(\)/, 'the two-second poll does not build the whole sound reading');

my $template = do { open my $fh, '<', "$root/templates/apps/sound.html.ep" or die $!; local $/; <$fh> };
like($template, qr{id="sound_section_voice"}, 'the Voice section');
like($template, qr{id="sound_wake_mode"}, 'the wake-word dropdown');
like($template, qr{id="sound_wake_input"}, 'the microphone dropdown');
like($template, qr{id="sound_wake_duck"}, 'the ducking switch');
like($template, qr{id="sound_wake_filter_machine"}, 'the machine-audio filter switch');
like($template, qr{id="sound_wake_preference"}, 'the per-device preference dropdown');
like($template, qr{id="sound_wake_only_me"}, 'the only-me gate switch beside the wake word');
like($template, qr{Only answer when it\\'s me}, 'the only-me switch says what it does');
like($template, qr{Prefer this device}, 'the preference offers Prefer this device');
like($template, qr{Automatic}, 'and Automatic');

my $sound = do { open my $fh, '<', "$root/public/js/manager/sound.js" or die $!; local $/; <$fh> };
like($sound, qr{function soundWakeRender}, 'the window renders the reading');
like($sound, qr{/manager/sound/wake}, 'the window posts the route');
like($sound, qr{#sound_wake_preference}, 'the window renders the preference');
like($sound, qr{preference: soundPick\(w, '#sound_wake_preference'\)\.val\(\)}, 'Apply posts the preference');
like($sound, qr{#sound_wake_filter_machine}, 'the window renders the machine-audio filter');
like($sound, qr{filter_machine: soundPick\(w, '#sound_wake_filter_machine'\)}, 'Apply posts the machine-audio filter');
like($sound, qr{#sound_wake_only_me}, 'the window renders the only-me gate');
like($sound, qr{only_me: soundPick\(w, '#sound_wake_only_me'\)}, 'Apply posts the only-me gate');
my $taskbar = do { open my $fh, '<', "$root/public/js/manager/taskbar_sound.js" or die $!; local $/; <$fh> };
like($taskbar, qr{function jawnosSoundTaskbarWakeSection}, 'the taskbar has a wake row');
like($taskbar, qr{data-sound-wake-mode}, 'the taskbar has the dropdown');
like($taskbar, qr{data-sound-wake-only-me}, 'the taskbar has the only-me gate beside it');
like($taskbar, qr{Only answer when it's me}, 'and names what it does');
like($taskbar, qr{data-sound-wake-only-me.*only_me}ms, 'and posts the choice');

my $shell = do { open my $fh, '<', "$root/templates/manager.html.ep" or die $!; local $/; <$fh> };
like($shell, qr{thejawn_companion_listening}, 'the companion has a listening state');
like($shell, qr{assistant_person_name}, 'the Guide header names the person as well as the character');
like($shell, qr{data-speaker-name="<%= \$speaker_name %>"}, 'the Guide shell carries the speaker name');
like($shell, qr{thejawn_bubble_text" data-name="<%= \$companion_name %>"}, 'the bubble names the character');
like($shell, qr{thejawn_bubble_you" data-name="<%= \$speaker_name %>"}, 'and the exchange names the speaker');
unlike($shell, qr{thejawn_voice_close}, 'the companion has no X button');
like($shell, qr{thejawn_companion_listening::before}, 'a small listening dot sits on him');
unlike($shell, qr{content: "● Listening"}, 'no text label hangs above his face');
like($shell, qr{thejawn_companion_listening::after}, 'the listening ring still marks the state');
like($shell, qr!\[data-status="active"\]\.thejawn_companion_listening::after!, 'only Active mode animates the listening ring');
like($shell, qr!thejawn_companion_listening::after \{[^}]*animation: none!, 'Calm and Idle keep the listening ring solid');
like($shell, qr{thejawn_companion_understood}, 'understanding turns the ring green');
like($shell, qr!thejawn_companion_understood::after \{[^}]*#35d461!, 'the understood ring is green');
like($shell, qr!thejawn_companion_hearing::after \{[^}]*#6ecbff!, 'hearing turns the ring light blue');
like($shell, qr!thejawn_companion_failed::after \{[^}]*#ff3b30!, 'hearing nothing or an error turns the ring red');
my $companion = js_source('public/js/manager/thejawn_companion.js');
my $widget = do { open my $fh, '<', "$root/desktop/jawnos_desktop/widget.py" or die $!; local $/; <$fh> };
like($companion, qr{thejawnBubbleIdleMs = 10000}, 'the speech bubble hides after ten idle seconds');
like($companion, qr{function thejawnBubbleIdleReset}, 'interacting with the bubble resets the clock');
like($companion, qr{fullscreen: !!\(document\.fullscreenElement}, 'the page reports a fullscreen video');
my $persona = do { open my $fh, '<', "$root/public/js/manager/persona_face.js" or die $!; local $/; <$fh> };
like($persona, qr{THEJAWN_OUTFITS = \['plain', 'sweater'}, 'the plain day stays in the rotation');
like($widget, qr{OUTFITS = \["plain", "sweater"}, 'the native rotation includes the plain day too');
my $face_template = do { open my $fh, '<', "$root/templates/persona/face_semi_realistic.html.ep" or die $!; local $/; <$fh> };
like($face_template, qr{data-style="raster"}, 'Jawn is the painted raster rig');
like($face_template, qr{data-outfit="plain"[^>]*>\s*<image[^>]*base\.png}, 'the plain outfit is the painted bare J layer');
my $face_fallback = do { open my $fh, '<', "$root/desktop/jawnos_desktop/face.svg" or die $!; local $/; <$fh> };
like($face_fallback, qr{data-outfit="plain"[^>]*>\s*<image[^>]*base\.png}, 'the widget fallback carries the same painted plain layer');
like($face_fallback, qr{data-outfit="doctor"[^>]*>\s*<image[^>]*doctor\.png}, 'and the painted doctor default');
like($widget, qr{def public_asset_root}, 'the widget resolves the painted layers under public/');
like($widget, qr{merged\["asset_root"\] = root}, 'and passes that asset root to the cairo renderer');
like($widget, qr{def _layout_fullscreen}, 'the native widget can tell the page is fullscreen');
like($widget, qr{fullscreen_hidden}, 'and hides while it is');
like($widget, qr{def _glide_to}, 'the widget glides to its next spot');
like($widget, qr{def _glide_step}, 'and steps the glide over time');
like($widget, qr{def _open_webui}, 'the native menu opens the WebUI');
like($widget, qr{def _open_desktop}, 'the native menu brings the desktop forward');
like($widget, qr{def _open_chat}, 'the native menu opens the chat');
like($widget, qr{def _raise_above}, 'the overlay re-asserts its layer after the desktop comes forward');
like($widget, qr{def _draw_voice_view}, 'the native widget draws the listening view');
like($widget, qr{rx, ry = pw / 2\.0 \+ 4\.0, ph / 2\.0 \+ 4\.0}, 'the listening ring wraps the face, drawn smaller');
like($widget, qr{def pixbuf_frame_inset}, 'the GTK widget measures the painted figure inside its box');
like($widget, qr{def _frame_over}, 'and clamps drags by that visible frame, ring off-screen at the edge');
like($widget, qr{over=over}, 'the placement port receives the same overshoot');
like($widget, qr{VOICE_YELLOW = \(255, 212, 0\)}, 'the listening ring wears the WebUI yellow');
like($widget, qr{VOICE_BLUE = \(110, 203, 255\)}, 'hearing turns the dot and ring light blue');
like($widget, qr{VOICE_GREEN = \(53, 212, 97\)}, 'understanding turns the ring green');
like($widget, qr{VOICE_RED = \(255, 59, 48\)}, 'a failed or empty listen turns the ring red');
like($widget, qr{name == "voice-state\.json"}, 'the native widget watches the listener state file for an immediate ring');
like($widget, qr{self\.poll_event\.wait\(pause\)}, 'a state write wakes the poll sleep at once');
like($widget, qr{rdur = 0\.55 if hearing else 1\.8}, 'the ring pulses faster while hearing');
like($widget, qr{active = self\.status == "active"}, 'only Active mode animates the native ring');
like($widget, qr!r_alpha = _keyframe\(elapsed / rdur, 0\.4, 1\.0\)\n\s+r_scale = _keyframe!, 'the Active ring keeps its pulse');
like($widget, qr!r_alpha = 1\.0\n\s+r_scale = 1\.0!, 'Calm and Idle keep the native ring solid');
like($widget, qr{self\.understood = bool\(busy and self\.listening}, 'the widget marks understanding from the busy turn');
like($widget, qr{flung}, 'the native widget can fling open the chat');
like($widget, qr{def _set_surface}, 'the native menu can switch the Jawn surface');
like($widget, qr{surface:webui}, 'the native menu offers the WebUI Jawn');
like($widget, qr{Change outfit}, 'the native outfit command is renamed');
unlike($widget, qr{self\.close}, 'the native widget has no X button');
like($widget, qr{def _bubble_interacted}, 'a native bubble interaction resets its clock');
like($widget, qr{def _tap}, 'a native tap waits out the double-tap beat');
like($widget, qr{def _listen_from_tap}, 'and the second tap toggles the listener');
my ($native_listen) = $widget =~ /(def _listen_from_tap\(self\).*?\n(?=    def ))/s;
ok(defined $native_listen, 'the native double-tap handler is readable');
like($native_listen, qr/self\._toggle_listening\(\)/, 'a second double tap stops the native listener');
unlike($native_listen, qr/if self\.listening:/, 'the native double tap no longer just repeats the bubble');
like($native_listen, qr/self\._hide_bubble\(\)/, 'the native double tap puts any bubble away');
unlike($native_listen, qr/show_bubble/, 'the native double tap opens no speech bubble');
my ($native_toggle) = $widget =~ /(def _toggle_listening\(self\).*?\n(?=    def ))/s;
ok(defined $native_toggle, 'the native listener toggle is readable');
unlike($native_toggle, qr/show_bubble\(['"](?:Listening for|I am not listening)/,
	'toggling the listener opens no status bubble');
my @toggle_bubbles = $native_toggle =~ /show_bubble\(/g;
is(scalar @toggle_bubbles, 1, 'only the listener error still uses a bubble');
my ($native_apply) = $widget =~ /(def _apply\(self, data\).*?\n(?=    def ))/s;
ok(defined $native_apply, 'the native state apply is readable');
unlike($native_apply, qr/show_bubble\(['"]Listening for/, 'the native widget opens no listening status bubble');
unlike($native_apply, qr/I heard you|Thinking/, 'capturing and thinking are carried by the ring, not a bubble');
my ($native_close) = $widget =~ /(def _bubble_close\(self, \*_args\).*?\n(?=    def ))/s;
ok(defined $native_close, 'the native bubble close is readable');
unlike($native_close, qr/_toggle_listening/, 'closing the bubble leaves the listener alone');
like($widget, qr{def show_chat_bubble}, 'a single tap opens the native bubble as a chat');
like($widget, qr{def _bubble_ask}, 'the native bubble carries an Ask button');
like($widget, qr{jawn_bubble_ask}, 'the Ask button has its own name for styling');
like($widget, qr{jawn_bubble_open}, 'the native bubble carries the WebUI open control');
like($widget, qr{jawn_bubble_more}, 'the native bubble carries the More like this control');
like($widget, qr{jawn_bubble_less}, 'the native bubble carries the Less often control');
like($widget, qr{BUBBLE_W = 320}, 'the native bubble is the WebUI width');
like($widget, qr{bubble_input_row\.pack_start\(self\.bubble_ask}, 'the native Ask button sits beside the entry');
like($widget, qr{jawn_bubble_up}, 'the native bubble carries a thumbs up');
like($widget, qr{def _bubble_verdict}, 'the native verdict buttons post an ack');
like($widget, qr{/manager/thejawn/bubble/ack}, 'the GTK verdicts use the same ack endpoint as the WebUI');
like($widget, qr{def _apply_server_bubble}, 'the GTK widget polls the unsolicited bubble row');
unlike($widget, qr{show_bubble\("Say}, 'no greeting bubble pops up when the face (re)renders');
like($widget, qr{bubble_baseline_id}, 'the at-load baseline line stays down until tapped');
like($widget, qr{def _show_tapped_line}, 'a tap reveals the waiting line');
like($widget, qr{/manager/thejawn/bubble"}, 'the GTK poll reads the current bubble line');
like($widget, qr{jawn_bubble_down}, 'and a thumbs down');
like($widget, qr{bubble_you_prev}, 'the native bubble shows the exchange before the last');
like($widget, qr{def set_chat_turns\(self, you="", reply="", new_turn=False\)}, 'a new ask shifts the showing pair up');
like($widget, qr{rounded_path\(cr, x - spread, y \+ 6 - spread}, 'the native bubble casts the WebUI shadow');
like($widget, qr{def _draw_bubble_chrome}, 'the native bubble chrome and tail are drawn');
like($widget, qr{def _bubble_open}, 'the open icon hands off like the WebUI');
like($widget, qr{/manager/help/act}, 'Ask posts to the same guide turn the webui bubble runs');
like($widget, qr{def set_chat_turns}, 'the native bubble keeps his line and the person\'s line');
like($widget, qr{show_bubble\(self, text, seconds=10, voice=False, sticky=False\)}, 'unsolicited native bubbles hide after ten seconds; tapped ones are sticky');
unlike($widget, qr{self\.badge}, 'the native widget has no text badge above the face');
like($companion, qr{function thejawnVoiceStop}, 'the companion can stop the listener');
like($companion, qr{thejawn_companion_failed}, 'the page companion shows a failed listen with the red ring');
like($companion, qr{function thejawnVoiceClearFailed}, 'a new state clears the stale failed ring');
my $wshandler = do { open my $fh, '<', "$root/public/js/manager/websocket/01_message_handler.js" or die $!; local $/; <$fh> };
like($wshandler, qr{type.*voice}, 'the page receives the voice state frame');

like($widget, qr{class FloatingJawn}, 'the native floating Jawn exists');
like($widget, qr{set_keep_above\(True\)}, 'it floats above other windows');
like($widget, qr{WindowTypeHint\.NOTIFICATION}, 'the ornament rides the notification layer above a maximized app');
like($widget, qr{def _keep_above}, 'a periodic restack keeps him on the glass');
like($widget, qr{def show_bubble}, 'it has a speech bubble');
like($widget, qr{def outfit_svg}, 'it wears the same daily outfits as the page');
like($widget, qr{def gaze_svg}, 'its eyes follow the pointer');
like($widget, qr{def hearing_svg}, 'it has an I-heard-you pose');
like($widget, qr{def set_state\(self, listening, capturing, busy, failed=False\)}, 'the widget shows heard, thinking and failed states');
like($widget, qr{self\.failed = bool\(failed\)}, 'the widget ring carries the failure state');
like($widget, qr{was_capturing}, 'the heard pose is edge-triggered');
like($widget, qr{def _avoid_tick}, 'the widget steps off an in-app window');
like($widget, qr{_avoid_tick\(force=True\)}, 'a settled layout from the page moves him on that call, not a tick later');
like($widget, qr{def _start_pointer_listener}, 'the widget listens for pointer motion instead of polling');
like($widget, qr{PointerListener}, 'and starts the global pointer listener when one is available');
like($widget, qr{step=GAZE}, 'the listener speaks the units of the gaze cells the face renders');
like($widget, qr{character = str\(layout\.get\("character"\) or ""\)}, 'the pushed character is the only authority for the face');
like($widget, qr{def _apply_layout_character}, 'the page pushes the character it already chose');
like($widget, qr{def layout_content\(}, 'the widget ignores a heartbeat that only bumps the report clock');
like($widget, qr{if layout_content\(self\.layout\) == layout_content\(layout\):},
	'so an unchanged layout file does not wake the face');
like($widget, qr{def face_slug}, 'each character keeps its own cached face');
my $pointer = do { open my $fh, '<', "$root/desktop/jawnos_desktop/pointer.py" or die $!; local $/; <$fh> };
like($pointer, qr{class PointerListener}, 'an X11 record listener delivers pointer motion as an event');
like($pointer, qr{def gaze_for}, 'the listener and the slow fallback share one gaze map');
like($pointer, qr{XRecordEnableContext}, 'the listener costs nothing while the desk is still');
like($widget, qr{set_accept_focus\(False\)}, 'the widget starts as a no-focus ornament');
like($widget, qr{def _set_bubble_typing_focus}, 'the bubble entry can be given keyboard focus on purpose');
like($widget, qr{set_accept_focus\(want\)}, 'typing focus is lifted only by that helper');
like($widget, qr{WindowTypeHint\.UTILITY if want}, 'a typing bubble is a focusable utility window, not a notification one');
like($widget, qr{def _grab_bubble_input}, 'the chat bubble puts the caret in the Ask entry');
like($widget, qr{def _bubble_entry_pressed}, 'a press in a status bubble Ask entry asks to type there');
like($widget, qr{_set_bubble_typing_focus\(False\)}, 'hiding the bubble hands the keyboard back');
like($widget, qr{def _apply_status}, 'the widget honours calm and idle status');
like($widget, qr{def _load_face_async}, 'the widget follows the front app character');
like($widget, qr{face_cache_path}, 'the widget keeps a face for a locked house');
ok(-s "$root/desktop/jawnos_desktop/face.svg", 'a fallback face ships with the widget');
my $placement = do { open my $fh, '<', "$root/desktop/jawnos_desktop/placement.py" or die $!; local $/; <$fh> };
like($placement, qr{def choose_spot}, 'placement ranks a clear usual spot first');
like($placement, qr{def tickle_step}, 'placement owns the rapid-hover meter');
like($placement, qr{def spot_hinted}, 'and the not-here hint check');
like($placement, qr{def layout_obstacles_fresh}, 'and the focused-page obstacle gate');
like($placement, qr{LAYOUT_HEARTBEAT_SECONDS = 30\.0}, 'layout freshness is aligned with the page\'s 30s heartbeat');
like($placement, qr{LAYOUT_FRESH_SECONDS = 40\.0}, 'with one heartbeat plus slack');
like($placement, qr{def layout_report_fresh}, 'one freshness check for every widget layout decision');
like($placement, qr{LAYOUT_BEAT_FILENAME = "voice-widget-layout\.beat"}, 'the heartbeat filename is shared');
my $voice_py = do { open my $fh, '<', "$root/desktop/jawnos_desktop/voice.py" or die $!; local $/; <$fh> };
like($voice_py, qr{placement\.layout_beat_read\(core_paths\.state_dir\(\)\)}, 'the listener reads the page heartbeat');
like($voice_py, qr{placement\.layout_report_fresh\(beat, time\.time\(\)\)}, 'and uses the same freshness window as the widget');
like($widget, qr{layout_every = min\(every, 6\)}, 'the Idle layout poll stays inside the freshness window');
like($widget, qr{not placement\.layout_report_fresh\(at, time\.time\(\)\)}, 'the widget uses the shared freshness check');
like($placement, qr{def remember_spot}, 'a person\'s drop is remembered as a usual spot');
my $routes = do { open my $fh, '<', "$root/lib/JawnOS/Routes/manager_sound.pm" or die $!; local $/; <$fh> };
like($routes, qr{/manager/sound/wake/layout}, 'the page can report its layout to the manager');
like($routes, qr{/manager/sound/wake/spot}, 'the overlay can report the face spot it left');
my $domain = do { open my $fh, '<', "$root/lib/JawnOS/Domain/Voice.pm" or die $!; local $/; <$fh> };
like($domain, qr{sub voice_companion_spot_save}, 'the manager keeps the overlay spot');
like($domain, qr{widget_spot =>}, 'the wake reading carries it to the page');
like($widget, qr{def _publish_spot_at}, 'the widget publishes the spot of a drop, a pin and an avoidance step');
like($widget, qr{/manager/sound/wake/spot}, 'through the spot route');
like($widget, qr{def _layout_page_spot}, 'the widget reads the page spot it last reported');
like($widget, qr{page_at <= self\.spot_at}, 'and the newest position wins on a hand-over');
like($widget, qr{def _adopt_page_spot}, 'the widget takes a newer page spot in either hand-over direction');
like($widget, qr{save_layout\(self\.face_pos\[0\], self\.face_pos\[1\],[\s\S]{0,80}?at=page_at\)}, 'the adopted page spot keeps the page stamp');
like($widget, qr{_publish_spot_at\(self\.face_pos\[0\], self\.face_pos\[1\],[\s\S]{0,80}?advance=False}, 'and echoes the adopted spot back to the manager');
like($widget, qr{GLib\.idle_add\(self\._publish_spot\)}, 'choosing adaptive seeds the shared spot from the overlay');
like($placement, qr{def viewport_origin}, 'the widget converts through the shared viewport origin');
like($widget, qr{placement\.viewport_origin\(screen\)}, 'the layout geometry and page spot use that origin');
like($companion, qr{function thejawnCompanionViewportOrigin}, 'the page measures its exact viewport origin');
like($companion, qr{viewport_x: origin\.x}, 'and sends it with the layout report');
like($companion, qr{function thejawnCompanionViewportSpot}, 'adopting the overlay spot uses the same origin');
like($companion, qr{thejawnCompanionViewportSpot\(\{ left: left, top: top \}, origin\)}, 'so the two conversions are inverse');
like($companion, qr{spot\.manual}, 'the adoption keeps whether the overlay spot was a manual drop');
like($companion, qr{manual: manual \? \{ left: placed\.left, top: placed\.top \} : null}, 'an avoidance step does not become the page pin');
like($companion, qr{function thejawnVoiceAdoptWidgetSpot}, 'the page adopts the overlay spot');
like($companion, qr{function thejawnVoiceSpotAdopt}, 'a hand-back reads the overlay spot before showing the face');
like($companion, qr{at: Number\(full\.at\)}, 'the layout report carries the page spot\'s stamp');
like($companion, qr{at: Date\.now\(\)}, 'a page drop is stamped to order against the overlay report');
like($domain, qr{sub voice_widget_running}, 'the manager can tell the widget is running');
like($domain, qr{sub voice_widget_layout_save}, 'the manager keeps the reported page layout');
like($domain, qr/canonical/, 'and skips rewriting an unchanged layout so the widget stays asleep');
like($domain, qr{sub voice_widget_layout_beat_save}, 'the page heartbeat gets its own small file');
like($controller, qr{'_beat_at' => \$beat}, 'the layout GET carries the page report clock beside the layout');
like($widget, qr{beat_at = float\(layout\.pop\("_beat_at", 0\) or 0\)},
	'the widget uses the page report clock, not its own poll time');
like($widget, qr{name == "voice-widget-layout\.beat"},
	'the widget watches the heartbeat file without waking the avoidance pass');
like($companion, qr{function thejawnVoiceLayoutLeave}, 'the page beacons a focus-loss report on pagehide');
like($companion, qr{payload\.focused = false}, 'the closing report says the page is no longer focused');
like($companion, qr{addEventListener\('pagehide', thejawnVoiceLayoutLeave\)},
	'the closing report is bound to pagehide');
like($companion, qr{addEventListener\('pageshow', function \(event\)},
	'a page restored from the back/forward cache reports again');
like($companion, qr{navigator\.sendBeacon\('/manager/sound/wake/layout'},
	'it uses sendBeacon so unload does not drop it');
like($domain, qr{widget_running =>}, 'the wake reading says whether the widget owns the desk');
like($companion, qr{widget_running}, 'the page watches the native widget through the wake reading');
like($companion, qr{thejawnVoiceNativeWatch}, 'the page takes its companion back when the widget quits');
like($companion, qr{thejawnVoiceLayoutReport}, 'the page reports the windows under the floating Jawn');
like($companion, qr{var signature = JSON\.stringify\(compare\)},
	'the change key ignores the report clock');
like($companion, qr{var key = JSON\.stringify\(payload\)[\s\S]*?JawnOverlay\.layout\(key\)[\s\S]*?layout: key},
	'the layout sent to the bridge and the manager is the defined payload');
like($companion, qr{function thejawnVoiceLayoutPoke}, 'the page can poke the layout report');
like($companion, qr{jawnos:windows-changed}, 'a moving window pokes the layout');
like($companion, qr{addEventListener\('fullscreenchange', thejawnVoiceLayoutBroadcast\)}, 'a fullscreen change broadcasts it');
my $fit = do { open my $fh, '<', "$root/public/js/manager/windows/02_fit.js" or die $!; local $/; <$fh> };
like($fit, qr{trigger\('jawnos:windows-changed'\)}, 'the window drag notifies the companion');
like($widget, qr{monitor_directory\(\s*Gio\.FileMonitorFlags}, 'the native widget watches the layout file');
like($widget, qr{voice-widget-layout\.json}, 'the layout file is the one the manager writes');
my $manager = do { open my $fh, '<', "$root/templates/manager.html.ep" or die $!; local $/; <$fh> };
like($manager, qr{data-companion-on}, 'the page remembers the companion setting the widget overrode');
like($manager, qr{thejawn_companion_menu_sep}, 'the merged menu can draw a separator');
like($manager, qr/\.thejawn_companion_menu\s*\{[^}]*max-height[^}]*overflow-y:\s*auto/s,
	'a long character submenu scrolls instead of running off the glass');

# One shared context menu: the page and the native widget read the same rows
# and map each id to their own action.
my $menu = JawnOS::Domain::Voice::voice_companion_menu();
ok(ref $menu eq 'HASH' && ref $menu->{groups} eq 'ARRAY', 'the one companion menu exists');
my @menu_ids = map { map { $_->{id} } @{ $_->{items} || [] } } @{ $menu->{groups} || [] };
is_deeply(\@menu_ids,
	[qw(status:active status:calm status:idle size:small size:medium size:large size:xl size:gigantic size:humungous character:jawn character:froggoli character:shrobbes character:pillow character:president character:sun character:strawbeery character:leonard character:appetite_advocate character:alien character:canary character:squirrelly character:madam_withdrawal character:doctor character:scarapy character:lilys_boyfriend character:disoriented_cat character:shuffle surface:webui surface:desktop surface:adaptive position:pin chat:open outfit:next listen:toggle open:webui open:desktop quit:jawn)],
	'activity, size, character, the Jawn surface, position, then the commands, all on both');
my @menu_heads = map { $_->{head} } grep { $_->{submenu} } @{ $menu->{groups} || [] };
is_deeply(\@menu_heads, ['Activity', 'Size', 'Character'], 'the submenus are Activity, Size and Character, in that order');
my ($size_group) = grep { ($_->{head} // '') eq 'Size' } @{ $menu->{groups} || [] };
is_deeply([map { $_->{label} } @{ $size_group->{items} || [] }],
	['Small', 'Medium', 'Large', 'Extra large', 'Gigantic', 'Humungous'],
	'the Size submenu carries the Intelligence Guide pill sizes in its words');
my ($char_group) = grep { ($_->{head} // '') eq 'Character' } @{ $menu->{groups} || [] };
ok($char_group && $char_group->{submenu}, 'the Character group is a submenu');
is_deeply([map { $_->{label} } @{ $char_group->{items} || [] }],
	['Jawn', 'Froggoli', 'Shrobbes', 'Pillow', 'Mr. President', 'Mr. Sun',
	 'Strawbeery', 'Leo-nard', 'Appetite Advocate', 'Alien', 'Canary',
	 'Squirrelly', 'Madam Withdrawal', 'The Doctor', 'Scarapy',
	 "Lily's boyfriend", 'Disoriented Cat', 'Shuffle'],
	'the Character submenu lists the whole cast, with Shuffle last');
like($menu->{character} // '', qr/\S/, 'the menu names the current character for its title and tick');
like($routes, qr{/manager/sound/wake/menu}, 'the shared menu has a route');
like($controller, qr{sub action_53057}, 'the shared menu action');
like($routes, qr{/manager/sound/wake/chat}, 'the Chat menu route');
like($controller, qr{sub action_53060}, 'the Chat menu action');
like($controller, qr{\{'target'\}}, 'the Chat frame is aimed at one device');
like($controller, qr{\$action eq 'toggle'}, 'the Chat frame can ask the page to toggle');
like($widget, qr{def _device_uuid}, 'the native widget can read this machine\'s device id');
like($widget, qr{device_uuid}, 'the native chat names its device');
like($widget, qr{def _desktop_windows}, 'the app search ignores a terminal with jawnos in its title');
like($widget, qr{def _open_chat\(self, toggle=False}, 'the native chat can toggle');
like($widget, qr{_glide_to\(wx, wy\)}, 'a native fling boomerangs back to the face spot');
like($widget, qr{self.drag_distance > 80 and duration < 0\.25}, 'a native fling is a throw under 250 ms');
like($widget, qr{def _drag_target}, 'a native drop follows the pointer, not the cached window position');
like($widget, qr{if self\.manual_spot:}, 'the manual drop is kept in the ranked spots');
unlike($widget, qr/a window or control opening over the spot does not evict him/,
	'a covering window or control evicts a manual drop');
like($widget, qr/was_manual = bool\(self\.manual_spot[\s\S]{0,500}?self\.displaced_manual = was_manual/,
	'an escape remembers the manual drop so he returns when it clears');
like($widget, qr{def _tickle_at\(self, px, py, now=None\)}, 'rapid hover over the face fills the tickle meter');
like($widget, qr{def _tickle_away\(self\)}, 'a full tickle meter steps him off the spot');
like($widget, qr{placement\.tickle_step\(}, 'the widget uses the shared tickle rule');
like($widget, qr{self\.hint_spot = \{"left": face_left, "top": face_top,}, 'a tickle marks the spot as not here');
like($widget, qr{placement\.layout_obstacles_fresh\(layout, at, time\.time\(\)\)}, 'page obstacles apply only while the page is focused');
like($widget, qr{self\._reset_tickle\(\)}, 'a drag resets the tickle meter');
like($widget, qr{self\._start_obstacle_watcher\(\)}, 'the widget starts the OS obstacle watcher');
like($widget, qr{DesktopObstacleWatcher}, 'and reads desktop windows on a background thread');
like($widget, qr{self\.obstacle_watcher\.snapshot\(\)}, 'merging the OS obstacles into every avoidance pass');
like($widget, qr{\("controls", 4, "control"\), \("soft", 1, "text"\)}, 'and the page controls/text from the layout report');
like($companion, qr{function thejawnVoiceLayoutBoxes}, 'the page sends its control and text boxes to the layout');
like($companion, qr{controls: thejawnVoiceLayoutBoxes\(pageObstacles\.controls\)}, 'the layout report carries the hard controls');
like($companion, qr{soft: thejawnVoiceLayoutBoxes\(pageObstacles\.soft\)}, 'and the soft text and pictures');
like($placement, qr{def viewport_origin}, 'the placement module owns the shared viewport origin');
like($widget, qr{def circle_add}, 'the GTK drag trail feeds the circle tracker');
like($widget, qr{CIRCLE_START_DEG = 90}, 'GTK drawing starts at 90 degrees of sweep');
like($widget, qr{CIRCLE_MIN_SPAN = 100}, 'GTK requires a 100px circle before it can complete');
like($widget, qr{CIRCLE_CLOSE_DEG = 270}, 'GTK closing the loop completes a coarse circle');
like($widget, qr{OPERATOR_CLEAR}, 'the GTK circle popup is transparent, never an opaque fullscreen rectangle');
like($widget, qr{CIRCLE_CANCEL_DEG = 45}, 'GTK backtracking cancels a completed circle');
like($widget, qr{0\.21, 0\.83, 0\.38}, 'a completed GTK circle turns green');
like($widget, qr{/manager/sound/wake/look}, 'a completed GTK circle posts its snapshot to the look route');
like($widget, qr{def _circle_capture}, 'GTK captures its own screen for the circled area');
like($widget, qr{def circle_classify}, 'GTK classifies the drawn shape (circle, ellipse, square or rectangle)');
like($widget, qr{CopyOpacity}, 'GTK masks everything outside the drawn outline to black');
unlike($widget, qr{Any failure hands back the full grab|a wider answer beats none}, 'GTK never sends the full-screen grab in place of the circled area');
like($controller, qr{Everything outside the shape is blacked out}, 'the look prompt names the drawn shape and the blacked-out outside');
unlike($controller, qr{a wider answer beats none}, 'the server never hands back the full grab when a crop fails');
like($widget, qr{self.fling_until = time.time\(\) \+ 3.0}, 'the fling pauses the avoid pass while he boomerangs');
like($widget, qr{bubble_delay}, 'the chat bubble waits out the boomerang glide');
like($routes, qr{/manager/sound/wake/surface}, 'the surface switch has a route');
like($controller, qr{sub action_53059}, 'the surface switch action');
like($manager, qr{data-voice-surface}, 'the page carries the chosen surface');
like($companion, qr{/manager/sound/wake/menu}, 'the page menu reads the shared spec');
like($companion, qr{jawnosShellGeometryChanged}, 'the shell geometry hook is in the page');
like($companion, qr{function thejawnCompanionOpenWebUI}, 'the page menu opens the WebUI');
like($companion, qr{function thejawnCompanionOpenDesktop}, 'the page menu opens the desktop');
like($companion, qr{Open WebUI}, 'the WebUI row is in the shared menu');
like($companion, qr{function thejawnCompanionMenuAct}, 'the page maps a menu id to an action');
like($companion, qr{function thejawnVoiceStart}, 'the page menu can start listening');
like($companion, qr{function thejawnCompanionNextOutfit}, 'the page menu can change the outfit');
like($companion, qr{function thejawnCompanionSetCharacter\s*\(}, 'the page menu can change the character');
like($companion, qr{op:\s*'guide_character'}, 'the page Character rows write the Guide character');
like($companion, qr/id\.slice\(10\) === String\(el\.attr\('data-character-choice'\)/, 'the page ticks the current character');
like($companion, qr/attr\('data-character-choice', spec\.character\)/, 'the page adopts the menu spec\'s current character on open');
like($widget, qr{def _menu_act}, 'the native menu maps a menu id to an action');
like($widget, qr{def _pin_position}, 'the native menu pins the number 1 position');
like($widget, qr{/manager/sound/wake/menu}, 'the native menu reads the shared spec');
like($widget, qr{--desktop-pid}, 'the widget can be tied to the desktop app');
like($widget, qr{def _watch_desktop}, 'the widget quits when the desktop app does');
my $companion_mod = do { open my $fh, '<', "$root/desktop/jawnos_desktop/companion.py" or die $!; local $/; <$fh> };
like($companion_mod, qr{def start\(}, 'the app starts the floating Jawn');
like($companion_mod, qr{def stop\(}, 'the app stops the floating Jawn');
like($companion_mod, qr{def running\(}, 'the app can tell he is already running');
like($companion_mod, qr{def session_start\(}, 'one call starts the whole app session');
like($companion_mod, qr{session\.surface\(\)}, 'the overlay is skipped when the WebUI surface is chosen');
my $session_mod = do { open my $fh, '<', "$root/desktop/jawnos_desktop/session.py" or die $!; local $/; <$fh> };
like($session_mod, qr{def surface\(}, 'the app reads the chosen surface');
like($session_mod, qr{def set_surface\(}, 'and the manager can write it');
my $voice_domain = do { open my $fh, '<', "$root/lib/JawnOS/Domain/Voice.pm" or die $!; local $/; <$fh> };
like($voice_domain, qr{sub voice_surface\b}, 'the manager knows the chosen surface');
like($voice_domain, qr{sub voice_widget_stop\b}, 'it can take the overlay down');
like($voice_domain, qr{sub voice_widget_start\b}, 'and put it back');
like($companion, qr{surface:webui}, 'the page menu can choose the WebUI surface');
like($companion, qr{surface:desktop}, 'and the desktop overlay');
like($companion, qr{surface:adaptive}, 'and the adaptive surface');
like($companion, qr{thejawnCompanionUseWebUI}, 'the page can switch to its own companion');
like($companion, qr{thejawnCompanionUseDesktop}, 'and hand back to the overlay');
like($companion, qr{function thejawnCompanionUseAdaptive}, 'and keep the page face while its window is in front');
like($companion, qr{focused: .*document\.hasFocus|document\.hasFocus\(\)}, 'the layout report carries the page focus');
like($companion, qr{thejawnVoiceAdaptivePageFront}, 'the page hands the face over on blur and takes it back on focus');
like($companion, qr{String\(w\.surface\) === 'webui'}, 'a switch back to WebUI restores a face adaptive hid on blur');
like($widget, qr{surface:adaptive}, 'the native fallback menu offers the adaptive surface');
like($widget, qr{the WebUI surface took the face; closing the floating Jawn},
	'the widget leaves the glass when the WebUI surface owns the face');
like($widget, qr{def _log_move\(self, reason, left, top},
	'the widget has one move logger for automatic and manual moves');
like($widget, qr{def _layout_focused}, 'the widget hides itself while the page window is focused');
like($widget, qr{def _hide_window}, 'the widget remembers his spot before adaptive hides him');
like($widget, qr{def _show_window}, 'and shows him back on that spot');
like($widget,
	qr{self\.adaptive_hidden = True\n\s+self\._stop_glide\(\)\n\s+self\._hide_bubble\(\)\n\s+self\._hide_window\(\)},
	'adaptive hides through the remembering hide');
like($widget, qr{self\.adaptive_hidden = False\n\s+self\._show_window\(\)},
	'and the hand-back restores the spot instead of letting the WM centre him');
like($companion, qr{nativeOverlay}, 'the phone overlay is a surface even without the GTK widget');
like($companion, qr{thejawnVoiceAdaptiveNativeUp}, 'the page keeps drawing when no OS companion exists to take over');
like($voice_domain, qr{voice_surface_mark.*adaptive}s, 'the surface marker keeps adaptive');
like($companion, qr{Change outfit}, 'the outfit command has a clearer title');
like($companion, qr{thejawnCompanionMenuSubmenuShow}, 'the page can open a submenu');
like($companion, qr{function thejawnCompanionSetSize}, 'the page menu can set the size');
like($companion, qr{thejawn_companion_size}, 'the page Size rows write the Guide pill size setting');
like($companion, qr{size:humungous}, 'the page fallback spec carries the Size submenu');
like($widget, qr{def _set_size}, 'the native menu can set the size');
like($widget, qr{def _set_character}, 'the native menu can change the character');
like($widget, qr{"/manager/intelligence/guide"}, 'the native Character rows write the Guide character');
like($widget, qr{id\.split\(":", 1\)\[1\] == self\.character_choice}, 'the native menu ticks the current character');
like($widget, qr{size:humungous}, 'the native fallback spec carries the Size submenu');
like($widget, qr{def _apply_size}, 'the native widget redraws itself at the chosen size');
like($widget, qr{SIZE_DIMS}, 'the widget sizes are the desktop companion table');
like($companion, qr{function thejawnCompanionTapCancel}, 'opening the page menu cancels a pending tap');
like($companion, qr{thejawnCompanionMenuPressSeen}, 'a press that dismissed the menu is not a tap on him');
like($companion, qr{e\.button !== undefined && e\.button !== 0}, 'only the primary button taps the page companion');
like($widget, qr{getattr\(_event, "button", 1\) == 3}, 'the right press that opened the widget menu never taps');
unlike($widget, qr{show_bubble\("Status: "}, 'choosing a status in the widget menu opens no bubble');
unlike($widget, qr{show_bubble\("Size: "}, 'choosing a size in the widget menu opens no bubble');
like($companion, qr{THEJAWN_FLING_QUICK_MS = 250}, 'a fling is a throw under 250 ms');
like($companion, qr{thejawnCompanionIsFling\(movedPx, duration\)}, 'a fling uses the drag duration');
like($companion, qr{travel > THEJAWN_FLING_QUICK_PX}, 'a fling needs real travel');
like($companion, qr{function thejawnCompanionToggle}, 'a fling toggles the chat');
like($companion, qr{function thejawnCompanionClose}, 'the page can close the Guide');
like($companion, qr{action === 'toggle'}, 'a toggle frame closes the open panel');
like($companion, qr{thejawn_companion_moving}, 'the fling boomerangs him back with the moving transition');
like($companion, qr{thejawnCompanionOpen\(\)}, 'the toggle can open the chat');
like($companion, qr{jawnos:chat}, 'the page receives the native Chat frame');
like($companion, qr{mine !== target}, 'another device\'s Chat frame is ignored');
like($companion, qr{left: homeLeft, top: homeTop}, 'a fling puts him back where the throw began');
like($shell, qr{thejawn_companion_menu_arrow}, 'the submenu row has an arrow');
my ($menu_spec) = $voice_domain =~ /(sub voice_companion_menu\b.*?\n\})/s;
like($menu_spec // '', qr{submenu => 1}, 'the animation levels are a submenu');
like($menu_spec // '', qr{chat:open}, 'Chat is in the shared menu');
like($companion_mod, qr{def session_stop\(}, 'one call ends the whole app session');
my $voice_service = do { open my $fh, '<', "$root/desktop/jawnos_desktop/voice_service.py" or die $!; local $/; <$fh> };
like($voice_service, qr{def start\(}, 'the app can start the listener');
like($voice_service, qr{def stop\(}, 'the app can stop the listener');
like($voice_service, qr{jawnos-voice\.service}, 'the listener service is known');
my $session = do { open my $fh, '<', "$root/desktop/jawnos_desktop/session.py" or die $!; local $/; <$fh> };
like($session, qr{def app_left\(}, 'the marker can say the app is gone');
like($session, qr{desktop-app\.pid}, 'the marker has one path');
my $voice_py = do { open my $fh, '<', "$root/desktop/jawnos_desktop/voice.py" or die $!; local $/; <$fh> };
like($voice_py, qr{def _watch_desktop\(}, 'the listener watches the desktop app');
like($voice_py, qr{"preference": str\(self\.settings\.get\("preference"\) or "auto"\)}, 'the desktop listener sends its preference');
like($voice_py, qr{"conversation": "thejawn_bubble"}, 'the desktop voice fallback writes to the shared bubble thread');
like(read_file("$root/lib/JawnOS/Controller/manager_sound.pm"),
	qr/sub action_53053 \{.*?guide_conversation_key/s,
	'the desktop voice brain shares the ambient bubble conversation');
like($voice_py, qr{"preference": "auto"}, 'the desktop listener keeps the preference setting');
like($voice_py, qr{session\.app_left\(\)}, 'and stops when its app is gone');
like($voice_py, qr{str\(self\.settings\.get\("mode"\) or ""\) == "vad" and self\.speaking},
	'any-speech mode ignores its own reply instead of interrupting it');
my $qt = do { open my $fh, '<', "$root/desktop/jawnos_desktop/qt_shell.py" or die $!; local $/; <$fh> };
like($qt, qr{companion\.session_start\(os\.getpid\(\)\)}, 'the Qt shell starts the session');
like($qt, qr{def moveEvent}, 'the Qt shell notices its own window move');
like($qt, qr{def resizeEvent}, 'the Qt shell notices its own window resize');
like($qt, qr{jawnosShellGeometryChanged}, 'and pokes the page geometry hook');
like($qt, qr{companion\.session_stop\(\)}, 'the Qt shell ends the session on the way out');
my $gtk = do { open my $fh, '<', "$root/desktop/jawnos_desktop/gtk_panel.py" or die $!; local $/; <$fh> };
like($gtk, qr{companion\.session_start\(os\.getpid\(\)\)}, 'the GTK shell starts the session');
like($gtk, qr{companion\.session_stop\(\)}, 'the GTK shell ends the session on the way out');
my $widget_unit = do { open my $fh, '<', "$root/desktop/systemd/jawnos-voice-widget.service.in" or die $!; local $/; <$fh> };
like($widget_unit, qr{jawnos-voice-widget}, 'the widget has a user service');
like($widget_unit, qr{normally started by jawnos-desktop}, 'the unit says the app owns the normal run');
my $installer = do { open my $fh, '<', "$root/desktop/install.sh" or die $!; local $/; <$fh> };
like($installer, qr{jawnos-voice-widget}, 'the installer knows the widget');
unlike($installer, qr{enable --now jawnos-voice-widget}, 'the widget is not a login service');
like($installer, qr{starts with jawnos-desktop and stops when it quits}, 'the installer says who owns the widget');
unlike($installer, qr{enable --now jawnos-voice\.service}, 'the listener is not a login service either');
like($installer, qr{starts and stops with jawnos-desktop}, 'the installer says the app owns the listener');

# The speaking mouth: replies and the voice listener drive the rig's lip flap.
my $assistant_js = do { open my $fh, '<', "$root/public/js/chunks/assistant.js" or die $!; local $/; <$fh> };
like($assistant_js, qr/function assistantSpeak\(text, kind\)[\s\S]*thejawnFaceAnnounceSpeaking\(true, parseFloat\(r\.seconds\)/,
	'the associate TTS start announces the speaking duration');
like($persona, qr/function thejawnFaceSetSpeaking\(svg, on, opts\)/, 'the rig has a per-face speaking switch');
like($persona, qr/function thejawnFaceAnnounceSpeaking\(on, seconds, text\)/, 'and a page-wide speaking broadcast');
like($persona, qr/jawnos:speaking/, 'the rig listens for the speaking event');
like($persona, qr/function thejawnFaceSpeakMouth\(t\)/, 'the speaking mouth flaps on a deterministic clock');
like($companion, qr/function thejawnVoiceSpeakSeconds\(text\)/, 'the companion estimates the listener reply length');
like($companion, qr/state === 'reply'[\s\S]*thejawnFaceAnnounceSpeaking\(true, thejawnVoiceSpeakSeconds\(text\)/,
	'a voice listener reply speaks through the face');
like($widget, qr/self\._set_speaking\(bool\(data\.get\("speaking"\)\)\)/, 'the widget reads the speaking flag from the wake reading');
like($widget, qr/def _speak_tick\(self\)/, 'and animates the mouth while it speaks');
like($voice_py, qr/self\.speaking = True[\s\S]*self\._publish\(\)/, 'the listener publishes when speech starts');
like($voice_py, qr/self\.speaking = False[\s\S]*self\._publish\(\)/, 'and when it ends');


# On a phone the app's wake-word foreground service is the listener; the
# Sound controls drive it through JAWN_WAKE_WORD and read its state file.
my $am_log = "$tmp/am.log";
my $am = "$tmp/am";
open my $am_fh, '>', $am or die $!;
print {$am_fh} "#!$^X\n";
print {$am_fh} "use strict; use JSON::PP ();\n";
print {$am_fh} "open my \$log, '>>', '$am_log' or die \$!; print {\$log} join(' ', \@ARGV), \"\\n\"; close \$log;\n";
print {$am_fh} "my (\$op, \$state, \$mode, \$pref);\n";
print {$am_fh} "for (my \$i = 0; \$i < \@ARGV; \$i++) { if (\$ARGV[\$i] eq '--es') { \$op = \$ARGV[\$i+2] if \$ARGV[\$i+1] eq 'op'; \$state = \$ARGV[\$i+2] if \$ARGV[\$i+1] eq 'state'; \$mode = \$ARGV[\$i+2] if \$ARGV[\$i+1] eq 'mode'; \$pref = \$ARGV[\$i+2] if \$ARGV[\$i+1] eq 'preference'; } }\n";
print {$am_fh} "if (\$state) { open my \$fh, '>', \$state or die \$!; if (\$op eq 'stop') { print {\$fh} '{\"running\":0,\"gate_ready\":0}'; } else { print {\$fh} JSON::PP::encode_json({ running => 1, gate_ready => 1, mode => \$mode, preference => \$pref, updated => time }); } close \$fh; }\n";
close $am_fh;
chmod 0755, $am;
local $ENV{JAWNOS_VOICE_ANDROID} = '1';
local $ENV{JAWNOS_VOICE_AM} = $am;
my $phone_start = JawnOS::Domain::Voice::voice_control('enable', { mode => 'hey_jawn', preference => 'prefer' });
ok($phone_start->{ok}, 'on a phone the Sound control starts the app wake listener');
is($phone_start->{via}, 'android', 'through the app broadcast');
my $phone_status = JawnOS::Domain::Voice::voice_status({ inputs => [] });
ok($phone_status->{android}, 'the reading marks the Android listener');
ok($phone_status->{built}, 'the Android listener counts as built');
ok($phone_status->{listening}, 'and listening while its service runs');
is($phone_status->{preference}, 'prefer', 'the phone reading carries the preference');
my $am_args = do { open my $fh, '<', $am_log or die $!; local $/; <$fh> };
like($am_args, qr/JAWN_WAKE_WORD/, 'the broadcast uses the wake-word action');
like($am_args, qr/--es op start/, 'the start op is sent');
like($am_args, qr/--es mode hey_jawn/, 'the mode is passed');
like($am_args, qr/--es preference prefer/, 'the preference is passed');
my $phone_stop = JawnOS::Domain::Voice::voice_control('disable', {});
ok($phone_stop->{ok}, 'disabling stops the Android wake listener');
my $phone_off = JawnOS::Domain::Voice::voice_status({ inputs => [] });
ok(!$phone_off->{listening}, 'the phone reading is no longer listening');
my $phone_test = JawnOS::Domain::Voice::voice_control('test', {});
ok(!$phone_test->{ok}, 'the microphone test is a computer-only control');

my $ai_src = do { open my $fh, '<', "$root/lib/JawnOS/Domain/Ai.pm" or die $!; local $/; <$fh> };
like($ai_src, qr/help::wake_word_plan\(\$text\)/, 'the voice brain handles the spoken wake-word phrases');
like($ai_src, qr/voice_control\('enable', \{ mode => \$wmode \}\)/, 'and switches the listener mode through voice_control');
my $ctrl_src = do { open my $fh, '<', "$root/lib/JawnOS/Controller/manager_help.pm" or die $!; local $/; <$fh> };
like($ctrl_src, qr/help::wake_word_plan\(\$question\)/, 'the typed Guide handles the same wake-word phrases');
my $features_src = do { open my $fh, '<', "$root/perl/help/topics_features.pl" or die $!; local $/; <$fh> };
like($features_src, qr/stop the wake word/, 'the help topic names the wake-word command');
my $inputs_src = do { open my $fh, '<', "$root/docs/voice-inputs.md" or die $!; local $/; <$fh> };
like($inputs_src, qr/stop the wake word/, 'the voice doc names it too');
my $readme_src = do { open my $fh, '<', "$root/desktop/README.md" or die $!; local $/; <$fh> };
like($readme_src, qr/stop the wake word/, 'the desktop README names it');

done_testing();
