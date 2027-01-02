# tests-for: lib/JawnOS/Routes/manager_embedded.pm lib/JawnOS/Controller/manager_embedded.pm lib/JawnOS/Domain/Embedded.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_ws.pm templates/embedded/keyboard.html.ep templates/embedded/body.html.ep public/js/manager/embedded/07_keyboard.js public/js/manager/embedded.js perl/help/topics_configure.pl
# covers:    jkeyboard Slice 2: the Embedded app's keyboard/mouse controls for a
#            Pico 2 W. GET/POST /manager/embedded/hid validate the action
#            allowlist and bounds in the domain, send only over the
#            authenticated /device/ws socket (no BLE fallback), keep a bounded
#            synced audit row (typed text only as a length), and feed the
#            board's ack/err state back from the device websocket handler. The
#            panel has a Keyboard pill with arm/disarm, keys, mouse and a recent
#            command log, and the embedded help topic names the on-screen words.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $read = sub { scalar read_file("$root/$_[0]") };
my $routes   = $read->('lib/JawnOS/Routes/manager_embedded.pm');
my $ctrl     = $read->('lib/JawnOS/Controller/manager_embedded.pm');
my $domain   = $read->('lib/JawnOS/Domain/Embedded.pm');
my $loader   = $read->('lib/JawnOS/Domain/Loader.pm');
my $ws       = $read->('lib/JawnOS/Controller/manager_ws.pm');
my $tpl      = $read->('templates/embedded/keyboard.html.ep');
my $body     = $read->('templates/embedded/body.html.ep');
my $js       = $read->('public/js/manager/embedded/07_keyboard.js');
my $bundle   = $read->('public/js/manager/embedded.js');
my $help     = $read->('perl/help/topics_configure.pl');

# --- routes and actions -----------------------------------------------------
like($routes, qr/\[44801,\s*'get',\s*'\/manager\/embedded\/hid',\s*'action_44801'\]/, 'GET /manager/embedded/hid is routed');
like($routes, qr/\[44802,\s*'post',\s*'\/manager\/embedded\/hid',\s*'action_44802'\]/, 'POST /manager/embedded/hid is routed');
like($ctrl, qr/^sub action_44801\b/m, 'the GET action exists');
like($ctrl, qr/^sub action_44802\b/m, 'the POST action exists');
like($ctrl, qr/&subs::embedded_hid_state\(\{ chip_id => \$chip_id, edt => \$edt \}\)/, 'GET reads the cached HID state');
like($ctrl, qr/&subs::embedded_hid_send\(\\%p\)/, 'POST goes through the domain sender');
like($ctrl, qr/\[ grep \{ defined \$_ && length \$_ \} split \//, 'combo modifier strings are split into a list');
unlike($ctrl, qr/device_ws_write_frame/, 'the controller never builds a device frame itself');

# --- domain: allowlist, bounds, audit and no BLE fallback -------------------
ok($domain =~ /sub embedded_hid_state\b/, 'embedded_hid_state exists');
ok($domain =~ /sub embedded_hid_send\b/, 'embedded_hid_send exists');
ok($domain =~ /sub embedded_hid_note_frame\b/, 'embedded_hid_note_frame exists');
like($loader, qr/embedded_hid_state embedded_hid_send embedded_hid_note_frame/, 'the domain sub names are mapped in Loader.pm');
like($domain, qr/setting => 'hid_audit', subsetting => \$chip_id/, 'the audit row is kept in the synced hid_audit setting per chip');
like($domain, qr/return \{ state => \$state, rows => \$rows \}/, 'audit read returns state and rows');
like($domain, qr/splice\(\@rows, 0, scalar\(\@rows\) - 20\) if \@rows > 20;/, 'audit rows are bounded to 20');
like($domain, qr/t => 'hid',\s*op => \$op,\s*id =>/s, 'the sender builds the HID frame itself');
like($domain, qr/\\A\(\?:arm\|disarm\|off\|release\|release_all\|state\|type\|text\|key\|combo\|move\|wheel\|click\)\\z/, 'the action allowlist is explicit');
like($domain, qr/bad_op/, 'an unknown op is refused');
like($domain, qr/rate_limited/, 'a burst is rate limited');
like($domain, qr/\$state->\{'rate'\}/, 'the rate limit uses a dedicated state list');
like($domain, qr/grep \{ defined \$_ && \$_ > \$now - 5000 \} @\{\$rate\}/, 'the rate window is independent of the display rows');
like($domain, qr/substr\(\$frame->\{'error'\} \|\| 'error', 0, 40\)/, 'ack errors are clipped to 40 chars');
like($domain, qr/\\A\[A-Za-z0-9_-\]\{4,64\}\\z/, 'chip ids are shape-checked before audit read/write');
like($domain, qr/return \$refuse->\('bad_chip'\)/, 'a bad chip id is refused');
like($domain, qr/bad_key/, 'a bad key name is refused');
like($domain, qr/bad_button/, 'a bad mouse button is refused');
like($domain, qr/empty_text/, 'empty typed text is refused');
like($domain, qr/\\x00/, 'NUL bytes are refused');
like($domain, qr/substr\(\$text, 0, 96\)/, 'typed text is capped at 96 characters');
like($domain, qr/summary = 'type ' \. length\(\$text\) \. ' chars'/, 'the audit stores only the typed length, never the text');
unlike($domain, qr/summary => \$text/, 'no audit summary carries raw typed text');
like($domain, qr/HID only travels on the authenticated device socket/, 'the transport boundary is stated');
like($domain, qr/&device_ws_write_frame\(\$chip, \\%frame\)/, 'HID is sent over the device websocket helper');
unlike($domain, qr/bluetooth_sender|ble_send_json|ble_command/, 'no BLE fallback exists for HID commands');
like($domain, qr/not_connected/, 'an absent socket is reported as not_connected');
like($domain, qr/if \(\$op eq 'wheel'\) \{\s*if \(!defined \$frame\{'wheel'\} && defined \$frame\{'dy'\}\) \{ \$frame\{'wheel'\} = \$frame\{'dy'\}; \}\s*\$frame\{'dx'\} = 0;\s*\$frame\{'dy'\} = 0;/s, 'a wheel action never also moves the pointer');
like($domain, qr/\$state->\{'armed'\} = 1;/, 'arm updates the cached armed state');
like($domain, qr/\$state->\{'armed'\} = 0;/, 'disarm clears the cached armed state');

# --- board ack/err feeds state ---------------------------------------------
like($domain, qr/foreach my \$k \( qw\(armed begun host down\) \)/, 'ack notes read the board state fields');
like($domain, qr/\$st->\{'last_ack'\} = \$op;/, 'a good ack is recorded');
like($domain, qr/\$st->\{'last'\} = "\$err";/, 'an error ack is recorded');
like($ws, qr/elsif \(\$t eq 'ack' \|\| \$t eq 'err'\) \{/, 'the device websocket handles HID err frames too');
like($ws, qr/&subs::embedded_hid_note_frame\(\$chip_id, \$m\);/, 'device websocket stores HID acks/errors');

# --- panel template and body ------------------------------------------------
ok(length $tpl > 800, 'the keyboard template exists');
like($tpl, qr/id="embedded_keyboard" data-chip="<%= \$chip_id %>" data-edt="<%= \$edt %>"/, 'the template carries chip and edt');
like($tpl, qr/id="embedded_hid_state"/, 'there is a live state line');
like($tpl, qr/id="embedded_hid_arm"/, 'there is an Arm button');
like($tpl, qr/id="embedded_hid_disarm"/, 'there is a Disarm button');
like($tpl, qr/id="embedded_hid_release"/, 'there is a Release all button');
like($tpl, qr/id="embedded_hid_refresh"/, 'there is a Refresh button');
like($tpl, qr/id="embedded_hid_text" maxlength="96"/, 'the text box is capped at 96');
like($tpl, qr/id="embedded_hid_send_text"/, 'there is a Send text button');
like($tpl, qr/class="embedded_hid_key" data-key="Enter"/, 'there are key buttons');
like($tpl, qr/class="embedded_hid_combo" data-mods="ctrl" data-key="c"/, 'there are combination buttons');
like($tpl, qr/class="embedded_hid_move" data-dx="30"/, 'there are mouse move buttons');
like($tpl, qr/class="embedded_hid_click" data-button="left"/, 'there are mouse click buttons');
like($tpl, qr/class="embedded_hid_wheel" data-dy="-3"/, 'there are wheel buttons');
like($tpl, qr/id="embedded_hid_log"/, 'there is a recent command log');
like($tpl, qr/&subs::ui\('Keyboard and mouse'\)/, 'the panel wording is translatable');
unlike($tpl, qr/onclick=/i, 'no inline onclick handlers are added');
like($body, qr/data-pill="keyboard"[^>]*aria-controls="embedded_pill_keyboard"/, 'the pill bar gains a Keyboard pill');
like($body, qr/<% if \(\$edt eq 'microcontroller'\) \{ %>\s*<section id="embedded_pill_keyboard"/s, 'the keyboard section is shown for a board');
like($body, qr/include 'embedded\/keyboard', chip_id => \$chip_id, edt => \$edt/, 'the body includes the keyboard template');

# --- JS part ---------------------------------------------------------------
like($bundle, qr/07_keyboard\.js - the Pico keyboard\/mouse controls and audit log/, 'the bundle index lists the part');
like($js, qr/url: '\/manager\/embedded\/hid',\s*type: 'GET'/, 'the part loads state from GET hid');
like($js, qr/url: '\/manager\/embedded\/hid',\s*type: 'POST'/, 'the part posts actions to POST hid');
like($js, qr/embeddedHidSend\('arm'/, 'Arm posts arm');
like($js, qr/embeddedHidSend\('disarm'/, 'Disarm posts disarm');
like($js, qr/embeddedHidSend\('release_all'/, 'Release all posts release_all');
like($js, qr/embeddedHidSend\('type'/, 'Send text posts type');
like($js, qr/embeddedHidSend\('key'/, 'key buttons post key');
like($js, qr/embeddedHidSend\('combo'/, 'combo buttons post combo');
like($js, qr/embeddedHidSend\('move'/, 'move buttons post move');
like($js, qr/embeddedHidSend\('click'/, 'click buttons post click');
like($js, qr/embeddedHidSend\('wheel'/, 'wheel buttons post wheel');
like($js, qr/\.text\(/, 'the log renders values as text, not HTML');
unlike($js, qr/\.html\(/, 'the keyboard log never injects markup');
like($js, qr/embedded_pill\[data-pill="keyboard"\]/, 'opening the pill refreshes the state');

# --- help topic ------------------------------------------------------------
like($help, qr/templates => \[[^\]]*'templates\/embedded\/keyboard\.html\.ep'/, 'the embedded help topic names the new template');
like($help, qr/controls => \[[^\]]*'Keyboard'/, 'the help controls list names the Keyboard pill');
like($help, qr/controls => \[[^\]]*'Arm'/, 'the help controls list names Arm');
like($help, qr/controls => \[[^\]]*'Disarm'/, 'the help controls list names Disarm');
like($help, qr/controls => \[[^\]]*'Release all'/, 'the help controls list names Release all');
like($help, qr/controls => \[[^\]]*'Send text'/, 'the help controls list names Send text');
like($help, qr/A Pico board also has a Keyboard pill\. Armed, the Pico acts as a USB keyboard and mouse/, 'the help body explains the Keyboard pill');
like($help, qr/typed text is never stored in that list, only its length/, 'the help says typed text is not stored');
like($help, qr/open the Keyboard pill, press Arm/, 'the help steps say how to use it');

done_testing();
