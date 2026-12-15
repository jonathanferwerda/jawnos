# tests-for: perl/help/topics_configure.pl perl/help/topics_apps.pl public/js/manager/configure/03_platform_misc.js public/js/manager/configure/01_update_controls.js public/js/manager/websocket/02_heartbeat_and_reload.js public/js/manager/websocket/01_message_handler.js public/js/manager/ide.js templates/ide.html.ep lib/JawnOS/Manager/Part35.pm lib/JawnOS/Controller/manager_ws.pm lib/JawnOS/Domain/Generate.pm lib/JawnOS/Domain/Loader.pm templates/configure/device_lister/body.html.ep templates/layouts/manager.html.ep desktop/jawnos_desktop/gtk_shell.py desktop/jawnos_desktop/qt_shell.py
# covers:    Auto-reload on update is a per-device choice, off by default. Off
#            means pill only: a shipped script change waits for the press even
#            when the window is covered or otherwise unfocused, and the waiting
#            page drops the old build's sockets so its connection pool stays
#            free. A hidden tab takes the update at once only when Auto-reload
#            is on. Detach (the IDE toolbar) pins a page to the build it
#            loaded: the hidden-tab path is refused too, while stylesheets,
#            templates, widgets and chunks still land in place.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = "$FindBin::Bin/..";

my $reload = read_file("$root/public/js/manager/websocket/02_heartbeat_and_reload.js");
my $misc   = read_file("$root/public/js/manager/configure/03_platform_misc.js");
my $tpl    = read_file("$root/templates/configure/device_lister/body.html.ep");
my $misc_tpl = read_file("$root/templates/configure/misc_setting_list.html.ep");
my $help   = read_file("$root/perl/help/topics_configure.pl");
my $layout = read_file("$root/templates/layouts/manager.html.ep");

# --- the switch is read from localStorage, per device -----------------------
like($reload, qr/function jawnosUpdateAutoReload\(\)/,
	'a single reader answers whether auto-reload is on');
like($reload, qr/localStorage\.getItem\('jawnos_update_autoreload'\) === 'on'/,
	'it reads the namespaced per-device key and treats absent as off');
like($reload, qr/window\.jawnos_desktop_app/,
	'the desktop app is pill-only, so a hidden page cannot take the glass');

# --- off waits for the press; hidden takes it only with Auto-reload --------
like($reload, qr/var auto = jawnosUpdateAutoReload\(\);/,
	'the quiet-reload path asks the reader');
like($reload, qr/if \(auto && !jawnosUpdateHold\(\) && document\.hidden\) \{ jawnosReloadWhenReady\(\); return; \}/,
	'only Auto-reload plus a hidden tab, with the page not pinned, takes the update without a press');
unlike($reload, qr/!document\.hasFocus\(\)/,
	'a covered or unfocused page is not a reason to reload on its own');

# --- a waiting page does not keep the old build's sockets -------------------
# The browser keeps the previous build's keep-alive sockets half-closed in its
# per-origin pool, and every request behind them waits. A page that waits for
# the press rebuilds them as the pill goes up, so it does not pay that cost.
my $rebuild_at = index($reload, 'websocketRebuild()');
my $pill_at = index($reload, 'id="jawnos_update_pill"');
ok($rebuild_at >= 0 && $pill_at >= 0 && $rebuild_at < $pill_at,
	'the waiting page rebuilds its sockets before the pill is raised');

# --- the page carries its own build ---------------------------------------
# The comparison is against the parts the page was rendered with, not a note
# the previous page wrote. A reload that lands on a worker still on the old
# build must see the difference and retry; otherwise the page runs old JS while
# believing it is current, and the next real move raises another pill.
like($layout, qr/var jawnos_page_parts = /, 'the layout stamps the page with its own parts');
like($layout, qr/var jawnos_page_revision = /, 'and its revision');
like($reload, qr/function jawnosPageParts\(\)/, 'the client has one reader for them');
like($reload, qr/var page = jawnosPageParts\(\);/, 'and starts from the page, not sessionStorage');
like($reload, qr/\(parts\[k\] \|\| ''\) !== \(page\[k\] \|\| ''\)/, 'comparing part by part');
unlike($reload, qr/remember\(\);/, 'it no longer writes the arrived parts before it applies them');

# Live parts are applied even when a script change is also waiting, so the
# windows and styles are current while the person decides to take the scripts.
like($reload, qr/if \(what\.css \|\| what\.views \|\| what\.server\) \{/, 'the live parts are applied in place');
like($reload, qr/if \(what\.chunks\) \{/, 'a chunks move is a live part too, not a reload');
like($reload, qr/jawnosChunksRefresh\(parts\.chunks\)/, 'and asks the chunk host to swap in place');
like($reload, qr/if \(what\.js \|\| what\.shell\) \{ jawnosUpdateQuietReload\(parts, version\); return; \}/,
	'only js/shell asks for the reload');
like($reload, qr/sessionStorage\.setItem\('jawnos_reload_attempts'/, 'a reload attempt is recorded');
like($reload, qr/tries >= 4/, 'and a tree held at two builds stops reloading in a loop');

# The visibilitychange listener is armed once and reads the switch when it
# fires: turning Auto-reload off after a pill appeared really does stop the
# hidden-tab reload, and turning it on after the pill appeared arms it.
like($reload, qr/\$\(document\)\.off\('visibilitychange\.jawnos_update_pill'\)\.on\('visibilitychange\.jawnos_update_pill'/,
	'the hidden-tab listener is armed once, replacing any earlier copy');
like($reload, qr/document\.hidden && \$\('#jawnos_update_pill'\)\.length && jawnosUpdateAutoReload\(\) && !jawnosUpdateHold\(\)/,
	'and it re-checks both switches at fire time');

# --- Detach pins the page to the build it loaded ---------------------------
# The IDE's Detach is the review switch: a landed script change waits for the
# press in every case, while stylesheets, templates, widgets and chunks still
# land live. It is per screen, like Auto-reload.
like($reload, qr/function jawnosUpdateHold\(\)/,
	'a single reader answers whether the page is pinned');
like($reload, qr/localStorage\.getItem\('jawnos_update_hold'\) === 'on'/,
	'it reads the namespaced per-screen key');
like($reload, qr/function jawnosUpdateHoldSet\(on\)/,
	'and a setter writes it');
like($reload, qr/localStorage\.setItem\('jawnos_update_hold', on \? 'on' : 'off'\)/,
	'as on or off');
like($reload, qr/if \(auto && !jawnosUpdateHold\(\) && document\.hidden\)/,
	'a pinned page never takes a hidden tab on its own');
like($reload, qr/if \(what\.css \|\| what\.views \|\| what\.server\) \{/,
	'stylesheets and templates still land in place while pinned');

# The switch rides the IDE navbar, in Files and Agent alike, and the IDE help
# explains what it holds.
my $ide_tpl  = read_file("$root/templates/ide.html.ep");
my $ide_js   = read_file("$root/public/js/manager/ide.js");
my $ide_help = read_file("$root/perl/help/topics_apps.pl");
like($ide_tpl, qr/class="ide_hold"/, 'the IDE navbar carries the Detach switch');
like($ide_tpl, qr/&subs::ui\('Detach'\)/, 'its label goes through subs::ui so it is translatable');
like($ide_tpl, qr/ideHoldPaint\(ideWin\)/, 'the window paints the remembered state at boot');
like($ide_js, qr/function ideHoldPaint\(win\)/, 'the IDE has one painter for the switch');
like($ide_js, qr/function ideHoldToggle\(win\)/, 'and one toggle');
like($ide_js, qr/jawnosUpdateHoldSet\(on\)/, 'the toggle writes the per-screen choice');
like($ide_help, qr/Detach in the toolbar pins this window to the build it loaded/,
	'the IDE help explains the switch and its scope');

# --- the checkbox writes the choice ----------------------------------------
like($misc, qr/function jawnosUpdateAutoreloadPaint\(\)/,
	'the Misc panel has a painter for the checkbox');
like($misc, qr/localStorage\.setItem\('jawnos_update_autoreload', this\.checked \? 'on' : 'off'\)/,
	'changing the box writes on or off');
like($misc, qr/jawnosUpdateAutoreloadPaint\(\);/,
	'opening the Misc panel paints the saved choice');

# --- the on-screen control and its words ------------------------------------
# It moved out of Misc: a switch about code updates belongs beside Update
# Method in the Dev panel, not among appearance and storage.
like($tpl, qr/id="update_autoreload"/, 'the checkbox has its id in the Dev panel');
like($tpl, qr/&subs::ui\('Auto-reload on update'\)/,
	'the label goes through subs::ui so it is translatable');
unlike($misc_tpl, qr/id="update_autoreload"/,
	'and the Misc panel no longer carries it');
like(read_file("$root/public/js/manager/configure/01_update_controls.js"),
	qr/jawnosUpdateAutoreloadPaint\(\);/, 'opening the Dev panel paints the saved choice');

# --- help matches the label -------------------------------------------------
like($help, qr/Auto-reload on update, under the Dev panel.*Update Method card, is per screen and off by default/,
	'the Configure help names the setting and its new home');
like($help, qr/Off is pill only:/, 'the help explains the off state');
like($help, qr/even when its window is covered or otherwise unfocused/,
	'off waits even when the window is not in focus');
like($help, qr/On makes a hidden tab take the update at once/,
	'and says Auto-reload takes a hidden tab');
like($help, qr/The desktop app always uses the pill/,
	'the desktop app cannot auto-reload, so it cannot take focus');
like($tpl, qr/Off: the page always waits for the press/,
	'the setting hint matches the help');

# --- the stylesheet swap is guarded ----------------------------------------
# A revision arrives after a reconnect, and the deploy that made it may have
# landed while a worker was restarting. Re-pointing every sheet and dropping
# the old one on a failed fetch left the Manager with no CSS at all: icons at
# their intrinsic size and a dead layout until the app was reopened.
like($reload, qr/if \(version && what\.css\) \{/,
	'only a stylesheet move re-points the sheets');
like($reload, qr/one\('load', function \(\) \{ \$\(old\)\.remove\(\); \}\)/,
	'the parsed sheet is dropped only after its replacement loads');
like($reload, qr/one\('error'/, 'a failed fetch keeps the old sheet');
like($reload, qr/retry=/, 'and retries once for a restart blip');
unlike($reload, qr/bust\('script\[src\]'/, 'a running page never re-points a script src');
unlike($reload, qr/\$\(this\)\.attr\(attr, url\.replace/, 'the blind href rewrite is gone');
like($reload, qr/var css_rev = \(parts && parts\.css\)/, 'the css part is the identity when the version did not move');
like($reload, qr/rev=/, 'a css-only landing forces the link to be fetched again');

# --- a sheet that fails while the page itself loads ------------------------
# The in-place swap above only helps a page that is already up. A page that
# LOADS while a worker restarts can lose a sheet on its first fetch, and with
# no retry it stays unstyled: icons at their intrinsic size and a dead layout.
like($layout, qr/document\.addEventListener\('error'/,
	'the layout listens for a stylesheet that fails to load');
like($layout, qr/link\.tagName !== 'LINK' \|\| link\.rel !== 'stylesheet'/,
	'only a stylesheet is retried, not every failed element');
like($layout, qr/retry=1/, 'the retry is marked in the URL, so one failure cannot loop');
like($layout, qr/\.test\(href\)/, 'the marker is checked before any re-fetch');
like($layout, qr/\}, true\);/, 'the listener is registered in the capture phase (a link error does not bubble)');
# armed before the links, or it would miss the very failure it exists for
my $listen_at = index($layout, "document.addEventListener('error'");
my $first_css = index($layout, 'rel="stylesheet" href="/css/keyboard.css');
ok($listen_at >= 0 && $first_css > $listen_at,
	'the listener is armed before the first stylesheet link');

# --- the reload waits for the NEW build, not just an answer -----------------
# The socket hands out the new revision while the tree is still restarting, so
# the wait must not reload into a closed port. But a 200 from the tree being
# REPLACED proves only that it is still up: reloading into it comes back to the
# same old page and the update never lands. The wait therefore compares the
# health answer with the boot stamp and version this page load began with.
like($reload, qr/var page_boot = window\.jawnosPageBoot \|\| '';/,
	'the wait remembers the boot this page load first saw');
like($reload, qr/var hp = h\.parts \|\| null;/, 'and reads the health parts');
like($reload, qr/parts_moved = \['js', 'shell'\]/, 'so it can ask whether the script parts moved');
like($reload, qr/var page_version = \(typeof jawnos_version !== 'undefined'\)/,
	'and the version the page itself was served');
like($reload, qr/boot !== page_boot/,
	'a restart since the page loaded proves the new build is serving');
like($reload, qr/version !== page_version/,
	'so does a different version');
like($reload, qr/var comparable = \(boot && page_boot\) \|\| \(version && page_version\) \|\| !!hp;/,
	'an answer carrying neither stamp is not waited on');
unlike($reload, qr/\.done\(go\)/, 'a bare 200 is no longer enough to reload');
like($reload, qr/else \{ go\(\); \}/, 'the bound still reloads, so a tab is never frozen');

# The page records the boot it loaded under, once, in memory: the comparison
# above has nothing to compare without it, and sessionStorage would carry a
# stale stamp into the reloaded page.
my $handler = read_file("$root/public/js/manager/websocket/01_message_handler.js");
like($handler, qr/if \(!window\.jawnosPageBoot\) \{ window\.jawnosPageBoot = data\['boot'\]; \}/,
	'the first connect of a page load records its boot');
unlike($handler, qr/sessionStorage\.setItem\('jawnosPageBoot'/,
	'it is not kept in sessionStorage: a reload must start a fresh record');

# One stamp, both callers: the socket's connect and the health read must answer
# the same boot, or the wait compares two different clocks.
my $generate = read_file("$root/lib/JawnOS/Domain/Generate.pm");
my $part35   = read_file("$root/lib/JawnOS/Manager/Part35.pm");
my $ws_route = read_file("$root/lib/JawnOS/Controller/manager_ws.pm");
my $loader   = read_file("$root/lib/JawnOS/Domain/Loader.pm");

like($generate, qr/sub jawn_boot_stamp \{/, 'one helper mints the tree boot stamp');
like($generate, qr/\(\(stat\(\$boot_file\)\)\[9\] \|\| 0\) \. '-' \. \$boot_pid/,
	'the stamp is the pid file mtime and the pid it holds');
like($loader, qr/JawnOS::Domain::Generate' for qw\([^)]*\bjawn_boot_stamp\b/,
	'the domain map names the helper, so subs:: finds it');
like($part35, qr/boot\s+=> &subs::jawn_boot_stamp\(\),/,
	'the health read carries the stamp');
like($part35, qr/parts\s+=> \$revision->\{'parts'\},/,
	'and the parts, so the waiting page can prove it came back new');
like($ws_route, qr/my \$boot_stamp = &subs::jawn_boot_stamp\(\);/,
	'and the socket connect answers the same one');
like($ws_route, qr/jawnos_revision_sig/,
	'the socket remembers the parts it last sent this connection');
like($ws_route, qr/revision_parts => \$parts/,
	'and a beat carries the asset parts when they move without a restart');
unlike($ws_route, qr/stat\(\$boot_file\)/, 'the socket no longer mints its own copy');

# --- native shells poll the check, so the pill does not wait for a reopen ---
# The socket revision only reaches a page whose timers/sockets are running:
# a hidden GTK page or a paused Android WebView (pauseTimers in onPause) can
# sit on an old build indefinitely. The shells therefore poke
# jawnosNativeHealthCheck on a native timer; the page fetches /manager/health
# in its own origin and feeds jawnosRevisionArrived, so peer managers work
# and the pill policy above is unchanged.
like($reload, qr/function jawnosNativeHealthCheck\(\)/,
	'the page exposes a health check for the native shells to poke');
like($reload, qr/\$\.ajax\(\{ url: '\/manager\/health'.*cache: false/s,
	'it asks the health route fresh, never the cache');
like($reload, qr/jawnosRevisionArrived\(h\.parts, h\.version \|\| '', h\.boot \|\| ''\)/,
	'and feeds the parts to the same revision path as the socket');
like($reload, qr/if \(window\.jawnos_health_check_busy \|\| !jawnosPageParts\(\)/,
	'overlapping pokes and non-manager pages (gate, public sites) are refused');

my $gtk = read_file("$root/desktop/jawnos_desktop/gtk_shell.py");
like($gtk, qr/def _poll_for_update\(self\):/, 'the GTK shell polls natively');
like($gtk, qr/GLib\.timeout_add\(30000, self\._poll_for_update\)/,
	'on a 30s GLib timer, which runs while the page is hidden');
like($gtk, qr/window\.jawnosNativeHealthCheck && window\.jawnosNativeHealthCheck\(\);/,
	'by evaluating the page check in the view');
like($gtk, qr/GLib\.source_remove\(self\._update_poll_source\)/,
	'and the timer is removed when the panel is destroyed');

my $qt = read_file("$root/desktop/jawnos_desktop/qt_shell.py");
like($qt, qr/def _poll_for_update\(self\):/, 'the Qt shell polls natively too');
like($qt, qr/self\._update_poll\.start\(30000\)/,
	'on a 30s QTimer, which runs while the view is hidden');
like($qt, qr/window\.jawnosNativeHealthCheck\|\|function\(\)\{\}/,
	'by evaluating the page check in the view');
like($qt, qr/self\._update_poll\.timeout\.connect\(self\._poll_for_update\)/,
	'wired in the view constructor, so every manager view polls');

done_testing();
