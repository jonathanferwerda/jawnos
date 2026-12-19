# tests-for: scripts/jawnos_bluetooth.pl lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Routes/manager_misc2.pm lib/JawnOS/Manager/Part08.pm lib/JawnOS/Manager/Part28.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm templates/apps/network.html.ep templates/apps/network/controller.html.ep public/js/manager/network.js public/js/manager/network/02_tabs_bluetooth_remote.js public/js/manager/remote_input/01_remote_control_iife.js public/js/manager/taskbar_network.js public/js/manager/taskbar_edit.js public/css/manager.css public/css/keyboard.css perl/help/topics_web.pl
# covers:    The Network app's Bluetooth tab and Remote Machines tab, the
#            Bluetooth helper's fixed command set and parsers behind a fake
#            bluetoothctl, the scroll limits, and the taskbar's Bluetooth read.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use Mojo::JSON qw(decode_json);
use Symbol qw(gensym);

my $root = "$FindBin::Bin/..";

sub source {
	my ($path) = @_;
	my $text = read_file("$root/$path");
	return defined $text ? $text : '';
}

# --- the helper's fixed command set -----------------------------------------
my $script = "$root/scripts/jawnos_bluetooth.pl";
ok(-f $script, 'the Bluetooth helper exists');

my $scratch = tempdir(CLEANUP => 1);
my $empty = "$scratch/empty";
my $fake = "$scratch/bin";
make_path($empty);
make_path($fake);

sub write_exe {
	my ($path, $body) = @_;
	open my $fh, '>', $path or die "cannot write $path: $!";
	print $fh "#!/bin/sh\n$body\n";
	close $fh;
	chmod 0755, $path or die "cannot chmod $path: $!";
}

write_exe("$fake/bluetoothctl", <<'FAKE_BLUETOOTHCTL');
case "$*" in
	"show")
		printf 'Controller 00:11:22:33:44:55 (public)\n\tName: jawn-host\n\tAlias: jawn-host\n\tPowered: yes\n\tDiscoverable: no\n'
		;;
	"devices")
		printf 'Device AA:BB:CC:DD:EE:01 Headphones\n'
		printf 'Device AA:BB:CC:DD:EE:02 Keyboard\n'
		printf 'Device AA:BB:CC:DD:EE:03 Untrusted Pad\n'
		;;
	"info AA:BB:CC:DD:EE:01")
		printf 'Device AA:BB:CC:DD:EE:01 (public)\n\tName: Headphones\n\tAlias: Headphones\n\tIcon: audio-headphones\n\tPaired: yes\n\tTrusted: yes\n\tConnected: yes\n'
		;;
	"info AA:BB:CC:DD:EE:02")
		printf 'Device AA:BB:CC:DD:EE:02 (public)\n\tName: Keyboard\n\tAlias: Keyboard\n\tIcon: input-keyboard\n\tPaired: yes\n\tTrusted: no\n\tConnected: no\n'
		;;
	"info AA:BB:CC:DD:EE:03")
		printf 'Device AA:BB:CC:DD:EE:03 (public)\n\tName: Untrusted Pad\n\tAlias: Untrusted Pad\n\tIcon: input-gaming\n\tPaired: no\n\tTrusted: no\n\tConnected: no\n'
		;;
	"pair AA:BB:CC:DD:EE:0F")
		printf 'Failed to pair: org.bluez.Error.AuthenticationFailed\n' >&2
		exit 1
		;;
	*"scan on"*|"scan off"|"power on"|"power off")
		exit 0
		;;
	"pair "*|"connect "*|"disconnect "*|"trust "*|"remove "*)
		exit 0
		;;
	*)
		exit 1
		;;
esac
FAKE_BLUETOOTHCTL

sub run_bt {
	my %opt = @_;
	local $ENV{'PATH'} = defined $opt{'path'} ? $opt{'path'} : $fake;
	local $ENV{'HOME'} = $scratch;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $script, @{ $opt{'args'} || [] });
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

sub answer {
	my ($rc, $out, $err, $what) = @_;
	is($rc, 0, "$what exits 0");
	my $data = eval { decode_json($out) };
	unless (ref $data eq 'HASH') {
		BAIL_OUT("$what did not print one JSON object: " . ($err || $out));
	}
	return $data;
}

sub expect_error {
	my ($want, $what, %opt) = @_;
	my ($rc, $out, $err) = run_bt(%opt);
	my $data = answer($rc, $out, $err, $what);
	is($data->{'ok'}, 0, "$what reports ok 0");
	is($data->{'error'}, $want, "$what says why");
	return $data;
}

{
	my ($rc, $out) = run_bt('args' => ['__no_such_command__']);
	my $data = answer($rc, $out, '', 'an unknown command');
	is($data->{'error'}, 'Unknown Bluetooth command.', 'an unknown command is named');
}

expect_error('That device address is not valid.', 'pair with a malformed address',
	args => ['pair', 'not-a-mac']);
expect_error('Scanning can only be turned on or off.', 'scan with a bad state',
	args => ['scan', 'maybe']);
expect_error('The adapter can only be turned on or off.', 'power with a bad state',
	args => ['power', 'maybe']);
expect_error('Bluetooth is not available (bluetoothctl was not found).',
	'status with no bluetoothctl', args => ['status'], path => $empty);
expect_error('Bluetooth is not available (bluetoothctl was not found).',
	'pair with no bluetoothctl', args => ['pair', 'AA:BB:CC:DD:EE:01'], path => $empty);

# A bluetoothctl that fails for a reason other than "no adapter" is an error,
# not an empty list; a machine with no adapter is still a normal answer.
my $fail = "$scratch/fail";
my $noadapter = "$scratch/noadapter";
make_path($fail);
make_path($noadapter);
write_exe("$fail/bluetoothctl", q{printf 'Failed to open Bluetooth socket\n' >&2; exit 1});
write_exe("$noadapter/bluetoothctl", <<'SH');
case "$*" in
	"show") printf 'No default controller available\n' >&2; exit 1 ;;
	*) exit 1 ;;
esac
SH

{
	my ($rc, $out) = run_bt('args' => ['status'], path => $fail);
	my $data = answer($rc, $out, '', 'status with a failing bluetoothctl');
	is($data->{'ok'}, 0, 'a failing bluetoothctl reports ok 0');
	like($data->{'error'}, qr/Bluetooth socket/, 'and its reason reaches the caller');
}

{
	my ($rc, $out) = run_bt('args' => ['status'], path => $noadapter);
	my $data = answer($rc, $out, '', 'status with no adapter');
	is($data->{'ok'}, 1, 'a machine with no adapter is a normal answer');
	is($data->{'adapter'}->{'present'}, 0, 'with no adapter present');
	is_deeply($data->{'connected'}, [], 'no connected devices');
	is_deeply($data->{'paired'}, [], 'no paired devices');
	is_deeply($data->{'found'}, [], 'and nothing found');
}

# --- status parsing ----------------------------------------------------------
{
	my ($rc, $out) = run_bt('args' => ['status']);
	my $data = answer($rc, $out, '', 'status');
	is($data->{'ok'}, 1, 'status succeeds behind the fake');
	is($data->{'adapter'}->{'present'}, 1, 'the adapter is present');
	is($data->{'adapter'}->{'powered'}, 1, 'and powered');
	is($data->{'adapter'}->{'discoverable'}, 0, 'and not discoverable');
	is($data->{'adapter'}->{'address'}, '00:11:22:33:44:55', 'the adapter address is kept');
	is($data->{'adapter'}->{'name'}, 'jawn-host', 'the adapter alias is kept');

	my $found = $data->{'found'};
	is(scalar @{$found}, 3, 'every known device is listed');
	my %by_name = map { $_->{'name'} => $_ } @{$found};
	ok($by_name{'Headphones'}, 'a device name is read from info');
	is($by_name{'Headphones'}->{'address'}, 'AA:BB:CC:DD:EE:01', 'with its address');
	is($by_name{'Headphones'}->{'connected'}, 1, 'and connected state');
	is($by_name{'Headphones'}->{'paired'}, 1, 'and paired state');
	is($by_name{'Headphones'}->{'trusted'}, 1, 'and trusted state');
	is($by_name{'Headphones'}->{'icon'}, 'audio-headphones', 'and its icon');
	is($by_name{'Keyboard'}->{'paired'}, 1, 'a paired device is called paired');
	is($by_name{'Keyboard'}->{'connected'}, 0, 'and not connected');
	ok(!exists $by_name{'Keyboard'}->{'icon'} || $by_name{'Keyboard'}->{'icon'} eq 'input-keyboard',
		'an icon is carried when info has one');

	is(scalar @{ $data->{'connected'} }, 1, 'only the connected device is in the connected list');
	is($data->{'connected'}->[0]->{'name'}, 'Headphones', 'and it is the headphones');
	is(scalar @{ $data->{'paired'} }, 2, 'both paired devices are in the paired list');
}

# --- the actions -------------------------------------------------------------
{
	my ($rc, $out) = run_bt('args' => ['pair', 'AA:BB:CC:DD:EE:01']);
	my $data = answer($rc, $out, '', 'pair');
	is($data->{'ok'}, 1, 'pair succeeds');
	is($data->{'message'}, 'Paired with AA:BB:CC:DD:EE:01.', 'and names the device');
}

{
	my ($rc, $out) = run_bt('args' => ['remove', 'AA:BB:CC:DD:EE:01']);
	my $data = answer($rc, $out, '', 'remove');
	is($data->{'ok'}, 1, 'remove succeeds');
	is($data->{'message'}, 'Forgot AA:BB:CC:DD:EE:01.', 'and says it was forgotten');
}

{
	my ($rc, $out) = run_bt('args' => ['connect', 'AA:BB:CC:DD:EE:0F']);
	my $data = answer($rc, $out, '', 'connect');
	is($data->{'ok'}, 1, 'connect succeeds');
}

{
	my ($rc, $out) = run_bt('args' => ['pair', 'AA:BB:CC:DD:EE:0F']);
	my $data = answer($rc, $out, '', 'a failed pair');
	is($data->{'ok'}, 0, 'a failed pair reports ok 0');
	like($data->{'error'}, qr/AuthenticationFailed/, 'and bluetoothctl\'s reason reaches the caller');
}

{
	my ($rc, $out) = run_bt('args' => ['scan', 'on']);
	my $data = answer($rc, $out, '', 'scan on');
	is($data->{'ok'}, 1, 'scan on succeeds');
	is($data->{'scanning'}, 1, 'and reports scanning');
}

{
	my ($rc, $out) = run_bt('args' => ['power', 'on']);
	my $data = answer($rc, $out, '', 'power on');
	is($data->{'ok'}, 1, 'power on succeeds');
	is($data->{'powered'}, 1, 'and reports powered');
}

# --- the route and action wiring --------------------------------------------
my $routes = source('lib/JawnOS/Routes/manager_misc2.pm');
like($routes, qr/\[\s*7849\s*,\s*'get'\s*,\s*'\/manager\/network\/bluetooth\/status'\s*,\s*'action_7849'\s*\]/,
	'the Bluetooth status route is registered');
like($routes, qr/\[\s*7852\s*,\s*'post'\s*,\s*'\/manager\/network\/bluetooth\/scan'\s*,\s*'action_7852'\s*\]/,
	'the Bluetooth scan route is registered');
like($routes, qr/\[\s*7855\s*,\s*'post'\s*,\s*'\/manager\/network\/bluetooth\/action'\s*,\s*'action_7855'\s*\]/,
	'the Bluetooth action route is registered');

my $controller = source('lib/JawnOS/Controller/manager_misc2.pm');
like($controller, qr/^sub action_7849\b/m, 'the status action exists');
like($controller, qr/^sub action_7852\b/m, 'the scan action exists');
like($controller, qr/^sub action_7855\b/m, 'the action route exists');
like($controller, qr/bluetooth_helper\(\['status'\]\)/, 'the status action calls the Bluetooth helper');
like($controller, qr/bluetooth_helper\(\['scan'/, 'the scan action calls the Bluetooth helper');
like($controller, qr/\[\^?0-9A-Fa-f:\]\{17\}/, 'the controller validates a MAC before the helper runs');

my $part08 = source('lib/JawnOS/Manager/Part08.pm');
like($part08, qr/^sub bluetooth_helper\b/m, 'the Bluetooth helper is a Manager helper');
like(source('lib/JawnOS/Manager/Index.pm'),
	qr/'bluetooth_helper'\s*=>\s*'JawnOS\/Manager\/Part08\.pm'/, 'and is in the name index');
like(source('lib/JawnOS/Manager/Declarations.pm'), qr/^sub bluetooth_helper;/m,
	'and is forward-declared');

# --- the tabs, the lists and the scroll limits ------------------------------
my $template = source('templates/apps/network.html.ep');
like($template, qr/data-network-tab="network"/, 'the Network tab exists');
like($template, qr/data-network-tab="bluetooth"/, 'the Bluetooth tab exists');
like($template, qr/data-network-tab="remote"/, 'the Remote Machines tab exists');
like($template, qr/id="network_panel_bluetooth"/, 'the Bluetooth panel exists');
like($template, qr/id="network_panel_remote"/, 'the Remote Machines panel exists');
like($template, qr/id="network_bluetooth_power"/, 'the adapter power toggle exists');
like($template, qr/id="network_bluetooth_scan"/, 'the Bluetooth Scan button exists');
like($template, qr/id="network_bluetooth_connected"/, 'the connected list exists');
like($template, qr/id="network_bluetooth_paired"/, 'the paired list exists');
like($template, qr/id="network_bluetooth_found"/, 'the found list exists');
like($template, qr/id="network_bluetooth_jawnos"/, 'the JawnOS devices list exists');
like($template, qr/ble_device_listing/, 'the JawnOS list comes from the BLE listing');
like($template, qr/remote_manager_open/, 'a remote machine can open its Manager');
like($template, qr/network_remote_toggle/, 'and its Remote control accordion toggle');
like($template, qr/id="remote_control"/, 'the shared remote control panel is in the tab');
like($template, qr/remote_control_machine_select/, 'a hidden machine list feeds it');
like($template, qr/setting_grabber\(\{ app => 'me', setting => 'remote_control_input' \}\)/,
	'the remote input switch is restored from its setting');
like($template, qr/Ctrl\+Super\+F11/, 'the panel names the way back');
like($template, qr/id="remote_input_probe"/, 'a Trace input switch is in the accordion');
my $remote_input_js = source('public/js/manager/remote_input/01_remote_control_iife.js');
like($remote_input_js, qr/e\.code === 'F11' && e\.ctrlKey && e\.metaKey/,
	'Ctrl+Super+F11 is read before every other key guard');
like($remote_input_js, qr/function hardStop/, 'and clears the hold, the lock and the switch');
like($remote_input_js, qr/function modifierKey/, 'a held modifier has a keysym');
like($remote_input_js, qr/modifierKey\(e\.code\)/, 'and is sent on keydown and keyup');
like($remote_input_js, qr/R\.hasPointerEvents/, 'a click is not sent twice when Pointer Events exist');
like($remote_input_js, qr/function armed/, 'the edge is armed only while the accordion is open');
unlike($remote_input_js, qr/!R\.useSocket/, 'the manager socket is used from the first batch, not after a hello');
like($remote_input_js, qr/t: 'move_rel'/, 'the pointer travels as relative steps');
like($remote_input_js, qr/R\.edgeTimer = setTimeout/, 'a pointer held at the edge takes on a timer');
like($remote_input_js, qr/R\.reenter/, 'a return must leave the edge before re-entering');
like($remote_input_js, qr/clipboardImageArrived/, 'an image clipboard arrives');
like($remote_input_js, qr/kind: 'image'/, 'and an image clipboard is sent');
like($remote_input_js, qr/MAX_CLIPBOARD_IMAGE/, 'with a size cap');
like($remote_input_js, qr/function screenScale\(target, source\)/, 'a relative step is scaled to the target screen');
like($remote_input_js, qr/screenScale\(R\.screen, \{ width: srcW, height: srcH \}\)/, 'by the two screens\' ratio');
like($remote_input_js, qr/function traceBatch\(batch\)/, 'and a probe can trace a batch');
my $part28 = source('lib/JawnOS/Manager/Part28.pm');
like($part28, qr/move_rel[\s\S]{0,400}?remote_input_clamp_delta/,
	'relative moves are summed on the peer');
like($part28, qr/Mojo::IOLoop->recurring\(5/, 'the control socket sends a keepalive');
like($part28, qr/\$now - \$entry->\{'dialing_at'\} > 10/, 'a stale control-socket dial is retried');
like($part28, qr/sub remote_input_send[\s\S]{0,900}?remote_input_socket_for[\s\S]{0,400}?remote_input_http/,
	'the batch dials in the worker that serves the page and falls back to the signed route');
like($part28, qr/sub remote_input_queue[\s\S]{0,400}?480/,
	'and is held in a bounded queue until the peer says hello');
my $remote_route = source('lib/JawnOS/Controller/manager_misc11.pm');
like($remote_route, qr/\(\$m->\{'t'\} \|\| ''\) eq 'hello'/,
	'the target answers a hello asked for after the upgrade');
like($part28, qr/REMOTE_IMAGE_MAX/, 'a clipboard image is bounded');
like(source('public/js/manager/network/02_tabs_bluetooth_remote.js'), qr/jawnosRemoteInputRelease/,
	'closing the accordion lets go of the hold');
like(source('public/js/manager/network/02_tabs_bluetooth_remote.js'), qr/function networkRemoteControlOpen/, 'the accordion moves it under the row');
like($template, qr/remote_machine_lister/, 'Remote Machines uses the same lister as the keyboard');

my $tabs = source('public/js/manager/network/02_tabs_bluetooth_remote.js');
like($tabs, qr/localStorage\.getItem\(network_tab_storage\)/, 'the last tab is read from localStorage');
like($tabs, qr/localStorage\.setItem\(networkTabStorageKey\(w\), tab\)/, 'and written back through the window key');
like($tabs, qr/function networkTabStorageKey/, 'a second Network window gets its own tab key');
like($tabs, qr/\.wind\[app="network"\]'\)\.length > 1/, 'the extra key appears only when a second window is open');
like($tabs, qr/st\.tab = tab/, 'the live window remembers its pill in its slot');
like($tabs, qr/function networkTabRestore/, 'the remembered tab is restored when a window render lands');
like($tabs, qr/MutationObserver/, 'a late server render is watched for after the lazy script runs');
like($tabs, qr/networkTabShow\(networkTabStored\(w\), false, w\)/, 'the restore paints that window only');
like($tabs, qr/root\.find\('\.network_tab_panel'\)/, 'tab switching is scoped to its own window');
like($tabs, qr/networkTabShow\(tab, true, networkWind\(this\)\)/, 'a tab click remembers and scopes to the clicked window');
like($tabs, qr/bluetooth\/status/, 'the tab reads the Bluetooth status route');
like($tabs, qr/bluetooth\/action/, 'and posts Bluetooth actions');
like($tabs, qr/bluetooth\/scan/, 'and scans');
like(source('public/js/manager/network.js'), qr/02_tabs_bluetooth_remote\.js/,
	'the index names the new part');

like($template, qr/\.network_list\s*\{[^}]*max-height[^}]*overflow-y:auto/s,
	'a list has a vertical scroll limit');
like($template, qr/#network_wifi_state[^{]*\{[^}]*max-height[^}]*overflow-y:auto/s,
	'the Wi-Fi state box scrolls');
like($template, qr/#network_wifi_list[^{]*\{[^}]*max-height[^}]*overflow-y:auto/s,
	'the Wi-Fi list scrolls');
like($template, qr/#network_saved_list[^{]*\{[^}]*max-height[^}]*overflow-y:auto/s,
	'the saved list scrolls');
like($template, qr/#network_vpn_content[^{]*\{[^}]*max-height[^}]*overflow-y:auto/s,
	'the VPN list scrolls');
like($template, qr/\.network_android_list[^{]*\{[^}]*max-height[^}]*overflow-y:auto/s,
	'the Android list scrolls');
like($template, qr/\.network_bluetooth_list\s*\{[^}]*max-height[^}]*overflow-y:auto/s,
	'the Bluetooth lists scroll');
like($template, qr/\.network_remote_list\s*\{[^}]*max-height[^}]*overflow:auto/s,
	'the Remote Machines table scrolls both ways');
like($template, qr/#network_panel_remote\s*\{[^}]*flex:1 1 auto/s,
	'the Remote Machines tab fills the room under the tabs');
like($template, qr/#network_panel_remote \.network_remote_list\s*\{[^}]*max-height:none/s,
	'and its table grows instead of stopping at 300px');
like($template, qr/\.network_table_wrap\s*\{\s*width:100%;\s*overflow-x:auto;/, 
	'table wrappers keep horizontal scrolling');

# --- the taskbar widget reads Bluetooth too ---------------------------------
my $taskbar = source('public/js/manager/taskbar_network.js');
like($taskbar, qr{url: '/manager/network/status'}, 'the widget still reads the network status');
like($taskbar, qr{url: '/manager/network/bluetooth/status'}, 'and reads Bluetooth separately');
like($taskbar, qr/function jawnosNetworkTaskbarBluetooth\(/, 'it has a Bluetooth renderer');
like($taskbar, qr/jawnosNetworkTaskbarBluetoothConnected\(/, 'it finds a connected device');
like($taskbar, qr/taskbar_network_bluetooth/, 'it names the Bluetooth glyph');
like($taskbar, qr/bluetooth_name/, 'and appends the connected name');
like(source('public/js/manager/taskbar_edit.js'), qr/taskbar_network_bluetooth/,
	'the widget builder carries the glyph');
my $css = source('public/css/manager.css');
like($css, qr/\.taskbar_network_bluetooth/, 'the glyph has a style');
like($css, qr/\[bluetooth=on\].*taskbar_network_bluetooth/s, 'and lights up when connected');

# --- the Wi-Fi join --------------------------------------------------------
my $app_js = source('public/js/manager/network.js');
my $wifi_actions = source('public/js/manager/network/01_wifi_vpn_android.js');
like($wifi_actions, qr/jawnosPasswordPrompt\(/, 'the app asks for a passphrase in the house dialog');
unlike($app_js, qr/type="password"/, 'and leaves no passphrase field in the scan list');
like($taskbar, qr/jawnosPasswordPrompt\(/, 'the widget asks the same way');
unlike($taskbar, qr/type="password"/, 'and leaves no passphrase field in its list');
like($app_js, qr/function networkScanOrder/, 'the app puts the connected network first');
like($app_js, qr/network_wifi_row_disconnect/, 'and turns its Connect button into Disconnect');
like($app_js, qr/networkScanCacheGet/, 'the app reuses a scan less than thirty seconds old');
like($app_js, qr/jawnosNetworkScanFresh\(iface, 30000\)/, 'and asks for that thirty-second limit');
like($taskbar, qr/function jawnosNetworkScanFresh/, 'the widget owns the shared scan cache');
like($taskbar, qr/jawnosNetworkScanFresh\(iface\.name, 30000\)/, 'with the same thirty-second limit');
like($taskbar, qr/jawnosNetworkTaskbarOrder/, 'the widget puts the connected network first');
like($taskbar, qr/taskbar_network_panel_disconnect/, 'and disconnects from that row');
like($taskbar, qr/taskbar_network_saved_toggle/, 'Saved networks is an accordion in the widget');
like($template, qr/data-connected=/, 'the app template carries the Connected label');

# --- the help topic names the new tabs and the widget ------------------------
{
	no warnings 'once';
	require "$root/perl/help.pl";
	my $body = join(' ', @{ $help::topic{'network'}->{'body'} });
	like($body, qr/five tabs/, 'the topic names the tabs');
	like($body, qr/P2P/, 'the topic explains the P2P tab');
	like($body, qr/Controller/, 'the topic explains the Controller tab');
	like($body, qr/Bluetooth/, 'the topic explains Bluetooth');
	like($body, qr/Remote Machines/, 'the topic explains Remote Machines');
	like($body, qr/scroll/, 'the topic explains the scroll limits');
	like($body, qr/Bluetooth glyph/, 'the topic names the widget\'s Bluetooth glyph');
	like($body, qr/Music, Server and Tab stay at the top/, 'the topic explains the Controller anchors');
}


like($template, qr/data-network-tab="controller"/, 'the Network has a Controller tab');
like($template, qr/network_panel_controller/, 'and its panel');
like(source('public/js/manager/network/02_tabs_bluetooth_remote.js'), qr/tab === 'controller'/, 'the tab is a valid Network tab');


# --- the 500 on /manager/network: the Controller partial's sockets ----------
# The partial is an include, so a lexical in the parent template could not reach
# it and the render died with "Global symbol $websockets requires explicit
# package name". The action now puts the list in the stash for the include.
my $action = source('lib/JawnOS/Controller/manager_misc2.pm');
like($action, qr/render_to_string\(template => 'apps\/network', websockets => \$websockets(?:,|\s*\))/,
	'the Network action passes the socket list into the template');
unlike($template, qr/my \$websockets =/,
	'the parent template no longer wraps it in a lexical the include cannot see');
like(source('templates/apps/network/controller.html.ep'), qr/\@\{\$websockets \|\| \[\]\}/,
	'the Controller partial tolerates an empty stash entry');

# --- the widget's VPN switch -------------------------------------------------
like($taskbar, qr/\.addClass\('taskbar_network_panel_vpn_button'\)\.attr\('status', 'off'\)/,
	'the quick panel builds a VPN switch beside Scan');
like($taskbar, qr/name \+ ' ' \+ jawnosT\('VPN'\)/,
	'the button names the machine carrying the traffic while it is on');
like($taskbar, qr/localStorage\.setItem\('vpn_exit', ip\)/,
	'and remembers that machine for the next press');
like($taskbar, qr{/manager/tailnet/exit},
	'it sets the exit node through the existing route');
like($taskbar, qr/JawnVPN\.setExitNode/,
	'and uses the Android bridge when it has one');
like($taskbar, qr/jawnosVpnNodes\(status\)/,
	'it only offers machines that are online exit nodes');


# --- the Controller keeps the three page sockets on top ----------------------
my $controller_tpl = source('templates/apps/network/controller.html.ep');
like($controller_tpl, qr/foreach my \$app \( qw\/music server tab\/ \)/,
	'Music, Server and Tab are drawn first, in that order');
like($controller_tpl, qr/class="network_socket_anchor"/, 'each anchor is its own row');
like($controller_tpl, qr/<span class="neighbours" app="<%= \$app %>".*?><\/span>/,
	'each anchor carries the neighbour span the heartbeat fills');
like($controller_tpl, qr/id="everything_socket"/, 'Everything is the row the beat grows');
like($controller_tpl, qr/stayingAliveNow\('server'\)/, 'the tab asks for a beat as it opens');

# --- the accordion shows the shared panel again ------------------------------
my $keyboard_css = source('public/css/keyboard.css');
unlike($keyboard_css, qr/#remote_control\s*\{[^}]*display\s*:\s*none/s,
	'the retired keyboard panel no longer hides the Network accordion');
my $remote_js = source('public/js/manager/network/02_tabs_bluetooth_remote.js');
like($remote_js, qr/panel\.removeAttr\('hidden'\)/, 'opening the accordion shows the panel');
like($remote_js, qr/slot\.append\(panel\)/, 'and moves it under the row');
like($remote_js, qr/slot_row\.removeAttr\('hidden'\)/, 'and unhides the slot row');


# --- the Controller opens on its saved picture -------------------------------
my $routes2 = source('lib/JawnOS/Routes/manager_misc2.pm');
like($routes2, qr{\[7846, 'get', '/manager/controller/snapshot', 'action_7846'\]},
	'the snapshot route is registered');
my $action2 = source('lib/JawnOS/Controller/manager_misc2.pm');
like($action2, qr/sub action_7846 \{/, 'the snapshot action exists');
like($action2, qr/my \$browser_tab_id = \$c->param\('browser_tab_id'\)/, 'keyed by the caller\'s browser tab');
like($action2, qr/cache_get\(\{ app => 'controller', context => 'beat_' . \$app, subcontext => \$key \}\)/,
	'it reads the saved anchor beats for this tab');
my $remote_js2 = source('public/js/manager/network/02_tabs_bluetooth_remote.js');
like($remote_js2, qr{\$\.getJSON\('/manager/controller/snapshot'}, 'the tab asks for the saved picture');
like($remote_js2, qr/browser_tab_id: sessionStorage.getItem\('browser_tab_id'\)/, 'and sends its own tab id');
like($remote_js2, qr/function networkControllerSnapshotApply\(\)/, 'and applies it before the beat');
like($remote_js2, qr/function networkControllerBeatStart\(\)/, 'a faster beat keeps the tab live');
like($remote_js2, qr/\}, 5000\);/, 'at five seconds');
like($remote_js2, qr/never overwrite it with the cache/,
	'a live beat that landed first wins over the saved picture');

# --- the management switch and the saved profile -----------------------------
my $manage_routes = source('lib/JawnOS/Routes/manager_misc2.pm');
like($manage_routes, qr{\[7865, 'post', '/manager/network/manage', 'action_7865'\]},
	'the management switch has a route');
like($manage_routes, qr{\[7867, 'post', '/manager/network/profile', 'action_7867'\]},
	'a profile can be saved');
like($manage_routes, qr{\[7869, 'post', '/manager/network/profile/remove', 'action_7869'\]},
	'and removed');
like($manage_routes, qr{\[7871, 'post', '/manager/network/apply', 'action_7871'\]},
	'Apply now has a route');

my $manage_actions = source('lib/JawnOS/Controller/manager_misc2.pm');
like($manage_actions, qr/^sub action_7865 \{/m, 'the management action exists');
like($manage_actions, qr/^sub action_7867 \{/m, 'the profile save action exists');
like($manage_actions, qr/^sub action_7869 \{/m, 'the profile remove action exists');
like($manage_actions, qr/^sub action_7871 \{/m, 'the apply action exists');
like($manage_actions, qr/network_manage_set\(\$manage\)/, 'the switch calls the domain setter');
like($manage_actions, qr/&subs::network_status\(\)/, 'the status answer asks the domain once');
like($manage_actions, qr/&network_helper\(\['status'\]\)/, 'and keeps the helper fallback');
like($manage_actions, qr/my \$manage = eval \{ &subs::network_config\(\)->\{'manage'\} \}/,
	'the connect reads the management setting');
like($manage_actions, qr/my \$secure = \(\$c->param\('secure'\)/,
	'and whether the network is secured');
like($manage_actions, qr/\$mode = \$manage \? 'store' : 'none'/,
	'and chooses store or none for a typed passphrase');
like($manage_actions, qr/elsif \(\$manage && \$secure\) \{ \$mode = 'use'; \}/,
	'and the stored secret for a saved secured network');
like($manage_actions, qr/network_profile_set\('wifi', \$ssid/,
	'a successful connect saves the profile for the watch');
like(source('public/js/manager/network/01_wifi_vpn_android.js'), qr/secure: secure/,
	'the app tells the connect whether the network is secured');
like(source('public/js/manager/network/01_wifi_vpn_android.js'), qr/response\.warning/,
	'and says when the passphrase could not be sealed');
like($taskbar, qr/secure: \(row\.attr\('data-saved'\)/,
	'the widget does too');
like($taskbar, qr/response\.warning/,
	'and says when the passphrase could not be sealed');
like($manage_actions, qr/\$c->stash\('manage_on' => \$manage_on\)/,
	'the window hands the saved switch to the template');

like($template, qr/id="network_manage"/, 'the management checkbox exists');
like($template, qr/JawnOS manages networking/, 'and is labelled in the on-screen words');
like($template, qr/id="network_apply"/, 'the Apply now button exists');
like($template, qr/id="network_manager_note"/, 'the manager note exists');
like($template, qr/\$manage_on \? ' checked' : ''/, 'the checkbox starts from the saved setting');

my $manage_js = source('public/js/manager/network.js');
like($manage_js, qr/\$\(document\)\.on\('change', '#network_manage'/,
	'the index binds the management change');
like($manage_js, qr/networkPost\('manage', \{ manage: on \}/,
	'and posts the new setting');
like($manage_js, qr/networkPost\('apply', \{\}/, 'the Apply now button posts the apply route');
like($manage_js, qr/function networkRenderManager/, 'the index renders the manager note');
like($manage_js, qr/config\.manage/, 'it reads the saved switch from the status answer');
like($manage_js, qr/JawnOS is applying saved addresses through \{0\}\./,
	'and names the stack JawnOS is using');
like($manage_js, qr/JawnOS does not manage networking\./,
	'and says when JawnOS leaves the stack alone');
like($manage_js, qr/Passphrases cannot be stored encrypted/,
	'and warns when a secret cannot be sealed');

# --- wired profiles in the panel ---------------------------------------------
like($manage_actions, qr/lc\(\$kind\) eq 'default'/,
	'the profile route can edit the default block');
like($manage_actions, qr/&subs::network_default_set\(/,
	'which writes the default setter');
like($manage_actions, qr/&subs::network_apply_saved\(\$kind, \$key\)/,
	'the apply route can name one saved profile');
like($template, qr/id="network_profiles_list"/, 'the saved profiles section exists');
like($template, qr/&subs::ui\('Saved profiles'\)/, 'and is labelled in the on-screen words');
like($template, qr/&subs::ui\('Using the default'\)/, 'and names the fallback row');
like($manage_js, qr/function networkRenderProfiles\(/, 'the index renders the saved profiles');
like($manage_js, qr/'ethernet:' \+ name/, 'a wired row is keyed by its interface');
like($manage_js, qr/networkAddressOptionsData\(row\)/, 'the editor reads the same fields as Wi-Fi');
like($manage_js, qr/networkPost\('profile', payload/, 'and saves a profile');
like($manage_js, qr/networkPost\('profile\/remove'/, 'and can remove one');
like($manage_js, qr/networkPost\('apply', \{ kind: row\.attr\('data-kind'\)/, 'and apply one on its own');
like($manage_js, qr/network_profile_options/, 'an open editor survives the status poll');

{
	no warnings 'once';
	require "$root/perl/help.pl";
	my $body = join(' ', @{ $help::topic{'network'}->{'body'} });
	like($body, qr/JawnOS manages networking/, 'the help topic explains the management switch');
	like($body, qr/sixty seconds/, 'and the watch that reapplies the saved address');
	like($body, qr/Apply now/, 'and Apply now');
	like($body, qr/systemd-creds/, 'and the encrypted credential path');
}

like($tabs, qr/function networkBluetoothMaybeRefresh\(\) \{\s*if \(typeof document !== 'undefined' && document\.hidden\) \{ return; \}/,
	'the Bluetooth poll skips hidden pages before DOM work');
like($tabs, qr/document\.addEventListener\('visibilitychange', function\(\) \{\s*if \(!document\.hidden\) \{ networkBluetoothMaybeRefresh\(\); \}/,
	'returning to the tab still refreshes Bluetooth');

done_testing();
