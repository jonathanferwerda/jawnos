# tests-for: lib/JawnOS/Controller/manager_window_share.pm lib/JawnOS/Routes/manager_window_share.pm lib/JawnOS/Routes.pm lib/JawnOS/Controller/manager_misc4.pm lib/JawnOS/Controller/box_office_misc.pm lib/JawnOS/Manager/Part12.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm lib/JawnOS/Controller/manager_ws.pm lib/JawnOS/Manager/Part37.pm lib/JawnOS/Domain/File.pm templates/layouts/manager.html.ep templates/apps/window_share.html.ep public/js/manager/websocket.js public/js/manager/websocket/01_message_handler.js public/js/manager/window_share_host.js public/js/manager/window_share_view.js docs/workspace-windows-live.md
# covers:    The per-window live view: four routes, the remote=yes watcher socket,
#            the $gb::remote_ws / $gb::ws relay split, the frame/input bounds,
#            and the /manager-only ticket redirect.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "qa/lib", "lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);
use Probe;

my $root = repo_root();

sub action_body {
	my ($src, $name) = @_;
	my ($body) = $src =~ /(sub \Q$name\E\b.*?)(?=\nsub [A-Za-z_]\w*\b|\z)/s;
	return $body || '';
}

# ------------------------------------------------------------------- routes
my $routes = Probe::routes($root);
my %at = map { lc($_->{'method'}) . ' ' . $_->{'path'} => $_ } @$routes;

is($at{'get /manager/window_share'}{'action'}, 'action_48601', 'the viewer page route reaches its action');
is($at{'post /manager/window_share/frame'}{'action'}, 'action_48602', 'the frame route reaches its action');
is($at{'post /manager/window_share/input'}{'action'}, 'action_48603', 'the input route reaches its action');
is($at{'post /manager/window_share/watch'}{'action'}, 'action_48604', 'the watch route reaches its action');
is($at{'get /manager/window_share'}{'module'}, 'manager_window_share', 'the page lives in the new route module');

my $names = read_file("$root/lib/JawnOS/Routes.pm");
like($names, qr/\bmanager_window_share\b/, 'the route module is registered in @NAMES');

# --------------------------------------------------------------- controller
my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_window_share.pm");
my $page = action_body($ctrl, 'action_48601');
my $frame = action_body($ctrl, 'action_48602');
my $input = action_body($ctrl, 'action_48603');
my $watch = action_body($ctrl, 'action_48604');

for my $pair (['page', $page], ['frame', $frame], ['input', $input], ['watch', $watch]) {
	like($pair->[1], qr/_window_share_citizen\(\$c\)/s, "$pair->[0] is citizen-only");
}

# The remote marking and the per-share socket key.
like($page, qr/ws_remote => 1/, 'the viewer page marks its socket remote');
like($page, qr/ws_remote_app => \$share/, 'and keys it to the share');
like($page, qr/preload_app => 'window_share'/, 'the viewer window is preloaded on the desk');

# The frame relay uses the remote registry and skips the local one.
like($ctrl, qr/sub _window_share_viewer_relay/, 'the viewer relay is one helper');
like($ctrl, qr/\$msg->\{'remote_only'\} = 'yes'/, 'the relay sets remote_only=yes');
like($ctrl, qr/&Websocket::send\(\$share, \$msg\)/, 'and sends on the share app');
like($ctrl, qr/sub _window_share_host_relay/, 'the host relay is one helper');
like($ctrl, qr/\$msg->\{'destination'\} = \$host/, 'the host relay addresses one tab');
like($ctrl, qr/&Websocket::send\('server', \$msg\)/, 'on the ordinary server socket');

# The frame and input ceilings.
like($ctrl, qr/WINDOW_SHARE_FRAME_MAX = 2 \* 1024 \* 1024/, 'a frame is bounded at 2 MiB');
like($ctrl, qr/WINDOW_SHARE_FRAME_MIN_MS = 50/, 'frames are paced');
like($ctrl, qr/WINDOW_SHARE_EVENTS_MAX = 300/, 'an input batch is bounded at 300 events');
like($ctrl, qr/WINDOW_SHARE_EVENTS_BYTES_MAX = 64 \* 1024/, 'and at 64 KiB of JSON');
like($frame, qr/length\(\$bytes\) <= \$WINDOW_SHARE_FRAME_MAX/, 'the decoded length is checked');
like($frame, qr/substr\(\$bytes, 0, 3\) eq "\\xFF\\xD8\\xFF"/, 'and it must begin a JPEG');
like($frame, qr/\$now - \$last < \$WINDOW_SHARE_FRAME_MIN_MS/, 'a too-fast frame is refused');
like($input, qr/scalar \@\{\$events\} <= \$WINDOW_SHARE_EVENTS_MAX/, 'the event count is checked');
like($frame, qr/\$meta->\{'host'\}.*eq \$host/s, 'only the announcing tab may post a frame');

# The share -> host record is house-wide cache, written on begin and deleted on end.
like($ctrl, qr/context => 'window_share'/, 'the share record has its own cache context');
like($ctrl, qr/warranty => '-2h'/, 'the record expires with the share window');
like($watch, qr/&subs::cache_set\(/s, 'begin records the host');
like($watch, qr/&subs::cache_delete\(/s, 'end removes it');

my $file_domain = read_file("$root/lib/JawnOS/Domain/File.pm");
like($file_domain, qr/subtitle_job\|window_share/, 'the share context is house-wide, not per device');

# ----------------------------------------------------- the existing plumbing
my $ws_ctrl = read_file("$root/lib/JawnOS/Controller/manager_ws.pm");
like($ws_ctrl, qr/\(\$c->param\('remote'\) \|\| ''\) eq 'yes'/, 'manager_ws still reads remote=yes');
like($ws_ctrl, qr/\$gb::remote_ws->\{\$sapp\}->\{\$browser_tab_id\} = \$c->tx/, 'and registers the socket in $gb::remote_ws');

my $part37 = read_file("$root/lib/JawnOS/Manager/Part37.pm");
my $sender = action_body($part37, 'websocket_sender');
like($sender, qr/foreach my \$ws \( \$gb::ws, \$gb::remote_ws \)/, 'websocket_sender walks both registries');
like($sender, qr/remote_only.*eq 'yes'.*\$count\+\+.*next/s, 'remote_only=yes skips $gb::ws but counts the pass');
like($sender, qr/\$ws->\{\$app\}->\{\$wsm->\{'destination'\}\}/, 'destination addresses one tab');

# --------------------------------------------------------------- the layout
my $layout = read_file("$root/templates/layouts/manager.html.ep");
like($layout, qr/var ws_remote = <%== \$ws_remote \? 'true' : 'false' %>;/, 'the layout exposes a remote flag');
like($layout, qr/var ws_remote_app = <%== encode_json\(\$ws_remote_app \|\| ''\) %>;/, 'and a share-keyed app');

my $websocket = read_file("$root/public/js/manager/websocket.js");
like($websocket, qr/var remote_page = \(typeof ws_remote !== 'undefined' && ws_remote\)/, 'websocket.js reads the remote flag');
like($websocket, qr/var remote_key = \(typeof ws_remote_app !== 'undefined' && ws_remote_app\)/, 'and the remote app');
like($websocket, qr/wappts = \[ remote_key \];/, 'the remote page opens one socket');
like($websocket, qr/\(remote_page \? '&remote=yes' : ''\)/, 'whose URL carries remote=yes');
like($websocket, qr/wsMultiplex && !address && !remote_page/, 'and never uses the multiplex socket');

my $handler = read_file("$root/public/js/manager/websocket/01_message_handler.js");
like($handler, qr/data\['type'\].*indexOf\('window_share_'\)/, 'the dispatcher sees window_share_ types');
like($handler, qr/jawnosWindowShareViewPushed/, 'and calls the viewer handler');
like($handler, qr/jawnosWindowShareHostPushed/, 'and the host handler');

# --------------------------------------------------------------- the viewer
my $tpl = read_file("$root/templates/apps/window_share.html.ep");
like($tpl, qr/data-window-share="<%= \$share %>"/, 'the viewer page carries its share');
like($tpl, qr/js_script_urls\('public\/js\/manager\/window_share_view.js'\)/, 'and loads its own script');

my $viewer = read_file("$root/public/js/manager/window_share_view.js");
like($viewer, qr/window\.jawnosWindowShareViewPushed = function/, 'the viewer exposes its pushed handler');
like($viewer, qr#/manager/window_share/input#, 'the viewer posts input');
like($viewer, qr#/manager/window_share/watch#, 'the viewer joins and leaves the watch');
like($viewer, qr/atob\(b64\)/, 'frames are decoded from base64');
like($viewer, qr/seq <= S\.lastSeq/, 'an older frame is dropped');
like($viewer, qr/getBoundingClientRect\(\)/, 'input is measured against the picture');
like($viewer, qr/MAX_EVENTS = 300/, 'the viewer also caps its queue');

# ----------------------------------------------------------------- the host
my $hostjs = read_file("$root/public/js/manager/window_share_host.js");
like($hostjs, qr/window\.jawnosWindowShareHost = function/, 'the host exposes jawnosWindowShareHost');
like($hostjs, qr/window\.jawnosWindowShareStop = function/, 'and jawnosWindowShareStop');
like($hostjs, qr/window\.jawnosWindowShareInvite = function/, 'and the ticket invitation');
like($hostjs, qr/navigator\.mediaDevices\.getDisplayMedia/, 'capture goes through getDisplayMedia');
like($hostjs, qr/preferCurrentTab: true/, 'preferring the current tab');
like($hostjs, qr/selfBrowserSurface: 'include'/, 'with the browser surface offered');
like($hostjs, qr/getBoundingClientRect\(\)/, 'only the window rectangle is drawn');
like($hostjs, qr/toDataURL\('image\/jpeg', st\.quality\)/, 'encoded as JPEG at the chosen quality');
like($hostjs, qr#/manager/window_share/frame#, 'frames are posted');
like($hostjs, qr/document\.elementFromPoint/, 'input targets the element under the point');
like($hostjs, qr#/manager/window_share/watch#, 'the host announces and ends the share');
like($hostjs, qr/jawnosWindowShareHostPushed/, 'and handles the pushed input');

# ------------------------------------------------------------ ticket / next
my $part12 = read_file("$root/lib/JawnOS/Manager/Part12.pm");
my $next_ok = action_body($part12, 'window_share_next_ok');
like($next_ok, qr/\\A\/manager\//, 'next must start with /manager/');
like($next_ok, qr/\(\?!\[\/\\\\\]\)/, 'and cannot be protocol-relative');
like($next_ok, qr/return 0 if \$value =~ \/\[\\x00-\\x20\\x7f\\\\\]\//, 'control bytes and backslashes are refused');

my $generator = action_body($part12, 'qrcode_generator');
like($generator, qr/&window_share_next_ok\(\$next\)/, 'the mint validates next');
like($generator, qr/'next=' \. url_escape\(\$next\)/, 'and puts it on the ticket URL');
like($generator, qr/\$nic = &subs::config_reader\(\)->\{'domain'\} unless defined \$nic/, 'a missing nic falls back to the house domain');

my $misc4 = read_file("$root/lib/JawnOS/Controller/manager_misc4.pm");
like($misc4, qr/next => \$c->param\('next'\)/, 'the mint route forwards next');

my $box = read_file("$root/lib/JawnOS/Controller/box_office_misc.pm");
my $box_action = action_body($box, 'action_14382');
like($box_action, qr/&window_share_next_ok\(\$next\)/, 'the box-office redirect validates next again');
like($box_action, qr/\$js\{'redirector'\} = \$base_url \. \(\$next \|\| '\/manager'\)/, 'and lands a citizen on that local path');

# ------------------------------------------------------------- the helper map
my $index = read_file("$root/lib/JawnOS/Manager/Index.pm");
like($index, qr/'window_share_next_ok'\s*=>\s*'JawnOS\/Manager\/Part12\.pm'/, 'the helper is in the index');
my $decls = read_file("$root/lib/JawnOS/Manager/Declarations.pm");
like($decls, qr/^sub window_share_next_ok;/m, 'and forward-declared');

# ---------------------------------------------------------------- syntax
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 4 unless $node && -x $node;
	is(system($node, '--check', "$root/public/js/manager/window_share_host.js"), 0, 'the host script parses');
	is(system($node, '--check', "$root/public/js/manager/window_share_view.js"), 0, 'the viewer script parses');
	is(system($node, '--check', "$root/public/js/manager/websocket.js"), 0, 'websocket.js still parses');
	is(system($node, '--check', "$root/public/js/manager/websocket/01_message_handler.js"), 0, 'the message handler still parses');
}

# The layout reads ws_remote/ws_remote_app on every page; the ordinary desk must
# default them or /manager dies with an undeclared variable.
my $manager_ctrl = read_file("$root/lib/JawnOS/Controller/manager_misc4.pm");
like($manager_ctrl, qr/ws_remote => 0,/, 'the ordinary desk defaults ws_remote');
like($manager_ctrl, qr/ws_remote_app => ''/, 'and ws_remote_app');

done_testing();
