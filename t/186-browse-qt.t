# tests-for: desktop/jawnos_desktop/browser.py desktop/jawnos_desktop/errorpage.py desktop/jawnos-browse desktop/tests/test_browse_control.py
# covers:    Browse is Qt WebEngine (no GTK): a named on-disk profile of its
#            own, the house certificate and capture permissions, the page
#            bridge and media keep-awake, the ad-block picker in an isolated
#            world, tabs/popups, downloads, find, history and the address
#            bar; plus a real offscreen construction and bridge round trip.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);
use RepoSource;

my $root = repo_root();
my $src = read_file("$root/desktop/jawnos_desktop/browser.py");
my $launcher = read_file("$root/desktop/jawnos-browse");

# ---- the engine and the profile ------------------------------------------

like($src, qr/from PySide6\.QtWebEngineWidgets import QWebEngineView/,
	'the window is Qt WebEngine');
like($src, qr/errorpage\.dark_page/,
	'and a failed load shows the shared dark error page');
like($src, qr/from PySide6\.QtWebEngineCore import \(\s*\n\s*QWebEngineDownloadRequest,/,
	'and uses the WebEngine core types');
like($src, qr/PROFILE_NAME = "jawnos-browse"/,
	'the profile has a name of its own');
like($src, qr/^_PROFILE = None$/m,
	'cached in a module-level strong reference');
like($src, qr/def browser_profile\(\):/,
	'built once by a process-wide accessor');
like($src, qr/QWebEngineProfile\(PROFILE_NAME, QApplication\.instance\(\)\)/,
	'parented to the application, not a window that closes');
unlike($src, qr/QWebEngineProfile\(PROFILE_NAME, self\)/,
	'never parented to the window');
my @profile_sites = ($src =~ /\bQWebEngineProfile\(\s*PROFILE_NAME\s*,/g);
is(scalar(@profile_sites), 1,
	'the process constructs exactly one profile');
like($src, qr/self\.page = BrowsePage\(window\.profile, self\)/,
	'every tab page uses the shared profile');
like($src, qr/def profile_store_dir\(\):\n(?:.*\n)*?    return os\.path\.join\(core\.config_dir\(\), PROFILE_DIR_NAME\)/,
	'the store is under the house config directory');
like($src, qr/PROFILE_DIR_NAME = "browse-webengine"/,
	'with a fixed directory beside the manager profile');
like($src, qr/ForcePersistentCookies/,
	'so cookies survive a restart');
like($src, qr/setPersistentStoragePath\(os\.path\.join\(store, "storage"\)\)/,
	'storage is the profile\'s own');
unlike($src, qr/QWebEngineProfile\("jawnos"/,
	'never the manager view\'s profile');

# ---- no GTK in the code path ---------------------------------------------

unlike($src, qr/import\s+gi\b|gi\.repository|from gi\.repository/,
	'no PyGObject import remains');
unlike($src, qr/Web[K]it2[.]|Gtk\.|Gdk\.|Gio\.|GLib\.|from gi[.]repository/,
	'and no WebKitGTK or GTK API symbol is left');
unlike($src, qr/from \. import webview|import webview/,
	'Browse no longer imports the WebKitGTK fallback');

# ---- the shared helpers, imported not edited ------------------------------

like($src, qr/from \.qt_shell import \(black_page, prepare_wayland_env,/,
	'the black page, Wayland and screen helpers are shared with qt_shell');
like($src, qr/_allow_screen_capture, _permission_host\)/,
	'including the one screen-capture answer');
like($src, qr/self\.certificateError\.connect\(trust\.accept_certificate\)/,
	'every page trusts only this install\'s certificates');
like($src, qr/black_page\(self\.page, self\.view\)/,
	'and the empty page is painted black');
like($src, qr/def grant_media_permissions\(page, screen_hosts=None\):/,
	'capture permissions are granted, with a screen allowlist');
like($src, qr/"MediaAudioCapture", "MediaVideoCapture",/,
	'microphone and camera named explicitly');
like($src, qr/"DesktopVideoCapture", "DesktopAudioVideoCapture"/,
	'and both screen-capture features');
like($src, qr/def house_screen_hosts\(\):/,
	'only the house origins may share the screen');
like($src, qr/manager_host\(\)/, 'the Manager ticket names the house host');
like($src, qr/_permission_host\(permission\.origin\(\)\) in screen_hosts/,
	'the modern permission path checks the screen origin');
like($src, qr/_permission_host\(origin\) in screen_hosts/,
	'and so does the legacy one');
like($src, qr/_allow_screen_capture\(\s*self, \{"QWebEngineSettings": QWebEngineSettings\}, screen_hosts\)/,
	'Browse answers getDisplayMedia with the shell\'s helper');
like($src, qr/permission\.grant\(\)/,
	'through the Qt 6.8 permission object');
like($src, qr/featurePermissionRequested/,
	'with the older feature request path kept');

# ---- the bridge, media and keep-awake ------------------------------------

like($src, qr/bridge\.BROWSE_BRIDGE_JS/,
	'the Browse shim is installed');
like($src, qr/bridge\.MEDIA_MONITOR_JS/,
	'and the page media monitor');
like($src, qr/keepawake\.ScreensaverInhibitor\(\)/,
	'media holds the screen awake');
like($src, qr/def on_media_message\(self, raw, tab\):/,
	'the media message is handled locally');
like($src, qr/def on_browse_message\(self, raw\):/,
	'JawnBrowse.open opens a tab in this window');
unlike($src, qr/app_public_pem|app_sign_b64/,
	'the app-key and manager-window actions are absent');

# ---- isolated ad-block picker --------------------------------------------

like($src, qr/ScriptWorldId\.UserWorld/,
	'the picker runs in an isolated script world');
like($src, qr/__jawnos_adblock_message/,
	'and reaches the bridge over a DOM event');
like($src, qr/class _AdInterceptor\(_InterceptorBase\)/,
	'the baseline is enforced by a request interceptor');
like($src, qr/def is_ad_host\(host\):/,
	'subdomain matching is a checked helper');
like($src, qr/info\.block\(True\)/,
	'a baseline ad request is blocked');

# ---- the features the GTK window had -------------------------------------

like($src, qr/def createWindow\(self, _window_type\):/,
	'popups and target=_blank become tabs');
like($src, qr/profile\.downloadRequested\.connect\(self\.on_download_requested\)/,
	'downloads are prompted for and saved');
like($src, qr/tab\.page\.findText\(/, 'find-in-page uses the engine');
like($src, qr/class History:/, 'the local history is kept');
like($src, qr/class SiteUsage:/, 'and site time is still accounted');
like($src, qr/self\.tabs = QTabWidget\(\)/, 'the window has tabs');
like($src, qr/setCornerWidget\(tab_actions, Qt\.Corner\.TopRightCorner\)/,
	'the bug controls sit at the end of the tab row');
like($src, qr/def _set_fullscreen_chrome\(self, on\):/,
	'a page fullscreen takes the window chrome off');
like($src, qr/self\.tabs\.tabBar\(\)\.setVisible\(False\)/,
	'including the tab strip');
like($src, qr/self\.toolbar\.setVisible\(False\)/,
	'and the tool bar');
like($src, qr/\("Ctrl\+L", self\.focus_address\)/,
	'Ctrl+L focuses the address bar');
like($src, qr/\("Ctrl\+T", lambda: self\.new_tab\(\)\)/,
	'Ctrl+T opens a tab');
like($src, qr/\("Alt\+Left", self\.go_back\)/,
	'Alt+Left goes back');
like($src, qr/SEARCH_PREFIX = "https:\/\/duckduckgo\.com\/\?q="/,
	'a phrase is searched');
like($src, qr/gpu\.prepare_env\(\)/,
	'the Chromium GPU flags are applied before the QApplication');
like($src, qr/prepare_wayland_env\(\)/,
	'and the Wayland hint when the session needs it');
like($src, qr/QT_LINUX_ACCESSIBILITY_ALWAYS_ON/,
	'Browse exposes its controls over AT-SPI for the desktop companion');

like($launcher, qr/from jawnos_desktop\.browser import main/,
	'the same launcher entry still starts Browse');

# ---- the local control socket and single instance -------------------------

like($src, qr/CONTROL_SOCKET_NAME = "browse-control\.sock"/,
	'the window listens on a per-user control socket');
like($src, qr/def control_socket_path\(\):/,
	'its path is one helper, overridable for tests');
like($src, qr/def control_listen\(path=None, logger=None\):/,
	'the listener is bound once per user');
like($src, qr/os\.chmod\(path, 0o600\)/,
	'and is readable only by the house user');
like($src, qr/def control_parse_request\(raw\):/,
	'requests are validated before reaching a page');
like($src, qr/class BrowseControlServer:/,
	'an accept loop serves the socket');
like($src, qr/def forward_to_running\(args, socket_path=None\):/,
	'a second launch forwards to the running window');
like($src, qr/def _control_dispatch\(self, request\):/,
	'and its answer comes from the GUI thread');
like($src, qr/def _control_open\(self, uri, new_tab=True\):/,
	'open reuses a blank tab or adds one');
like($src, qr/def _control_snapshot\(self, respond, expect=None, meta=None\):/,
	'read takes a read-only page snapshot');
like($src, qr/def snapshot_payload\(url, title, loading, text, limit=SNAPSHOT_MAX_TEXT, controls=None, media=None, focused=False\):/,
	'with the visible text capped, media listed bounded and focus reported');
like($src, qr/shadowRoot/,
	'the snapshot walk enters shadow trees');
like($src, qr/collectFrames\(window, 0\)/,
	'and same-origin frames');
like($src, qr/inView/,
	'listing in-viewport controls first');
like($src, qr/__jawnosFindKey/,
	'and installs the deep key finder the action scripts prefer');
like($src, qr/def _control_download\(/,
	'a download action arms the dialog-free save');
like($src, qr/_guide_download/,
	'and the download handler honours a fresh arm only');
like($src, qr/runJavaScript\(_SNAPSHOT_JS, got\)/,
	'reading the page runs one fixed snapshot script');
like($src, qr/data-jawnos-key/,
	'and keys the controls it names');
like($src, qr/def resolve_control_target\(controls, target\):/,
	'a target resolves by key or a unique label');
like($src, qr/def control_is_destructive\(control\):/,
	'destructive controls are refused');
like($src, qr/def _control_click\(self, target, respond, expect=None\):/,
	'click runs a fixed script against one keyed control');
like($src, qr/def _control_hover\(self, target, respond, expect=None\):/,
	'hover sends the hover events and moves the pointer to the control');
like($src, qr/def _control_select\(self, target, text, respond, expect=None\):/,
	'select chooses an option from a keyed list');
like($src, qr/def _control_key\(self, key, mods, respond, expect=None\):/,
	'key sends a real key event to the page view');
like($src, qr/def control_key_parse\(raw_key, raw_mods=None\):/,
	'with a closed key vocabulary');
like($src, qr/Deleting with delete or backspace needs the person's confirmation/,
	'delete and backspace need confirmation');
like($src, qr/Pressing with ctrl, alt or meta changes the machine/,
	'ctrl, alt and meta need confirmation');
like($src, qr/item\.options = opts/,
	'and a select lists its options in the snapshot');
like($src, qr/def _control_fill\(self, target, text, append, respond, expect=None\):/,
	'fill and type set a field value');
like($src, qr/def _control_scroll\(self, direction, amount, respond, expect=None\):/,
	'scroll moves the page');
like($src, qr/def _control_history\(self, which, respond, expect=None\):/,
	'back, forward and reload use the engine history');
like($src, qr/def _control_search\(self, query, respond, expect=None\):/,
	'search uses the browser\'s own search');
like($src, qr/def control_expect_check\(snapshot, expect\):/,
	'an expectation is checked against the fresh snapshot');

# ---- pure helpers, on the machine's python -------------------------------

my $python = qx{python3 --version 2>/dev/null};
SKIP: {
	skip 'python3 is not installed', 20 unless $python;

	my $dir = tempdir(CLEANUP => 1);
	my $py = "$dir/probe.py";
	write_file($py, <<'PY');
import os
import sys
import tempfile

sys.path.insert(0, sys.argv[1] + '/desktop')
from jawnos_desktop import browser

print('search:' + str(browser.address_url('how do magnets work')))
print('addr:' + str(browser.address_url('example.com')))
print('ftp:' + repr(browser.normalise_url('ftp://example.com/x')))
print('searchftp:' + repr(browser.search_url('ftp://example.com/x')))
print('private:' + str(browser.blocked_host('http://127.0.0.1:3000/')))
print('public:' + str(browser.blocked_host('https://example.com/')))
print('domain:' + browser.registrable_domain('https://www.tubitv.com/x'))
print('adsub:' + str(browser.is_ad_host('securepubads.g.doubleclick.net')))
print('adroot:' + str(browser.is_ad_host('doubleclick.net')))
print('adlook:' + str(browser.is_ad_host('doubleclick.net.example.com')))
print('adplain:' + str(browser.is_ad_host('example.com')))

path = os.path.join(tempfile.mkdtemp(), 'adblock.json')
store = browser.AdBlockStore(path)
print('enabled:' + str(store.enabled))
print('valid:' + browser._valid_selector('div.ad-slot:nth-of-type(2)'))
print('bad:' + repr(browser._valid_selector('div}body')))
uri = 'https://www.tubitv.com/watch/abc'
print('add:' + str(len(store.add(uri, 'div.ad-slot') or [])))
print('add2:' + str(len(store.add(uri, "iframe[src*='doubleclick.net']") or [])))
print('key:' + browser.registrable_domain(uri) + ':' +
      str(len(store.site_selectors('https://tubitv.com/other'))))
reloaded = browser.AdBlockStore(path)
print('reload:' + str(len(reloaded.site_selectors(uri))))
print('remove:' + str(len(reloaded.remove(uri, 'div.ad-slot'))))
print('clear:' + str(len(reloaded.clear(uri))))
PY

	my $out = qx{python3 "$py" "$root" 2>&1};
	like($out, qr/^search:https:\/\/duckduckgo\.com\/\?q=how\+do\+magnets\+work$/m,
		'a phrase becomes a search');
	like($out, qr/^addr:https:\/\/example\.com$/m,
		'a bare host becomes https');
	like($out, qr/^ftp:None$/m, 'a non-http scheme is not an address');
	like($out, qr/^searchftp:None$/m,
		'and is not searched either');
	like($out, qr/^private:True$/m, 'loopback is private');
	like($out, qr/^public:False$/m, 'a public host is not');
	like($out, qr/^domain:tubitv\.com$/m, 'the usage key is eTLD+1');
	like($out, qr/^adsub:True$/m, 'an ad subdomain matches');
	like($out, qr/^adroot:True$/m, 'the ad root matches');
	like($out, qr/^adlook:False$/m, 'a look-alike suffix does not');
	like($out, qr/^adplain:False$/m, 'an ordinary host does not');
	like($out, qr/^enabled:True$/m, 'blocking starts on');
	like($out, qr/^valid:div\.ad-slot:nth-of-type\(2\)$/m,
		'a selector survives validation');
	like($out, qr/^bad:''$/m, 'a brace cannot escape the sheet');
	like($out, qr/^add:1$/m, 'the first pick is stored');
	like($out, qr/^add2:2$/m, 'a second pick adds to the same site');
	like($out, qr/^key:tubitv\.com:2$/m,
		'www and the bare domain share one entry');
	like($out, qr/^reload:2$/m, 'the list survives a restart');
	like($out, qr/^remove:1$/m, 'one entry can be removed');
	like($out, qr/^clear:0$/m, 'and the site can be cleared');
}

# ---- the control socket unit suite, on the machine's python ----------------

SKIP: {
	skip 'python3 is not installed', 2 unless $python;

	my $out = qx{cd "$root" && python3 -m unittest discover -s desktop/tests -p 'test_browse_control.py' 2>&1};
	like($out, qr/^OK$/m, 'the control socket unit suite passes') or diag($out);
	unlike($out, qr/^(?:FAIL|ERROR):/m, 'with no failing cases');
}

# ---- a real, offscreen window --------------------------------------------

my $xvfb = $python && qx{command -v xvfb-run 2>/dev/null};
my $have_qt = 0;
if ($python) {
	$have_qt = system('python3', '-c',
		'import PySide6.QtWebEngineWidgets') == 0 ? 1 : 0;
}

SKIP: {
	skip 'xvfb-run is not installed', 2 unless $xvfb;
	skip 'PySide6 with Qt WebEngine is not installed', 2 unless $have_qt;

	my $dir = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	mkdir $home;
	my @cmd = ('xvfb-run', '-a', 'python3', "$root/desktop/jawnos-browse",
		'--check');
	my $out = qx{cd "$root" && HOME="$home" XDG_CONFIG_HOME="$home/.config" \
		XDG_CACHE_HOME="$home/.cache" XDG_DATA_HOME="$home/.local/share" \
		QTWEBENGINE_CHROMIUM_FLAGS='--disable-gpu --no-sandbox' \
		timeout 40 @cmd 2>&1};
	like($out, qr/jawnos-browse: window constructed/,
		'the Qt window constructs offscreen');
	ok(-d "$home/.config/jawnos/browse-webengine/storage",
		'under its own named profile directory');
}

# ---- a loaded page: bridge, ad blocker, media, popup ---------------------

SKIP: {
	skip 'xvfb-run is not installed', 8 unless $xvfb;
	skip 'PySide6 with Qt WebEngine is not installed', 8 unless $have_qt;

	my $dir = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	mkdir $home;
	my $py = "$dir/roundtrip.py";
	write_file($py, <<'PY');
import http.server
import json
import os
import sys
import tempfile
import threading

home = sys.argv[2]
os.environ['HOME'] = home
os.environ['XDG_CONFIG_HOME'] = home + '/.config'
os.environ['XDG_CACHE_HOME'] = home + '/.cache'
os.environ['XDG_DATA_HOME'] = home + '/.local/share'
os.environ['JAWNOS_BROWSE_ALLOW_PRIVATE'] = '1'
os.environ['QTWEBENGINE_CHROMIUM_FLAGS'] = '--disable-gpu --no-sandbox'
sys.path.insert(0, sys.argv[1] + '/desktop')
from jawnos_desktop import browser
from PySide6.QtCore import QTimer
from PySide6.QtWidgets import QApplication


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/two':
            body = b'<html><head><title>Two</title></head><body>two</body></html>'
        else:
            body = (b'<html><head><title>Probe Page</title></head><body>'
                    b'<ins class="adsbygoogle adbox">ad</ins>'
                    b'<a id="blank" href="/two" target="_blank">two</a>'
                    b'</body></html>')
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(('127.0.0.1', 0), Handler)
port = server.server_port
threading.Thread(target=server.serve_forever, daemon=True).start()
app = QApplication([])
window = browser.BrowserWindow(browser._parser().parse_args(
    ['--url', 'http://127.0.0.1:%d/' % port]))
window.show()
out = {}


def check():
    tab = window.current_tab()
    page = tab.page

    def got_world(value):
        out['adblock_object'] = 'object' in (value or '')
        page.runJavaScript(
            "document.getElementById('__jawnos_adblock_style') ?"
            " document.getElementById('__jawnos_adblock_style').textContent.length"
            " : -1", after_style)

    def after_style(length):
        out['cosmetic'] = bool(length and length > 0)
        page.runJavaScript(
            "window.webkit.messageHandlers.jawnos.postMessage("
            "JSON.stringify({action:'media_state',audio:true,video:false}));")
        window.bug_button.setChecked(True)
        page.runJavaScript(
            "window.webkit.messageHandlers.jawnos_adblock.postMessage("
            "JSON.stringify({action:'block',selector:'.adbox'}));", 2)
        page.runJavaScript(
            "document.getElementById('blank').click()")
        QTimer.singleShot(1600, finish)

    page.runJavaScript(
        "JSON.stringify({a: typeof window.__jawnosAdblock})", 2, got_world)


def finish():
    out['media'] = any(window._media.values())
    out['blocked'] = window.adblock.site_selectors(
        'http://127.0.0.1:%d/' % port)
    out['tabs'] = window.tabs.count()
    out['title'] = window.current_tab().page.title()
    out['profile'] = os.path.isdir(
        home + '/.config/jawnos/browse-webengine/storage')
    window.close()
    # Closing the window must not drop the profile: the page deletions may
    # still be queued, and a profile released under a live page aborts the
    # renderer.
    out['profile_after_close'] = (browser._PROFILE is not None
                                  and browser._PROFILE is window.profile)
    print('RESULT ' + json.dumps(out))
    app.quit()


QTimer.singleShot(3000, check)
QTimer.singleShot(12000, app.quit)
app.exec()
PY
	my $out = qx{HOME="$home" timeout 40 xvfb-run -a python3 "$py" "$root" "$home" 2>&1};
	like($out, qr/"adblock_object": true/,
		'the isolated ad-block object reaches the page world');
	like($out, qr/"cosmetic": true/,
		'and its cosmetic sheet is installed');
	like($out, qr/"media": true/, 'the media monitor reaches Python');
	like($out, qr/"blocked": \["\.adbox"\]/,
		'a bug-mode pick is stored for the site');
	like($out, qr/"tabs": 2/, 'target=_blank opened a tab');
	like($out, qr/"title": "Two"/, 'and the popup loaded there');
	like($out, qr/"profile": true/,
		'the profile lives under the house config directory');
	like($out, qr/"profile_after_close": true/,
		'and closing the window does not release it');
}

# ---- control socket: read and single-instance forward ---------------------

SKIP: {
	my $asserts = 7;
	skip 'xvfb-run is not installed', $asserts unless $xvfb;
	skip 'PySide6 with Qt WebEngine is not installed', $asserts unless $have_qt;

	my $dir = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	mkdir $home;
	my $py = "$dir/control.py";
	write_file($py, <<'PY');
import http.server
import json
import os
import subprocess
import sys
import threading
import time

root = sys.argv[1]
home = sys.argv[2]
work = sys.argv[3]
os.environ['HOME'] = home
os.environ['XDG_CONFIG_HOME'] = home + '/.config'
os.environ['XDG_CACHE_HOME'] = home + '/.cache'
os.environ['XDG_DATA_HOME'] = home + '/.local/share'
os.environ['XDG_STATE_HOME'] = home + '/.local/state'
os.environ['JAWNOS_BROWSE_ALLOW_PRIVATE'] = '1'
os.environ['JAWNOS_BROWSE_SOCKET'] = os.path.join(work, 'control.sock')
os.environ['QTWEBENGINE_CHROMIUM_FLAGS'] = '--disable-gpu --no-sandbox'
sys.path.insert(0, root + '/desktop')
from jawnos_desktop import browser
from PySide6.QtCore import QTimer
from PySide6.QtWidgets import QApplication


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/two':
            body = b'<html><head><title>Two</title></head><body>Second page</body></html>'
        else:
            body = (b'<html><head><title>Probe Page</title></head><body>'
                    b'<p>Hello control text</p></body></html>')
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server_http = http.server.HTTPServer(('127.0.0.1', 0), Handler)
port = server_http.server_port
threading.Thread(target=server_http.serve_forever, daemon=True).start()
base = 'http://127.0.0.1:%d' % port
app = QApplication([])
window = browser.BrowserWindow(browser._parser().parse_args(['--url', base + '/']))
window.show()
control = window.start_control_server()
out = {'server': control is not None}
result = {}


def read_until(title, tries=25):
    last = None
    for _ in range(tries):
        last = browser.control_request({'cmd': 'read'}, timeout=5)
        if isinstance(last, dict) and last.get('title') == title:
            return last
        time.sleep(0.2)
    return last


def client():
    result['read1'] = read_until('Probe Page')
    launcher = os.path.join(root, 'desktop', 'jawnos-browse')
    try:
        proc = subprocess.run(
            [sys.executable, launcher, '--url', base + '/two'],
            capture_output=True, text=True, timeout=15, env=os.environ.copy())
        result['launch_rc'] = proc.returncode
        result['launch_err'] = (proc.stderr or '')[-200:]
    except Exception as exc:
        result['launch_rc'] = -1
        result['launch_err'] = str(exc)
    result['read2'] = read_until('Two')
    result['done'] = True


threading.Thread(target=client, daemon=True).start()


def finish():
    out['read1'] = result.get('read1')
    out['read2'] = result.get('read2')
    out['launch_rc'] = result.get('launch_rc')
    out['launch_err'] = result.get('launch_err')
    out['tabs'] = window.tabs.count()
    out['title'] = window.current_tab().page.title()
    window.close()
    print('RESULT ' + json.dumps(out))
    app.quit()


def poll():
    if result.get('done'):
        finish()
    else:
        QTimer.singleShot(100, poll)


QTimer.singleShot(100, poll)
QTimer.singleShot(15000, lambda: (print('RESULT ' + json.dumps({'timeout': True})),
                                 app.quit()))
app.exec()
PY
	my $out = qx{HOME="$home" timeout 45 xvfb-run -a python3 "$py" "$root" "$home" "$dir" 2>&1};
	like($out, qr/"server": true/, 'the window serves the control socket');
	like($out, qr/"read1": \{[^}]*"title": "Probe Page"[^}]*"text": "[^"]*Hello control text/,
		'read returns the page title and visible text');
	like($out, qr/"launch_rc": 0/, 'a second launch forwards and exits cleanly');
	like($out, qr/"launch_err": ""/, 'with nothing on stderr');
	like($out, qr/"tabs": 2/, 'and opens a tab in the running window');
	like($out, qr/"read2": \{[^}]*"title": "Two"[^}]*"text": "[^"]*Second page/,
		'the next read sees the forwarded page');
	like($out, qr/"title": "Two"/, 'and that tab is in front');
}

# ---- control socket: keyed controls, fill, click, expect, refusal --------

SKIP: {
	my $asserts = 20;
	skip 'xvfb-run is not installed', $asserts unless $xvfb;
	skip 'PySide6 with Qt WebEngine is not installed', $asserts unless $have_qt;

	my $dir = tempdir(CLEANUP => 1);
	my $home = "$dir/home";
	mkdir $home;
	my $py = "$dir/actions.py";
	write_file($py, <<'PY');
import http.server
import json
import os
import sys
import threading
import time

root = sys.argv[1]
home = sys.argv[2]
work = sys.argv[3]
os.environ['HOME'] = home
os.environ['XDG_CONFIG_HOME'] = home + '/.config'
os.environ['XDG_CACHE_HOME'] = home + '/.cache'
os.environ['XDG_DATA_HOME'] = home + '/.local/share'
os.environ['XDG_STATE_HOME'] = home + '/.local/state'
os.environ['JAWNOS_BROWSE_ALLOW_PRIVATE'] = '1'
os.environ['JAWNOS_BROWSE_SOCKET'] = os.path.join(work, 'actions.sock')
os.environ['QTWEBENGINE_CHROMIUM_FLAGS'] = '--disable-gpu --no-sandbox'
sys.path.insert(0, root + '/desktop')
from jawnos_desktop import browser
from PySide6.QtCore import QTimer
from PySide6.QtWidgets import QApplication

FORM = (b'<html><head><title>Form Page</title></head><body>'
        b'<form id="f" onsubmit="event.preventDefault(); document.title='
        b'\'submitted \'+document.getElementById(\'q\').value;">'
        b'<input id="q" name="q" aria-label="Search" value=""></form>'
        b'<button id="go" onclick="document.getElementById(\'out\').textContent='
        b'\'Clicked \'+document.getElementById(\'q\').value;'
        b'document.title=\'Found \'+document.getElementById(\'q\').value;">Search</button>'
        b'<a href="/two">Next page</a>'
        b'<a href="/two"><img alt="Donnie Darko poster" width="40" height="20" '
        b'src="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="></a>'
        b'<button id="del">Delete</button>'
        b'<select id="quality" aria-label="Quality">'
        b'<option value="auto">Auto</option><option value="hd">HD</option></select>'
        b'<div id="hoverme" role="button" aria-label="Hover me" '
        b'onmouseover="document.getElementById(\'hov\').textContent=\'hovered\'">Hover</div>'
        b'<div id="hov">no</div>'
        b'<div id="out">none</div></body></html>')
TWO = b'<html><head><title>Two</title></head><body>Second page</body></html>'


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = TWO if self.path == '/two' else FORM
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server_http = http.server.HTTPServer(('127.0.0.1', 0), Handler)
port = server_http.server_port
threading.Thread(target=server_http.serve_forever, daemon=True).start()
base = 'http://127.0.0.1:%d' % port
app = QApplication([])
window = browser.BrowserWindow(browser._parser().parse_args(['--url', base + '/form']))
window.show()
control = window.start_control_server()
out = {'server': control is not None}
result = {}


def read_until(title, tries=25):
    last = None
    for _ in range(tries):
        last = browser.control_request({'cmd': 'read'}, timeout=5)
        if isinstance(last, dict) and last.get('title') == title:
            return last
        time.sleep(0.2)
    return last


def key_for(controls, role, label):
    for c in controls or []:
        if c.get('role') == role and c.get('label') == label:
            return c.get('key')
    return ''


def client():
    first = read_until('Form Page')
    controls = first.get('controls') or []
    result['controls'] = [[c.get('key'), c.get('role'), c.get('label')] for c in controls]
    fkey = key_for(controls, 'textbox', 'Search')
    bkey = key_for(controls, 'button', 'Search')
    dkey = key_for(controls, 'button', 'Delete')
    nkey = key_for(controls, 'link', 'Next page')
    skey = key_for(controls, 'select', 'Quality')
    hkey = key_for(controls, 'button', 'Hover me')
    filled = browser.control_request(
        {'cmd': 'fill', 'target': fkey, 'text': 'Donnie Darko'}, timeout=6)
    result['fill_value'] = next((c.get('value') for c in filled.get('controls') or []
                                 if c.get('key') == fkey), '')
    typed = browser.control_request(
        {'cmd': 'type', 'target': fkey, 'text': '!'}, timeout=6)
    result['type_value'] = next((c.get('value') for c in typed.get('controls') or []
                                 if c.get('key') == fkey), '')
    selected = browser.control_request(
        {'cmd': 'select', 'target': skey, 'text': 'HD'}, timeout=6)
    sel_ctl = next((c for c in selected.get('controls') or []
                    if c.get('key') == skey), {})
    result['select_value'] = sel_ctl.get('value')
    result['select_options'] = [[o.get('label'), o.get('value'), bool(o.get('selected'))]
                                for o in sel_ctl.get('options') or []]
    missing = browser.control_request(
        {'cmd': 'select', 'target': skey, 'text': '4K'}, timeout=6)
    result['select_missing_ok'] = missing.get('ok')
    clicked = browser.control_request(
        {'cmd': 'click', 'target': bkey,
         'expect': {'title_contains': 'Found Donnie Darko'}}, timeout=6)
    result['click_title'] = clicked.get('title')
    result['click_verified'] = clicked.get('verified')
    result['click_text'] = clicked.get('text')
    refused = browser.control_request(
        {'cmd': 'click', 'target': dkey}, timeout=6)
    result['delete_ok'] = refused.get('ok')
    result['delete_error'] = refused.get('error', '')
    hovered = browser.control_request(
        {'cmd': 'hover', 'target': hkey}, timeout=6)
    result['hover_ok'] = hovered.get('ok')
    result['hover_text'] = hovered.get('text')
    browser.control_request(
        {'cmd': 'fill', 'target': fkey, 'text': 'Donnie Darko!'}, timeout=6)
    keyed = browser.control_request({'cmd': 'key', 'key': 'Enter'}, timeout=6)
    result['key_ok'] = keyed.get('ok')
    result['key_title'] = keyed.get('title')
    key_del = browser.control_request({'cmd': 'key', 'key': 'Delete'}, timeout=6)
    result['key_delete_ok'] = key_del.get('ok')
    result['key_delete_error'] = key_del.get('error', '')
    key_ctrl = browser.control_request(
        {'cmd': 'key', 'key': 'Tab', 'mods': 'ctrl'}, timeout=6)
    result['key_ctrl_ok'] = key_ctrl.get('ok')
    result['key_ctrl_error'] = key_ctrl.get('error', '')
    scrolled = browser.control_request(
        {'cmd': 'scroll', 'direction': 'down', 'amount': 2}, timeout=6)
    result['scroll_ok'] = scrolled.get('ok')
    result['scroll_action'] = scrolled.get('action')
    moved = browser.control_request({'cmd': 'click', 'target': nkey}, timeout=6)
    result['nav_title'] = moved.get('title')
    result['done'] = True


threading.Thread(target=client, daemon=True).start()


def finish():
    out.update(result)
    window.close()
    print('RESULT ' + json.dumps(out))
    app.quit()


def poll():
    if result.get('done'):
        finish()
    else:
        QTimer.singleShot(100, poll)


QTimer.singleShot(100, poll)
QTimer.singleShot(20000, lambda: (print('RESULT ' + json.dumps({'timeout': True})),
                                 app.quit()))
app.exec()
PY
	my $out = qx{HOME="$home" timeout 50 xvfb-run -a python3 "$py" "$root" "$home" "$dir" 2>&1};
	like($out, qr/"server": true/, 'the actions window serves the socket');
	like($out, qr/"textbox", "Search"/, 'the snapshot names the text field');
	like($out, qr/"button", "Search"/, 'and the button');
	like($out, qr/"link", "Next page"/, 'and the link');
	like($out, qr/"link", "Donnie Darko poster"/, 'and a link named by its image alt text');
	like($out, qr/"fill_value": "Donnie Darko"/, 'fill sets the field value');
	like($out, qr/"type_value": "Donnie Darko!"/, 'type appends to it');
	like($out, qr/"select_value": "hd"/, 'select chooses an option by its label');
	like($out, qr/\["HD", "hd", true\]/, 'and the snapshot lists the options');
	like($out, qr/"select_missing_ok": false/, 'a missing option is refused');
	like($out, qr/"click_title": "Found Donnie Darko!"/,
		'click fires the page handler and returns the new title');
	like($out, qr/"click_verified": 1.*"click_text": "[^"]*Clicked Donnie Darko!/s,
		'and the expectation is checked against the fresh page text');
	like($out, qr/"delete_ok": false.*destructive/s,
		'a destructive control is refused');
	like($out, qr/"hover_ok": true/, 'hover succeeds');
	like($out, qr/"hover_text": "[^"]*hovered/s, 'and triggers the page handler');
	like($out, qr/"key_ok": true.*"key_title": "submitted Donnie Darko!"/s,
		'key Enter submits the focused form');
	like($out, qr/"key_delete_ok": false, "key_delete_error": "[^"]*confirmation/s,
		'a delete key needs confirmation');
	like($out, qr/"key_ctrl_ok": false, "key_ctrl_error": "[^"]*confirmation/s,
		'ctrl with a key needs confirmation');
	like($out, qr/"scroll_ok": true/, 'scroll succeeds');
	like($out, qr/"nav_title": "Two"/, 'a link click navigates');
}

# --- screen capture is the house's, and only the house's --------------------
{
	my $dir = tempdir(CLEANUP => 1);
	my $py = "$dir/perm.py";
	write_file($py, <<'PERM');
from PySide6.QtCore import QUrl
from jawnos_desktop import browser

class Signal:
    def __init__(self):
        self.callback = None
    def connect(self, callback):
        self.callback = callback

class Page:
    def __init__(self):
        self.permissionRequested = Signal()

class Permission:
    def __init__(self, feature, origin):
        self.feature = feature
        self.origin_url = QUrl(origin)
        self.answer = None
    def permissionType(self):
        return self.feature
    def origin(self):
        return self.origin_url
    def grant(self):
        self.answer = 'grant'
    def deny(self):
        self.answer = 'deny'

def decide(feature, origin, hosts):
    page = Page()
    browser.grant_media_permissions(page, hosts)
    permission = Permission(feature, origin)
    page.permissionRequested.callback(permission)
    return permission.answer

P = browser.QWebEnginePermission.PermissionType
print('house-screen', decide(P.DesktopVideoCapture, 'https://127.0.0.1:3001/', {'127.0.0.1'}))
print('public-screen', decide(P.DesktopVideoCapture, 'https://example.com/', {'127.0.0.1'}))
print('default-screen', decide(P.DesktopVideoCapture, 'https://127.0.0.1:3001/', None))
print('public-mic', decide(P.MediaAudioCapture, 'https://example.com/', {'127.0.0.1'}))
PERM
	my $out = `cd "$root" && QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop timeout 30 python3 "$py" 2>&1`;
	SKIP: {
		skip 'PySide6 is not installed here', 4
			if $out =~ /No module named .PySide6|ModuleNotFoundError/;
		like($out, qr/^house-screen grant$/m,
			'a house origin is granted the screen');
		like($out, qr/^public-screen deny$/m,
			'a public origin is denied the screen');
		like($out, qr/^default-screen deny$/m,
			'a page with no screen allowlist is denied');
		like($out, qr/^public-mic grant$/m,
			'microphone capture still follows the old rule');
	}
}

done_testing();
