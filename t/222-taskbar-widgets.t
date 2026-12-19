# tests-for: public/js/manager/taskbar_edit.js public/js/manager/taskbar_edit/01_window_events.js public/js/manager/taskbar_power.js public/js/manager/taskbar_network.js public/js/manager/taskbar_sound.js public/js/manager/taskbar_notifications.js public/js/manager/taskbar_desktop.js public/js/manager/taskbar_health.js public/js/manager/taskbar_panel.js public/js/manager/notifications_toast.js templates/manager.html.ep public/css/manager.css scripts/jawnos_network.pl public/icons/network.svg public/icons/notifications.svg public/icons/desktop.svg public/icons/health.svg perl/help/topics_features.pl perl/help/topics_web.pl perl/help/topics_apps.pl public/js/manager/shell_workspaces.js public/js/manager/folders/01_view_and_commands.js
# suite: slots 2
# covers:    Taskbar widgets - the add-items list, the three display modes, the
#            widget order, and the network widget's Wi-Fi/Ethernet reading.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use Mojo::JSON qw(decode_json);
use Symbol qw(gensym);
use RepoSource;

my $root = repo_root();

# --- the registry and the add-items list ------------------------------------
my $edit = read_file("$root/public/js/manager/taskbar_edit.js");
like($edit, qr/jawnosTaskbarWidgets = \{/, 'the widget registry exists');
like($edit, qr/power: \{ hint: 'Power'/, 'Power is a widget');
like($edit, qr/network: \{ hint: 'Network'/, 'Network is a widget');
like($edit, qr/notifications: \{ hint: 'Notifications'/, 'Notifications is a widget');
like($edit, qr/w == 'notifications'/, 'the notifications widget builds its bell');
like($edit, qr/jawnosIconSetPath\('notifications', '\/icons\/notifications\.svg'\)/,
	'the bell follows the desk\'s icon set');
like($edit, qr/jawnosIconSetPath\(spec\.icon_name \|\| w, spec\.icon\)/,
	'every widget in the add-items list wears the set\'s tile');
like($edit, qr/jawnosTaskbarWidgetItem\('notifications', 'full'\)/, 'and rides the default bar');
like($edit, qr/desktop: \{ hint: 'Desktop'/, 'Desktop is a widget');
like($edit, qr/w == 'desktop'/, 'the desktop widget builds its screen glyph');
like($edit, qr/workspaces: \{ hint: 'Workspaces'/, 'Workspaces is a widget');
like($edit, qr/w == 'workspaces'/, 'and builds its slot glyph');
like($edit, qr/health: \{ hint: 'Health'/, 'Health is a widget');
like($edit, qr/w == 'health'/, 'and builds its heart glyph');
like($edit, qr/jawnosIconSetPath\('heart', '\/icons\/health\.svg'\)/, 'the heart follows the desk\'s icon set');
like($edit, qr/icon_name: 'heart'/, 'the health widget names the app\'s set icon by its basename');
ok(-e "$root/public/icons/health.svg", 'the health icon exists');
like($edit, qr/function jawnosTaskbarWidgetSet\(/, 'a widget mode can be written');
like($edit, qr/function jawnosTaskbarWidgetToggle\(/, 'a widget can be turned on and off');
like($edit, qr/function jawnosTaskbarWidgetMake\(/, 'a widget builds its element');
like($edit, qr/fill_widgets/, 'the add-items list has a widget section');
like($edit, qr/add_label\('Widgets'\)/, 'the section is called Widgets');
like($edit, qr/pin_widget/, 'a widget row is marked as one');
like($edit, qr/function jawnosTaskbarWidgetContextBuild\(/, 'a widget has its own context menu');
like($edit, qr/act="widget_mode"/, 'the menu offers the display modes');
like($edit, qr/\['icon', 'Icon'\], \['full', 'Icon and status'\], \['off', 'Disabled'\]/,
	'and the three modes are Icon, Icon and status and Disabled');
like($edit, qr/jawnosTaskbarWidgetItem\('power', 'full'\)/, 'the battery widget is the default');
like($edit, qr/!has_widget/, 'an order from before widgets gains the default once');
like($edit, qr/\.taskbar_widget/, 'widgets are removed and rebuilt with the pins');
like($edit, qr/> \.taskbar_widget/, 'edit mode can drag a widget');

my $events = read_file("$root/public/js/manager/taskbar_edit/01_window_events.js");
like($events, qr/jawnosTaskbarWidgetContextBuild\(widget, bar\)/, 'right-clicking a widget opens its menu');
like($events, qr/act == 'widget_mode'/, 'the mode rows are handled');
like($events, qr/jawnosTaskbarWidgetToggle\(widget\)/, 'the add-items row toggles a widget');
like($events, qr/pin_widget/, 'the row carries the widget name');

my $workspaces = read_file("$root/public/js/manager/shell_workspaces.js");
like($workspaces, qr/function jawnosWorkspaceBackgroundPress\(/, 'a background press opens the workspace switcher');
like($workspaces, qr/jawnosContextMenuOn\('canvas\.background, #background'\)/, 'the background long-press is bound');
like($workspaces, qr/jawnosTaskbarPanelToggle\('taskbar_workspaces_panel', anchor, jawnosWorkspaceWidgetPanelBuild\)/, 'the press opens the workspaces panel');
like($workspaces, qr/function jawnosWorkspaceDeskPanelPress\(/, 'the empty desk opens the same panel');
like($workspaces, qr/data-desk-menu="1"/, 'the panel keeps a row back to the desk menu');
like($workspaces, qr/data-page-reload="1"/, 'the panel carries Reload page');
like($workspaces, qr/\[data-page-reload\][\s\S]*?window\.location\.reload\(\)/, 'Reload page reloads the manager');
like($workspaces, qr/on\('contextmenu', 'canvas\.background, #background', function \(e\) \{\s*[\s\S]*?e\.preventDefault\(\);/, 'the background press takes the engine menu synchronously');
my $folders_view = read_file("$root/public/js/manager/folders/01_view_and_commands.js");
like($folders_view, qr/jawnosWorkspaceDeskPanelPress\(e\)/, 'the desk background hands the press to the switcher');
like($folders_view, qr/e\.jawnos_desk_menu/, 'the panel\'s Desk menu row can still open the folders menu');
like($folders_view, qr/jawnosShellWorkspaceRows\(menu\)/, 'the desk menu still carries the workspaces rows');

# --- the pollers ------------------------------------------------------------
my $power = read_file("$root/public/js/manager/taskbar_power.js");
like($power, qr/jawnosTaskbarEditing/, 'a press in edit mode does not open the app');
like($power, qr/\#taskbar_power/, 'the power poller finds the built widget');
like($power, qr/function jawnosPowerTaskbarNoBattery/, 'a machine with no pack still shows the widget');
like($power, qr/jawnosPowerTaskbarPlanLabel/, 'its text names the plan in use');
like($power, qr/!status \|\| !status\.ok \|\| !battery\)/, 'only a failed reading hides it');

my $desktop = read_file("$root/public/js/manager/taskbar_desktop.js");
like($desktop, qr/function jawnosDesktopTaskbarToggle/, 'the desktop widget toggles the desk');
like($desktop, qr/taskbar_widget\[widget="desktop"\]/, 'a press answers from any bar\'s copy');
like($desktop, qr/windowMinimizer\(ts\)/, 'it puts windows away through the window manager');
like($desktop, qr/jawnosDesktopTaskbarHidden/, 'and remembers only the ones it put away');
like($desktop, qr/jawnosT\('Show desktop'\)/, 'its title names the press that follows');
like($desktop, qr/function jawnosDesktopTaskbarBucket/, 'the put-away windows are kept per desk');
ok(-e "$root/public/icons/desktop.svg", 'the desktop icon exists');

my $network = read_file("$root/public/js/manager/taskbar_network.js");
like($network, qr{url: '/manager/network/status'}, 'the network widget reads the network status');
like($network, qr/function jawnosNetworkTaskbarRender\(/, 'it has a renderer');
like($network, qr/jawnosT\('Ethernet'\)/, 'it names Ethernet');
like($network, qr/jawnosT\('Disconnected'\)/, 'and Disconnected');
like($network, qr/taskbar_network_bars/, 'it draws signal bars');

my $sound = read_file("$root/public/js/manager/taskbar_sound.js");
my $css = read_file("$root/public/css/manager.css");
my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");

# --- the widget panels ------------------------------------------------------
# Each widget hangs one panel under itself. taskbar_panel.js owns the frame, so
# the three widgets can share the placing and the closing rather than grow
# three near-copies of the clock's menu.
my $panel = read_file("$root/public/js/manager/taskbar_panel.js");
like($panel, qr/function jawnosTaskbarPanelToggle\(/, 'a panel can be toggled');
like($panel, qr/function jawnosTaskbarPanelPlace\(/, 'a panel is placed against its widget');
like($panel, qr/function jawnosTaskbarPanelClose\(/, 'and closed as one');
like($panel, qr/addClass\('taskbar_panel'\)/, 'the panel wears the shared plate');
like($panel, qr/\.taskbar_panel_open/, 'a footer button opens the app');
like($panel, qr/closest\('\.taskbar_panel'\)/, 'a press outside closes it');
like($panel, qr/keyCode == 27/, 'Escape closes it');
like($core, qr{/js/manager/taskbar_panel\.js}, 'the panel frame is in the core bundle');
like($css, qr/\.taskbar_panel\.open\s*\{\s*display:\s*flex/, 'the panel is shown by its open class');
like($css, qr/\.taskbar_panel \.taskbar_panel_device/, 'a device row has a style');
like($css, qr/\.taskbar_panel \.taskbar_panel_footer/, 'and so does the footer');
like($panel, qr/function jawnosWidgetPanelUnfold/, 'a widget panel unfolds from the widget it answers');
like($panel, qr/jawnosWindowMotionAllowed/, 'only when the desk wants motion');
like($panel, qr/panel\.attr\('data-below', below \? 1 : 0\)/, 'the unfold origin follows the bar edge');

# --- the health widget -------------------------------------------------------
my $health_widget = read_file("$root/public/js/manager/taskbar_health.js");
like($health_widget, qr/function jawnosHealthTaskbarSync\b/, 'the health widget paints itself');
like($health_widget, qr/\.taskbar_widget\[widget="health"\]/, 'a press answers on any bar');
like($health_widget, qr/jawnosT\('How are you feeling\?'\)/, 'its panel asks how you feel');
like($health_widget, qr/id="taskbar_health_feel_text"/, 'the panel carries the feeling input');
like($health_widget, qr/url: '\/manager\/wellness\/appointments'/, 'the line posts to the Health app route');
like($health_widget, qr/op: 'feel'/, 'as a feeling record');
like($health_widget, qr/\$\.ajax\(/, 'through the shared poster path');
unlike($health_widget, qr/healthFeelTurns/, 'the widget carries on no conversation');
unlike($health_widget, qr/r\.ask[^)]*text\(r\.ask\)/, 'and never shows the app\'s follow-up as its own reply');
like($health_widget, qr/op: 'widget_enqueue'/, 'a locked line is sealed into the synced queue');
like($health_widget, qr/jawnosT\('Queued for Health\.'\)/, 'and the widget says so without answering');
like($health_widget, qr/ts: typedAt/, 'with the moment it was typed');
like($health_widget, qr/jawnosHealthWidgetPendingStash/, 'unrecorded words are stashed for the app');
like($health_widget, qr/error === 'locked'/, 'a locked Health is named, not swallowed');
like($health_widget, qr/data-app', 'health'/, 'the panel foot opens the Health app');
like($health_widget, qr/jawnosT\('Open Health'\)/, 'and says so');
like($health_widget, qr/enterkeyhint="done"/, 'the input asks the phone keyboard for a done key');
like($health_widget, qr/e\.key !== 'Enter' && e\.which !== 13/, 'Enter records the line');
like($health_widget, qr/jawnosTaskbarPanelToggle\('taskbar_health_panel'/, 'a press toggles its panel');
like($core, qr{/js/manager/taskbar_health\.js}, 'the health widget is in the core bundle');
like($css, qr/\.taskbar_health_glyph/, 'the heart glyph has its style');
like($css, qr/\.taskbar_health_row input/, 'and the feeling input does too');
like($css, qr/\.taskbar_panel\.jawnos_widget_panel_in,[\s\S]{0,80}#clock_nav\.jawnos_widget_panel_in/, 'the taskbar and clock panels share the unfold');
like($css, qr/\@keyframes jawnos_widget_panel_in/, 'with the shell\'s own keyframes');
like($css, qr/\@media \(prefers-reduced-motion: reduce\) \{[\s\S]{0,400}jawnos_widget_panel_in[\s\S]{0,80}animation: none/s, 'reduced motion puts the unfold away');

like($sound, qr/jawnosTaskbarPanelToggle\('taskbar_sound_panel'/, 'the sound widget opens its panel');
like($sound, qr/\.on\('wheel'/, 'a wheel over the sound widget is heard');
like($sound, qr/function jawnosSoundTaskbarWheelAdjust\(/, 'and adjusts the output volume');
like($sound, qr/jawnosSoundTaskbarWheelRate = 2\.5/, 'a notch is half the old five-point rate');
like($sound, qr/class="taskbar_sound_slider"/, 'a panel slider carries the delegated class');
like($sound, qr/\.on\('wheel', '\.taskbar_sound_slider\[data-sound-volume\]'/, 'a wheel over a device slider is heard too');
like($sound, qr/\.on\('input', '\.taskbar_sound_slider\[data-sound-volume\]'/, 'and its input');
like($sound, qr/\.on\('change', '\.taskbar_sound_slider\[data-sound-volume\]'/, 'and its change');
like($sound, qr/\.taskbar_sound_slider\[data-sound-volume\]/, 'only a slider that names a device');
unlike($sound, qr/#taskbar_sound_panel \[data-sound-volume\]', function/,
	'not through an attribute selector on every event');
like($sound, qr/\{ kind: kind, id: id, volume: volume \}/, 'the panel writes a device volume by id');
like($sound, qr{/manager/sound/default}, 'and can make a device the default');
like($sound, qr/jawnosT\('Open Sound'\)/, 'its footer opens Sound');

my $bell = read_file("$root/public/js/manager/taskbar_notifications.js");
like($bell, qr{/manager/notifications/status}, 'the notification widget reads the notice status');
like($bell, qr/jawnosTaskbarPanelToggle\('taskbar_notifications_panel'/, 'and opens a panel of its own');
like($css, qr/\.taskbar_notifications_badge/, 'the bell carries a count badge');
like($css, qr/\.taskbar_notifications_glyph\s*\{[^}]*width:\s*calc\(var\(--taskbar_h, 44px\) - 16px\)[^}]*height:\s*calc\(var\(--taskbar_h, 44px\) - 16px\)/s,
	'the bell glyph fills its plate at every bar height');
ok(-e "$root/public/icons/notifications.svg", 'the notifications icon exists');

like($power, qr/jawnosTaskbarPanelToggle\('taskbar_power_panel'/, 'the battery widget opens its panel');
like($power, qr/data-power-plan/, 'the panel offers the power profiles');
like($power, qr{/manager/power/plan}, 'and saves one');
like($power, qr/jawnosT\('Open Power'\)/, 'its footer opens Power');
like($power, qr/jawnosT\('Power is managed by'\)/, 'the panel names who manages power');

like($network, qr/jawnosTaskbarPanelToggle\('taskbar_network_panel'/, 'the network widget opens its panel');
like($network, qr{/manager/network/wifi_scan}, 'the panel scans for networks');
like($network, qr{/manager/network/wifi_connect}, 'and joins one');
like($network, qr{/manager/network/vpn}, 'and starts or stops a VPN');
like($network, qr/jawnosT\('Open Network'\)/, 'its footer opens Network');
like($network, qr{/manager/network/public_ip}, 'the panel reads the outward address');
like($network, qr/jawnosT\('Public address'\)/, 'and names it');

# --- the shell and the styles ----------------------------------------------
my $manager = read_file("$root/templates/manager.html.ep");
unlike($manager, qr/id="taskbar_power"/, 'the widget is not fixed in the template');
$css = read_file("$root/public/css/manager.css");
like($css, qr/\.taskbar_widget\b/, 'the shared widget plate exists');
like($css, qr/\.taskbar_widget\[mode=icon\] \.taskbar_widget_text/, 'Icon mode hides the text');
like($css, qr/\.taskbar_network_bars/, 'the network bars have a style');
like($css, qr/\.taskbar_widget_desktop \.taskbar_desktop_glyph/, 'the desktop glyph has a style');
like($css, qr/\.taskbar_widget_workspaces \.taskbar_workspaces_glyph/, 'the workspace slots have a style');
like($css, qr/\[state=desktop\].*\.taskbar_desktop_glyph i/s, 'and a bare desk fades its windows');
like($css, qr/\[kind=ethernet\].*taskbar_network_wire/s, 'Ethernet swaps in the wire glyph');
$core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like($core, qr{/js/manager/taskbar_network\.js}, 'the network poller is in the core bundle');
like($core, qr{/js/manager/taskbar_desktop\.js}, 'the desktop widget is in the core bundle');
like($core, qr{/js/manager/shell_workspaces\.js}, 'the workspace switcher is in the core bundle');
ok(-e "$root/public/icons/network.svg", 'the add-items icon exists');

# --- help -------------------------------------------------------------------
require "$root/perl/help.pl";
like($help::topic{'taskbar'}->{summary}, qr/widgets/i, 'the taskbar topic names widgets');
like(join(' ', @{ $help::topic{'taskbar'}->{body} }), qr/Add items.*Widgets/s,
	'the taskbar topic points at Add items -> Widgets');
like(join(' ', @{ $help::topic{'network'}->{body} }), qr/Network widget/,
	'the Network topic names its widget');

# --- the Wi-Fi signal the widget shows --------------------------------------
# The helper is driven through a fake PATH: ip reports one wireless and one
# wired link, iw answers "this is wireless" and "-55 dBm", and iwctl names the
# connected network. Nothing here touches this machine's real network.
my $scratch = tempdir(CLEANUP => 1);
my $bin = "$scratch/bin";
make_path($bin);
my $script = "$root/scripts/jawnos_network.pl";

sub write_exe {
	my ($path, $body) = @_;
	write_file($path, "#!/bin/sh\n$body\n");
	chmod 0755, $path;
}

write_exe("$bin/ip", <<'SH');
if [ "$1" = "-j" ]; then
	cat <<'JSON'
[{"ifindex":1,"ifname":"lo","operstate":"unknown","address":"00:00:00:00:00:00","addr_info":[{"family":"inet","local":"127.0.0.1","prefixlen":8}]},
 {"ifindex":2,"ifname":"wlan0","operstate":"up","address":"00:11:22:33:44:55","addr_info":[{"family":"inet","local":"192.0.2.20","prefixlen":24}]},
 {"ifindex":3,"ifname":"eth0","operstate":"down","address":"00:11:22:33:44:66","addr_info":[]}]
JSON
	exit 0
fi
exit 1
SH

write_exe("$bin/iw", <<'SH');
if [ "$1" = "dev" ] && [ "$3" = "info" ]; then
	if [ "$2" = "wlan0" ]; then printf 'Interface wlan0\n\ttype managed\n'; exit 0; fi
	exit 1
fi
if [ "$1" = "dev" ] && [ "$3" = "link" ]; then
	if [ "$2" = "wlan0" ]; then printf 'Connected to 00:11:22:33:44:55\n\tSSID: jawn-iw-net\n\tsignal: -55 dBm\n'; exit 0; fi
	exit 1
fi
exit 1
SH

write_exe("$bin/iwctl", <<'SH');
case "$*" in
	"adapter list") printf 'Name Powered\n----\nphy0 on\n' ;;
	"station wlan0 show") printf 'Station: wlan0\n  State                     connected\n  Connected network         jawn-test-net\n' ;;
	"known-networks list") printf 'Known networks\n----\njawn-test-net\n' ;;
	*) exit 1 ;;
esac
exit 0
SH

sub helper_status {
	my ($path) = @_;
	$path ||= $bin;
	local $ENV{PATH} = "$path:/bin";
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $script, 'status');
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return (decode_json($stdout), $stderr);
}

{
	my ($data, $stderr) = helper_status();
	is($data->{'ok'}, 1, 'the network status is readable with fake tools');
	my ($wifi) = grep { ($_->{'name'} || '') eq 'wlan0' } @{ $data->{'interfaces'} };
	ok($wifi, 'the wireless interface is found');
	is($wifi->{'wireless'}, 1, 'and iw says it is wireless even without /sys');
	my $link = $data->{'wifi'}{'interfaces'}->[0];
	is($link->{'ssid'}, 'jawn-test-net', 'the connected network is named');
	is($link->{'state'}, 'connected', 'and its state');
	is($link->{'rssi'}, -55, 'the signal is read from iw');
	is($link->{'quality'}, 90, 'and turned into a 0-100 quality');
	is($link->{'bars'}, 4, 'and four bars');
}

# A NetworkManager desktop has no iwctl. The same reading must come from iw's
# own link report, or the widget would say Disconnected on that machine.
{
	my $bin2 = "$scratch/bin2";
	make_path($bin2);
	write_file("$bin2/ip", read_file("$bin/ip"));
	chmod 0755, "$bin2/ip";
	write_file("$bin2/iw", read_file("$bin/iw"));
	chmod 0755, "$bin2/iw";
	foreach my $missing (qw(iwctl tailscale sudo)) {
		write_exe("$bin2/$missing", 'exit 1');
	}
	my ($data, $stderr) = helper_status($bin2);
	is($data->{'ok'}, 1, 'the status is readable without iwctl');
	my $link = $data->{'wifi'}{'interfaces'}->[0];
	is($link->{'ssid'}, 'jawn-iw-net', 'the SSID falls back to iw');
	is($link->{'state'}, 'connected', 'and so does the state');
	is($link->{'rssi'}, -55, 'the signal still comes from iw');
}

like($network, qr/function jawnosNetworkTaskbarLoad\(done\) \{\s*if \(typeof document !== 'undefined' && document\.hidden\) \{ return; \}\s*if \(!\$\('#taskbar_network'\)\.length\)/,
	'the network loader exits before DOM or HTTP work while hidden');
like($network, qr/document\.addEventListener\('visibilitychange', function\(\) \{\s*if \(!document\.hidden\) \{ jawnosNetworkTaskbarLoad\(\); \}/,
	'returning to the tab still refreshes the network widget');
like($bell, qr/function jawnosNotificationsTaskbarLoad\(\) \{\s*if \(typeof document !== 'undefined' && document\.hidden\) \{ return; \}\s*if \(!\$\('#taskbar_notifications'\)\.length\)/,
	'the notifications loader exits before DOM or HTTP work while hidden');
like($bell, qr/document\.addEventListener\('visibilitychange', function\(\) \{\s*if \(!document\.hidden\) \{ jawnosNotificationsTaskbarLoad\(\); \}/,
	'returning to the tab still refreshes the bell');

done_testing();
