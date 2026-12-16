# tests-for: templates/padlock.html.ep templates/denial.html.ep templates/locked_screen/markup.html.ep templates/locked_screen/script.html.ep public/js/universal/06_biometric_unlock.js public/js/universal/03_unlock_requests_media_locks.js public/js/chunks/padlock.js
# covers:    The padlock frame wears one fixed surface - black with white text -
#            so the locked screen and an app's window look the same, and a
#            private app's denial window is black rather than a random colour.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

sub slurp {
	my ($file) = @_;
	return read_file("$root/$file");
}

my $padlock = slurp('templates/padlock.html.ep');
like($padlock, qr/my \$frame_colour = '#000000'/, 'the padlock frame is black');
like($padlock, qr/my \$frame_ink = '#ffffff'/, 'with white text');
unlike($padlock, qr/random_colour_grabber|contrast_ink/,
	'and picks no random theme colour or contrast ink');
like($padlock, qr/background-color:<%=\s*\$frame_colour %>;color:<%=\s*\$frame_ink %>;/,
	'both are inline on the frame every context shares');

my $denial = slurp('templates/denial.html.ep');
like($denial, qr/#denial_window\s*\{[^}]*random_background_colour/s,
	'an ordinary denial keeps its random page colour');
like($denial, qr/#denial_window\.denial_private\s*\{[^}]*background-color:\s*#000000/s,
	'a private app denial window is black');
like($denial, qr/#denial_window\.denial_private\s*\{[^}]*color:\s*#ffffff/s,
	'with white text');

# A reader on the device showing the padlock answers here, through the OS
# prompt, instead of the request being broadcast to another device or a
# remote machine. The button is the client's, so its rendering cannot be
# gated on the serving machine being a phone (device_setter names the
# server): it renders hidden and the page JS reveals it only when the
# Android biometric bridge is present, then sends it to the OS at once.
unlike($padlock, qr/device_setter\(\) eq 'mobile'/,
	"the phone fingerprint button is not gated on the serving machine being a phone");
like($padlock, qr/class="padlock_biometric" style="display:none;"/,
	'and it renders hidden until the page knows this device has the bridge');
ok(index($padlock, 'padlock_biometric') < index($padlock, 'padlock_ask_phone'),
	'and this device\'s fingerprint is offered before asking another device');

my $biojs = slurp('public/js/universal/06_biometric_unlock.js');
like($biojs, qr/function jawnosLocalBiometricHere\(\)\s*\{[^}]*window\.JawnBiometricKey/s,
	'the local-reader check is the Android bridge being here');
like($biojs, qr/function jawnosLocalBiometricAuto\(\)\s*\{.*?\.is\(':visible'\)/s,
	'a shown padlock sends its fingerprint request to the OS at once');
like($biojs, qr/frame\.data\('jawnosBiometricAuto', 1\)/,
	'once per showing, so a cancellation is not prompted again unasked');

my $ask = slurp('public/js/universal/03_unlock_requests_media_locks.js');
like($ask, qr/jawnosLocalBiometricHere\(\) && !bio\.prop\('disabled'\)\) \{\s*frame\.removeData\('jawnosBiometricAuto'\);\s*bio\[0\]\.click\(\);/s,
	'the ask-another-device button goes to this device\'s OS prompt first when a reader is here');

my $locked_script = slurp('templates/locked_screen/script.html.ep');
like($locked_script, qr/window\.JawnBiometricKey && !bioBtn\.disabled\) \{ bioBtn\.click\(\); return; \}/,
	'the locked screen\'s Unlock goes to this device\'s OS prompt when a reader is here');

# The in-place websocket prompt: a request this device itself made is
# answered here through the OS prompt when a reader is present, instead of
# being ignored while another device is waited on. The source check must
# precede the target check, because a media padlock names this device as
# both source and target.
my $chunk = slurp('public/js/chunks/padlock.js');
like($chunk, qr/function jawnPadlockPromptLocal\(mode, target, requestId, deviceName, sourceHost, house\)\s*\{.*?jawnosLocalBiometricHere\(\)/s,
	'the requesting device\'s own reader is checked before prompting');
like($chunk, qr/if \(sourceDevice && sourceDevice === mine\) \{\s*jawnPadlockPromptLocal\(mode, target, requestId, deviceName, sourceHost, house\);/s,
	'a request from this device goes to its OS prompt at once');
ok(index($chunk, 'sourceDevice === mine') < index($chunk, 'target && target === mine'),
	'and ahead of the target check a media request (source and target both this device) would hit');
like($chunk, qr/jawnPadlockPromptSeen\[key\] = 1;/s,
	'once per request, so a cancelled prompt is not re-sent unasked');
like($chunk, qr/\$\('\.padlock_frame'\)\.filter\(function \(\) \{.*?\.is\(':visible'\)/s,
	'and not at all when a visible padlock frame for the mode already owns the local prompt');
like($biojs, qr/var jawnosBiometricUnlockPending = null;/,
	'the shared unlock is single-flight');
like($biojs, qr/if \(jawnosBiometricUnlockPending\) \{ return jawnosBiometricUnlockPending; \}/,
	'a second caller joins the prompting attempt instead of showing a second Authenticate prompt');
like($biojs, qr/if \(window\.jawnPadlockLocalBusy\) \{ return; \}/,
	'and the frame auto-click stands down while the websocket prompt is answering');

# Health redraws by replacing its whole root, so a fetch begun before an
# unlock can repaint the locked frame as a fresh element after it: that
# frame re-applies the just-minted token instead of prompting again, and
# the auto-prompt cooldown is by mode, not by (replaceable) element.
like($biojs, qr/jawnosBiometricUnlockDone\.key === key && Date\.now\(\) - jawnosBiometricUnlockDone\.at < 15000/,
	'a just-succeeded unlock is reused briefly instead of prompting a second time');
like($biojs, qr/if \(res && res\.ok\) \{ jawnosBiometricUnlockDone = \{ key: key/,
	'only a success is reused, so a cancellation can still be retried at once');
like($biojs, qr/jawnosBiometricAutoAt\[akey\] && Date\.now\(\) - jawnosBiometricAutoAt\[akey\] < 30000/,
	'the auto-prompt cooldown is per mode, surviving a frame replaced by a redraw');

# Each fingerprint button owns its status line. Selecting the shared
# .padlock_fingerprint_status wrote to both lines, so every status
# ("Authenticate to unlock...", "Unlocked. Loading...") printed twice
# under "Use this device's fingerprint".
like($padlock, qr/class="padlock_fingerprint_status padlock_biometric_status"/,
	'the device fingerprint button has its own status line');
like($padlock, qr/class="padlock_fingerprint_status padlock_computer_status"/,
	'and the computer fingerprint button has its own');
unlike($biojs, qr/find\('\.padlock_fingerprint_status'\)/,
	'no handler selects the shared status class any more');
like($biojs, qr/find\('\.padlock_biometric_status'\)\.first\(\)/,
	'the device handler writes only to its own line');
like($biojs, qr/find\('\.padlock_computer_status'\)\.first\(\)/,
	'the computer handler writes only to its own line');
like($padlock, qr/\.no_local_fingerprint \.padlock_computer_status \{ display: none !important; \}/,
	'a hidden computer button hides its status line too');

# The computer's own fprintd reader gets the same automatic head start as the
# phone's bridge: a shown padlock clicks its visible .padlock_fingerprint
# button at once (the server only offers that button where a reader is fitted
# here, and .no_local_fingerprint hides it elsewhere), once per showing under
# its own cooldown key, instead of waiting for a click before fprintd-verify
# starts reading. The locked screen's #locked_fingerprint does likewise, and
# the ask-another-device button goes to this computer's reader first.
like($biojs, qr/find\('\.padlock_fingerprint'\)\.first\(\)[\s\S]*?fp\.is\(':visible'\)/,
	'the auto-start offers this computer\'s fprintd button when it is shown here');
like($biojs, qr/frame\.data\('jawnosComputerFingerprintAuto', 1\)/,
	'and only once per showing of the frame');
like($biojs, qr/var ckey = akey \+ ':computer';/,
	'under its own cooldown key, so it never stacks with the phone prompt');
unlike($biojs, qr/function jawnosLocalBiometricAuto\(\) \{\s*jawnosRevealLocalBiometric\(\);\s*if \(!jawnosLocalBiometricHere\(\)\) \{ return; \}/,
	'and the auto-start no longer stands down without the Android bridge');
like($locked_script, qr/localfp && !window\.JawnBiometricKey[\s\S]*?localfp\.click\(\)/,
	'the locked screen starts this computer\'s reader at once, like the phone bridge');
like($ask, qr/find\('\.padlock_fingerprint'\)\.first\(\)[\s\S]*?fp\[0\]\.click\(\);\s*return;/,
	'and the ask-another-device button goes to this computer\'s reader first');

done_testing();
