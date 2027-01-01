# tests-for: desktop/jawnos_desktop/qt_shell.py desktop/jawnos_desktop/video_native.py desktop/jawnos_desktop/browser.py desktop/jawnos_desktop/ble.py desktop/jawnos_desktop/gps.py desktop/jawnos_desktop/qt_panel.py desktop/jawnos_desktop/bridge.py desktop/jawnos_desktop/keepawake.py desktop/jawnos_desktop/gpu.py desktop/jawnos_desktop/theme.py desktop/jawnos_desktop/errorpage.py desktop/jawnos_desktop/core.py desktop/jawnos_desktop/webauthn.py desktop/jawnos-desktop desktop/jawnos-qt desktop/wayland/jawnos-session desktop/install.sh scripts/jawnos_deps.pl
# covers:    the Qt WebEngine desktop shell is the only engine: the same Manager
#           page in Chromium, which is the engine with WebRTC, the ticket cookie
#           kept on disk, microphone/camera grants, the house's own certificate
#           accepted, the page bridge, supervision, the control panel's look and
#           tray, the GPU flags that keep the embedded card in use, a reload when
#           a renderer is killed or traps, a video's fullscreen, and the opt-in
#           native video child: its env-gated capability, the allowlisted
#           video_embed request, the /play and geometry validation, and the
#           same-profile child. WebKitGTK is the opt-in second engine
#           (t/187); this file pins the Qt shell and the launcher dispatch.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);

my $root = "$FindBin::Bin/..";
my $qt = read_file("$root/desktop/jawnos_desktop/qt_shell.py");
my $browse = read_file("$root/desktop/jawnos_desktop/browser.py");
my $ble = read_file("$root/desktop/jawnos_desktop/ble.py");
my $panel = read_file("$root/desktop/jawnos_desktop/qt_panel.py");
my $keepawake = read_file("$root/desktop/jawnos_desktop/keepawake.py");
my $bridge = read_file("$root/desktop/jawnos_desktop/bridge.py");
my $gpu = read_file("$root/desktop/jawnos_desktop/gpu.py");
my $theme = read_file("$root/desktop/jawnos_desktop/theme.py");
my $errpage = read_file("$root/desktop/jawnos_desktop/errorpage.py");
my $core = read_file("$root/desktop/jawnos_desktop/core.py");
my $core_process = read_file("$root/desktop/jawnos_desktop/core_process.py");
my $webauthn = read_file("$root/desktop/jawnos_desktop/webauthn.py");
my $package = read_file("$root/desktop/jawnos_desktop/__init__.py");
my $entry = read_file("$root/desktop/jawnos-desktop");
my $install = read_file("$root/desktop/install.sh");
my $deps = read_file("$root/scripts/jawnos_deps.pl");
my $session = read_file("$root/desktop/wayland/jawnos-session");
my $launcher = "$root/desktop/jawnos-qt";

# The view is a house page, not a tab: keep Chromium from throttling a window
# that is behind another one (Zed), so its socket beats and revision handling
# still run while the person is elsewhere. This is the default; the opt-in
# --power-saver path (and its omissions) is covered in t/186-desktop-power.t.
like($entry, qr/_CHROMIUM_FLAGS/, 'the launcher names the no-throttle flags');
like($entry, qr/--disable-background-timer-throttling/, 'keeping timers at full rate');
like($entry, qr/--disable-backgrounding-occluded-windows/, 'and an occluded window live');
like($entry, qr/--disable-renderer-backgrounding/, 'and the renderer at normal priority');
my $flag_at = index($entry, 'QTWEBENGINE_CHROMIUM_FLAGS');
my $qt_at = index($entry, 'if not _qt_available');
ok($flag_at >= 0 && $qt_at > $flag_at, 'the flags are set before Qt WebEngine starts');

like($qt, qr/from PySide6\.QtWebEngineWidgets import QWebEngineView/,
	'the shell is Qt WebEngine');
like($qt, qr/QWebEngineProfile\("jawnos", app\)/, 'a named, on-disk profile');
my @shell_profile_sites = ($qt =~ /\bQWebEngineProfile\(\s*"jawnos"/g);
is(scalar(@shell_profile_sites), 1,
	'one profile for the process, not one per window');
like($qt, qr/def _close_shell_pages\(\):/,
	'every page is destroyed before the profile');
like($qt, qr/code = app\.exec\(\)(?:.*\n)*?\s*_close_shell_pages\(\)/,
	'teardown runs after the loop, before the app lets the profile go');
like($qt, qr/QApplication\.sendPostedEvents\(None, QEvent\.Type\.DeferredDelete\)/,
	'queued page deletions are flushed before the profile is released');
like($qt, qr/profile\.deleteLater\(\)/,
	'and the profile is released last');
like($qt, qr/ForcePersistentCookies/, 'so the login cookie survives a restart');
like($qt, qr/MediaAudioCapture/, 'the microphone permission is granted');
like($qt, qr/MediaAudioVideoCapture/, 'and the camera/audio pair');
like($qt, qr/certificateError/, 'the house self-signed certificate is accepted');
like($qt, qr/typeof RTCPeerConnection/, 'the probe asks the engine for WebRTC');
like($qt, qr/createOffer\(\)/, 'and proves it with a real offer');
like($qt, qr/UNMASKED_RENDERER_WEBGL/,
	'and reports which renderer paints (software, or the Intel card)');
like($qt, qr/--probe/, 'the probe is a command-line mode');
like($qt, qr/def ticket_url/, 'it reads the same stored ticket as always');
like($qt, qr/def ticket_url\(jawn_dir=None\)/, 'and can look in the installed tree too');
like($qt, qr/ticket_url\(settings\["jawn_dir"\]\)/, 'which is what the launcher passes it');
like($qt, qr/def _probe_url/, 'the probe uses a real origin for the bridge');

# A controller's panel has no window manager, so a fullscreen request is
# addressed to nobody and the window keeps the 1100x820 fallback - the
# launcher's four columns then lay out 1.25x wider than the 854x480 glass.
like($qt, qr/def _fill_screen\(app, view\)/, 'the shell sizes itself to the screen');
like($qt, qr/view\.resize\(screen\.size\(\)\)/, 'instead of trusting the window manager');
like($qt, qr/elif settings\.get\("fullscreen"\):\n\s+_fill_screen\(app, view\)/,
	'every fullscreen start goes through it');
my $fullscreen_calls = () = $qt =~ /view\.showFullScreen\(\)/g;
is($fullscreen_calls, 1, 'and the bare call survives only inside that helper');
like($qt, qr/def manager_url/, 'and derives the manager URL from it');
like($qt, qr/def landed_on_gate/, 'the Gate landing is told from a Manager load');
like($qt, qr/url = manager or ticket/,
	'the Manager opens first; the ticket only when the Manager answers with the Gate');

my $gatecheck = `cd "$root" && PYTHONPATH=desktop python3 -c 'from jawnos_desktop.qt_shell import landed_on_gate as g; print(g("https://h:1/manager","Gate","https://h:1/manager"), g("https://h:1/manager","Dev","https://h:1/manager"), g("https://h:1/ticket","Gate","https://h:1/manager"))' 2>&1`;
like($gatecheck, qr/^True False False\s*$/m,
	'a Gate title on the Manager host is the Gate; other titles and hosts are not');

# A lapsed session reloads the page mid-run (02_settings_ajax_hidden.js), so
# the Gate hand-over is not a launch-only step; the count only stops a refused
# ticket from looping the view.
like($qt, qr/def gate_ticket_due/, 'the Gate hand-over is decided on every load');
unlike($qt, qr/ticket_tried/, 'no first-load-only flag blocks a later lapse');
like($qt, qr/if on_manager and not gate:.*?gate_retry\["attempts"\] = 0/s,
	'a Manager page that loads clears the Gate episode');

my $gateretry = `cd "$root" && PYTHONPATH=desktop python3 -c 'from jawnos_desktop.qt_shell import gate_ticket_due as d; print(d(0,"ticket",True,False), d(2,"ticket",True,False), d(3,"ticket",True,False), d(0,"",True,False), d(0,"ticket",False,False), d(0,"ticket",True,True))' 2>&1`;
like($gateretry, qr/^True True False False False False\s*$/m,
	'the ticket is offered until the episode is spent, and never without a ticket, off the Gate, or while the ticket loads');

# A rotation (app_ticket.pl) leaves the rotated URL in the keyring and writes
# the new one into the tree's .shots. The shell tries the stored ticket first,
# then the tree's, and stores whichever actually signs in.
like($qt, qr/def ticket_candidates/, 'the stored and tree tickets are both candidates');
like($qt, qr/def store_ticket/, 'a ticket that signs in is stored back');
like($qt, qr/def gate_ticket_choice/, 'the next hand-over picks the next candidate');
like($qt, qr/def tree_tickets/, 'both .shots copies are candidates, not just the installed one');
like($qt, qr/document\.querySelector\('\.denial_image'\)/,
	'the denial drawing is the proof a ticket page was refused');
like($qt, qr/ticket_won\["ok"\] and ticket_used and ticket_used != stored_ticket_now/,
	'a Manager load after a winning ticket persists it when it differs from the stored one');

my $ticketchoice = `cd "$root" && PYTHONPATH=desktop python3 -c 'from jawnos_desktop.qt_shell import gate_ticket_choice as c; print(c(0,["a","b"]), c(1,["a","b"]), c(2,["a","b"]), c(3,["a","b"]), c(0,[]))' 2>&1`;
like($ticketchoice, qr/^a b b None None\s*$/m,
	'the stored ticket first, a refused one gives way to the tree ticket, and the limit still ends the episode');

my $ticketcands = `cd "$root" && PYTHONPATH=desktop python3 -c '
import jawnos_desktop.qt_shell as q
q.stored_ticket = lambda: "https://h/box_office/OLD"
q.tree_tickets = lambda jawn_dir=None: ["https://h/box_office/NEW"]
print("c1=" + ",".join(t.rsplit("/", 1)[-1] for t in q.ticket_candidates("/x")))
q.tree_tickets = lambda jawn_dir=None: ["https://h/box_office/OLD"]
print("c2=" + ",".join(t.rsplit("/", 1)[-1] for t in q.ticket_candidates("/x")))
q.stored_ticket = lambda: None
q.tree_tickets = lambda jawn_dir=None: ["https://h/box_office/NEW"]
print("c3=" + q.ticket_url("/x").rsplit("/", 1)[-1])
' 2>&1`;
like($ticketcands, qr/\Ac1=OLD,NEW\nc2=OLD\nc3=NEW\n?\z/,
	'the stored ticket comes first, duplicates collapse, and the tree ticket is the fallback');

my $treetickets = `cd "$root" && PYTHONPATH=desktop python3 -c '
import os, tempfile
import jawnos_desktop.qt_shell as q
base = tempfile.mkdtemp()
q.ROOT_DIR = base
root_shots = os.path.join(base, ".shots"); os.makedirs(root_shots)
tree = os.path.join(base, "tree"); os.makedirs(os.path.join(tree, ".shots"))
old = os.path.join(root_shots, "ticket.txt")
new = os.path.join(tree, ".shots", "ticket.txt")
open(old, "w").write("https://h/box_office/ROOT")
open(new, "w").write("https://h/box_office/TREE")
os.utime(old, (1000000000, 1000000000))
os.utime(new, (1000000001, 1000000001))
print(",".join(t.rsplit("/", 1)[-1] for t in q.tree_tickets(tree)))
' 2>&1`;
like($treetickets, qr/\ATREE,ROOT\s*\z/,
	'both .shots copies are read, newest first, so a stale installed copy cannot hide the rotation');

like($entry, qr/JAWNOS_DESKTOP_ENGINE/, 'the engine can still be chosen by environment');
like($entry, qr/--engine/, 'and by flag');
like($entry, qr/from jawnos_desktop\.qt_shell import main/, 'the Qt branch dispatches to qt_shell');
like($entry, qr/from jawnos_desktop\.gtk_panel import main/, 'and the WebKitGTK branch to the GTK panel');
unlike($entry, qr/a != "--no-start"/, 'passing --no-start through to the GTK dashboard');
like($entry, qr/choose_engine\(requested, _saved_engine\(\)/,
	'the saved panel setting is consulted when no flag or env names an engine');
ok(-x $launcher, 'jawnos-qt is directly runnable');

# The second engine lives in gtk_shell.py/gtk_panel.py (t/187); the old
# module names stay gone so nothing imports the pre-removal paths.
ok(-e "$root/desktop/jawnos_desktop/gtk_shell.py", 'the WebKitGTK view exists under its new name');
ok(-e "$root/desktop/jawnos_desktop/gtk_panel.py", 'and its GTK panel too');
ok(!-e "$root/desktop/jawnos_desktop/ui.py", 'the old ui.py name stays deleted');
ok(!-e "$root/desktop/jawnos_desktop/webview.py", 'the old webview.py name stays deleted');
unlike($entry, qr/^\s*(?:from|import)\s+gi\b/m, 'the entry does not import PyGObject itself');
unlike($entry, qr/jawnos_desktop\.(?:ui|webview)\b|from gi[.]repository/,
	'and names no pre-removal GTK module');
like($install, qr/web[kK]it2gtk-4\.1/,
	'the installer names the WebKitGTK packages for the opt-in engine');
like($install, qr/requires PySide6 with Qt WebEngine/,
	'and still says the Qt WebEngine view is required');
like($deps, qr/have_webkitgtk/,
	'the dependency checker probes WebKitGTK (t/187 covers the engine registry)');
like($deps, qr/gir1[.]2-web[kK]it2-4\.1/,
	'and names its Debian packages');
like($deps, qr/'gst-inspect-1\.0'[^\n]*optional\s*=>\s*1/,
	'the video engine GStreamer tools are optional runtime rows, never a desktop requirement');
like($package, qr/setdefault\("QT_QPA_PLATFORMTHEME", "generic"\)/,
	'Qt is kept off its GTK platform theme, which would map libgtk-3');

# On a desktop that normally selects Qt's GTK theme (XFCE here), importing the
# package must leave no GTK library in the process.
my $gtk = `cd "$root" && XDG_CURRENT_DESKTOP=XFCE QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop python3 -c 'import jawnos_desktop; from PySide6.QtWidgets import QApplication; app = QApplication([]); print("gtk-mapped", "libgtk" in open("/proc/self/maps").read())' 2>&1`;
SKIP: {
	skip 'PySide6 is not installed here', 1
		if $gtk =~ /No module named .PySide6|ModuleNotFoundError/;
	like($gtk, qr/^gtk-mapped False$/m, 'no libgtk is mapped under a GTK desktop');
}

# The engine resolver, without starting a GUI. Auto prefers Qt on a machine
# that has it (and the fallback names Qt first where it has neither);
# explicit qt/webkit are deterministic, and ladybird is refused by name.
my $choose = `cd "$root" && python3 -c 'import runpy; m=runpy.run_path("desktop/jawnos-desktop"); print(m["choose_engine"]("auto"), m["choose_engine"]("qt"), m["choose_engine"]("webkit"))' 2>&1`;
like($choose, qr/^(?:jawn-web|qt|webkit) qt webkit$/m, 'the resolver returns the default (jawn-web when its staged host answers, else Qt) for auto, Qt for qt, WebKitGTK for webkit');
my $saved = `cd "$root" && python3 -c 'import runpy; m=runpy.run_path("desktop/jawnos-desktop"); print(m["choose_engine"]("", saved="webkit"))' 2>&1`;
like($saved, qr/^webkit$/m, 'and a saved panel setting breaks an empty request');
my $ladybird = `cd "$root" && python3 -c 'import runpy; m=runpy.run_path("desktop/jawnos-desktop"); print(m["choose_engine"]("ladybird"))' 2>&1`;
like($ladybird, qr/Ladybird engine is deferred/,
	'and refuses ladybird by name while it is deferred');

# The page bridge: the shim the Qt shell installs gives the page the same
# handlers WebKitGTK registers, and the shared module holds the key and scripts.
like($qt, qr/__jawnQtBridge/, 'the page is given a Qt bridge object');
like($qt, qr/QWebChannel/, 'over QWebChannel');
like($qt, qr/messageHandlers\[name\]/, 'and the WebKit handler names the page checks');
like($qt, qr/window\.JawnDesktop/, 'the desktop marker universal.js keys app login off');
like($qt, qr/def handle_message\([^)]*allowed_host/,
	'the handler receives the window\'s manager host');
like($qt, qr/def _qurl_host/, 'and reads a QUrl host with the right API');
unlike($qt, qr/\.url\(\)\.hostname\(\)/, 'not the urlparse spelling');
like($qt, qr/handle_message\(name, raw, page_obj, view_obj, allowed_host,\s*\n?\s*manager_base\)/,
	'and the bridge passes the window\'s manager base through');
like($qt, qr/bridge\.app_public_pem|bridge\.app_sign_b64/,
	'the app key is answered through the shared bridge');
like($bridge, qr/def app_public_pem/, 'the app key lives in the toolkit-neutral module');
like($bridge, qr/def app_sign_b64/, 'with its signer');
like($bridge, qr/def browse_launcher/, 'and the Browse launcher');
like($bridge, qr/BROWSE_BRIDGE_JS/, 'the Browse shim');
like($bridge, qr/MEDIA_MONITOR_JS/, 'and the media monitor the keep-awake uses');

# Native video hosting: the shell tells a page it is in the Qt view, and
# whether this build can place a child QWebEngineView over it. The marker is
# absent on an external page, so Music keeps its in-page <video>; inside the
# shell it is present, and canEmbed is the effective (env-gated) capability.
like($bridge, qr/def video_host_flags\(hostable, embed_supported=False[^)]*\)/,
	'one pure decision for the video-host marker');
like($bridge, qr/def video_host_js\(hostable, embed_supported=False[^)]*\)/,
	'and one page script built from it');
like($qt, qr/bridge\.video_host_js\(True, video_embed_enabled\(\)\)/,
	'the shell injects the marker with the effective capability');
like($qt, qr/^VIDEO_EMBED_SUPPORTED = False$/m,
	'the build floor is off: the embed is opt-in');
like($qt, qr/def video_embed_enabled\(\):/, 'and the env opt-in decides the effective flag');
like($qt, qr/JAWN_VIDEO_EMBED/, 'the operator opts in with JAWN_VIDEO_EMBED');
unlike($browse, qr/video_host_js/,
	'Browse, a real browser, does not advertise native video hosting');

# The action is allowlisted and follows the existing __jawnAppResult reply.
like($qt, qr/"resume_fullscreen",\s*\n\s*"video_embed", "video_native", "rtc_sidecar",\s*\n\s*"native_apps", "native_launch",\s*\n\s*"sway_windows", "sway_window_action",\s*\n\s*"sway_desk"\)/,
	'video_embed, video_native, the rtc sidecar, native apps and native windows are allowlisted bridge actions');
like($qt, qr/def video_embed_command\(message, view_obj\):/,
	'one handler owns its four ops');
like($qt, qr/state\["page"\]\.runJavaScript\(script\)/,
	'controls run as validated script in the child');
like($qt, qr/QWebEngineView\(view_obj\)/, 'the child is a view of its window');
like($qt, qr/QWebEnginePage\(profile, child\)/,
	'and shares the one jawnos profile');
like($qt, qr/child\.setGeometry\(x, y, width, height\)/, 'the rect positions it');
like($qt, qr/child\.raise_\(\)/, 'and raises it over the page');
like($qt, qr/page_obj\.loadStarted\.connect\(_forget_video_embed\)/,
	'a main-page navigation forgets the child');
like($qt, qr/video_embeds\["teardowns"\]/, 'each window registers its teardown');
like($qt, qr/for teardown in list\(video_embeds\["teardowns"\]\):/,
	'the child is destroyed before the profile');

# The camera gaze ring is drawn natively over every window.
like($qt, qr/class GazeOverlay\(QWidget\)/, 'the Qt shell has a native gaze overlay widget');
like($qt, qr/WindowTransparentForInput/, 'the overlay lets pointer events through');
like($qt, qr/WindowStaysOnTopHint/, 'and stays above other windows');
like($qt, qr/WA_TranslucentBackground/, 'with a transparent background');
like($qt, qr/WA_TransparentForMouseEvents/, 'and no mouse events');
like($qt, qr/WindowDoesNotAcceptFocus/, 'and never takes focus');
like($qt, qr/def gaze_overlay_command\(message, view_obj\):/, 'one handler owns the gaze overlay ops');
like($qt, qr/"gaze_overlay"/, 'gaze_overlay is an allowlisted bridge action');
like($qt, qr/bridge\.GAZE_OVERLAY_JS/, 'the shell advertises the overlay to the page');
like($qt, qr/page_obj\.loadStarted\.connect\(_hide_gaze_overlay\)/, 'a page navigation hides the old ring');
like($qt, qr/view_obj\.destroyed\.connect\(_hide_gaze_overlay\)/, 'and a closed window hides it too');
like($qt, qr/PenStyle\.DashLine/, 'a locked gaze draws a dashed ring');
like($qt, qr/self\._dwell/, 'the ring fills while a dwell click waits');

# The native picture experiment: a top-level GStreamer window, opt-in with
# JAWN_VIDEO_NATIVE=1. It is stacked behind the page for a fullscreen's
# transparent hole and above it for the thumbnail and theatre.
like($qt, qr/if action == "video_native":/, 'video_native has its own bridge branch');
like($qt, qr/def video_native_command\(message, view_obj\):/,
	'one handler owns its show/rect/behind/hide ops');
like($qt, qr/video_native\.available\(\)/, 'the native host is capability-gated');
like($qt, qr/video_native_hosts\["teardowns"\]/, 'each window registers a native teardown');
like($qt, qr/for teardown in list\(video_native_hosts\["teardowns"\]\):/,
	'the native window is destroyed before the profile');
like($qt, qr/window\.JawnDesktop\.videoHost\.native = true/,
	'the page is told the native host is available');
my $native = read_file("$root/desktop/jawnos_desktop/video_native.py");
like($native, qr/def stream_port\(/, 'the native host reads the engine StreamSink port');
like($native, qr/def start_test_pattern\(/, 'the experiment can start its own test pattern');
like($native, qr/stackUnder\(self\.view\)/, 'behind mode stacks the window under the page');
like($native, qr/window\.raise_\(\)/, 'above mode raises it over the page');
like($native, qr/JAWN_VIDEO_NATIVE/, 'the experiment has its own opt-in');

# The decoder policy: hardware H.264 first, the portable software element last.
# Availability is a real GStreamer factory lookup, and the chosen name is both
# printed and returned in the show reply so a night can be diagnosed.
like($native, qr/^H264_DECODERS = \("vah264dec", "vaapih264dec", "qsvh264dec", "nvh264dec", "avdec_h264"\)$/m,
	'the candidates are hardware first and avdec_h264 last');
like($native, qr/Gst\.ElementFactory\.find\(name\)/,
	'a factory lookup decides availability');
like($native, qr/decoder = Gst\.ElementFactory\.make\(decoder_name, "decoder"\)/,
	'the pipeline builds the chosen decoder');
like($native, qr/return pipe, sink, decoder_name/, 'and reports which one it built');
like($native, qr/"decoder": self\.decoder/, 'the show reply names the decoder');
like($native, qr/decoding H\.264 with %s.*file=sys\.stderr/,
	'and stderr carries it for a night log');
my $decoders = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop import video_native as v

def find_in(names):
    return lambda name: name if name in names else None

print("order", ",".join(v.decoder_candidates()))
print("none", v.choose_decoder(find=find_in(())))
print("software", v.choose_decoder(find=find_in(("avdec_h264",))))
print("va", v.choose_decoder(find=find_in(("vah264dec", "avdec_h264"))))
print("nv", v.choose_decoder(find=find_in(("nvh264dec", "avdec_h264"))))
print("mixed", v.choose_decoder(find=find_in(("qsvh264dec", "nvh264dec"))))
print("raises", v.choose_decoder(find=lambda name: (_ for _ in ()).throw(RuntimeError(name)) if name == "vah264dec" else (name if name == "avdec_h264" else None)))
' 2>&1`;
like($decoders, qr/^order vah264dec,vaapih264dec,qsvh264dec,nvh264dec,avdec_h264$/m,
	'the candidate order is the documented hardware-then-software order');
like($decoders, qr/^none None$/m, 'no decoders is reported as None, never guessed');
like($decoders, qr/^software avdec_h264$/m, 'the software decoder is the fallback');
like($decoders, qr/^va vah264dec$/m, 'the first installed hardware decoder wins');
like($decoders, qr/^nv nvh264dec$/m, 'a lower-priority hardware decoder is still chosen');
like($decoders, qr/^mixed qsvh264dec$/m, 'order beats a lower candidate that is also present');
like($decoders, qr/^raises avdec_h264$/m,
	'a factory that raises is treated as absent, not fatal');

# The handle is attached only after Qt has mapped the window: show() queues one
# event-loop turn, the starter waits for exposure, and PLAYING lives there.
my ($show_src) = $native =~ /(\n    def show\(self,.*?\n(?=    def ))/s;
ok(defined $show_src, 'the show body is found');
unlike($show_src, qr/_set_handle|set_state\(/,
	'show never touches the sink handle or starts PLAYING itself');
like($show_src, qr/failure = self\._build\(port\)/, 'show hands the build to one helper');
like($show_src, qr/if self\._shown and self\.pipeline is not None and self\.port == port:/,
	'a repeated show with the same port only restacks');
my ($build_src) = $native =~ /(\n    def _build\(self,.*?\n(?=    def ))/s;
ok(defined $build_src, 'the build body is found');
unlike($build_src, qr/_set_handle|set_state\(/,
	'the build never touches the sink handle or starts PLAYING itself');
like($build_src, qr/self\.window\.show\(\)/, 'it shows the window');
my $window_shown_at = index($build_src, 'self.window.show()');
my $defer_at = index($build_src, 'QTimer.singleShot(0');
ok($window_shown_at >= 0 && $defer_at > $window_shown_at,
	'then queues the deferred attach after the window is shown');
like($native, qr/def _start_when_mapped\(self, generation, attempt=0\):/,
	'one deferred starter owns the handle and PLAYING');
like($native, qr/generation != self\._generation/,
	'a superseded deferred start is abandoned');
like($native, qr/if not self\._exposed\(\) and attempt < self\.EXPOSE_ATTEMPTS:/,
	'the starter waits for the window to be exposed');
like($native, qr/self\.pipeline\.set_state\(_gst_state\("PLAYING"\)\)/,
	'and only there does the pipeline go to PLAYING');

# Teardown: hide stops the pipeline and invalidates a waiting start; close hides
# first and then queues the window for deletion. Leaving behind mode restores
# the page's own background instead of forcing white.
my ($stop_src) = $native =~ /(\n    def stop_pipeline\(self\):.*?\n(?=    def ))/s;
like($stop_src, qr/self\._generation \+= 1/, 'teardown invalidates a waiting start');
like($stop_src, qr/set_state\(_gst_state\("NULL"\)\)/, 'the pipeline goes to NULL');
like($stop_src, qr/self\.pipeline = None/, 'and the host forgets it');
my ($hide_src) = $native =~ /(\n    def hide\(self\):.*?\n(?=    def ))/s;
like($hide_src, qr/self\.stop_pipeline\(\)/, 'hide tears the pipeline down');
like($hide_src, qr/self\.window\.hide\(\)/, 'and hides the window');
like($hide_src, qr/self\._set_page_translucent\(False\)/, 'and puts the page ground back');
my ($close_src) = $native =~ /(\n    def close\(self\):.*?\n(?=    def |\ndef ))/s;
like($close_src, qr/self\.hide\(\)/, 'close hides first');
like($close_src, qr/deleteLater\(\)/, 'then queues the window for deletion');
like($native, qr/self\._page_background_before = page\.backgroundColor\(\)/,
	'behind mode remembers the page background it replaces');
like($native, qr/page\.setBackgroundColor\(self\._page_background_before\)/,
	'leaving behind mode restores that background');
unlike($native, qr/QColor\(255, 255, 255\)/, 'and never forces white back');
like($native, qr/WA_TranslucentBackground,\s+bool\(self\._translucent_before\)/,
	'the widget attribute is restored too');

# Runtime decoder fallback: the factory-availability chain is finite, each
# candidate is tried at most once, and avdec_h264 is the last answer.
like($native, qr/def fallback_chain\(start, find=None\):/,
	'the runtime chain is a pure function');
like($native, qr/self\.fallback_chain = fallback_chain\(decoder\)/,
	'each build records the decoders it can still try');
my ($runtime_src) = $native =~ /(\n    def _runtime_failure\(self, reason\):.*?\n(?=    def ))/s;
ok(defined $runtime_src, 'the fallback body is found');
like($runtime_src, qr/if self\._fallback_busy:/, 'one fallback pass runs at a time');
like($runtime_src, qr/while self\.fallback_chain and current != SOFTWARE_DECODER:/,
	'the loop is bounded by the finite chain and stops at software');
like($runtime_src, qr/next_decoder = self\.fallback_chain\.pop\(0\)/,
	'each candidate is tried at most once');
like($runtime_src, qr/self\._build\(port, next_decoder\)/,
	'the rebuild keeps the captured port, rect and window');
like($runtime_src, qr/now decoding H\.264 with %s/, 'the fallback is logged');
like($runtime_src, qr/no H\.264 decoder could start/, 'exhaustion stops the picture, never loops');
like($native, qr/state == _gst_state_failure\(\)/,
	'a refused PLAYING is a runtime failure');
like($native, qr/def _gst_state_failure\(\):/, 'named once for the state check');
my ($poll_src) = $native =~ /(\n    def _poll_bus\(self\):.*?\n(?=    def ))/s;
like($poll_src, qr/self\._runtime_failure\(str\(error\)\)/,
	'the first bus ERROR starts the fallback');
like($native, qr/self\._runtime_failure\(str\(error\)\)/,
	'a failed start or state change does too');
like($native, qr/"decoder": self\.decoder/, 'the reply always carries the decoder in use');

my $fallback = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop import video_native as v

def find_in(names):
    return lambda name: name if name in names else None

def chain(start, names=v.H264_DECODERS):
    return ",".join(v.fallback_chain(start, find=find_in(names))) or "none"

print("all", chain("vah264dec"))
print("mid", chain("nvh264dec"))
print("software", chain("avdec_h264"))
print("gapped", chain("vah264dec", ("vah264dec", "avdec_h264")))
print("empty", chain("vah264dec", ()))
def raising(name):
    if name == "vaapih264dec":
        raise RuntimeError(name)
    return name if name in ("vah264dec", "qsvh264dec", "avdec_h264") else None
print("raises", ",".join(v.fallback_chain("vah264dec", find=raising)) or "none")
' 2>&1`;
like($fallback, qr/^all vaapih264dec,qsvh264dec,nvh264dec,avdec_h264$/m,
	'every installed hardware decoder comes before the software one');
like($fallback, qr/^mid avdec_h264$/m, 'the last hardware decoder falls straight to software');
like($fallback, qr/^software none$/m, 'software has nothing left to try');
like($fallback, qr/^gapped avdec_h264$/m, 'an uninstalled candidate is skipped');
like($fallback, qr/^empty none$/m, 'no installed candidate ends the chain');
like($fallback, qr/^raises qsvh264dec,avdec_h264$/m,
	'a factory that raises does not break the chain');

# The rebuild loop, without Qt or GStreamer: a fake pipeline and a fake build
# show that a working candidate ends the pass, a dead one is skipped, and an
# exhausted chain (or software already in use) stops instead of looping.
{
	my $tmp = tempdir(CLEANUP => 1);
	my $script = "$tmp/fallback.py";
	write_file($script, <<'PYINNER');
import json
from jawnos_desktop import video_native as v

class Pipe:
    def __init__(self, name):
        self.name = name
    def set_state(self, state):
        self.state = state
        return "OK"

v._gst_state = lambda name: name

def harness(start, chain, working):
    host = v.NativeVideoHost(None)
    host.pipeline = Pipe("start")
    host.decoder = start
    host.port = 7100
    host.fallback_chain = list(chain)
    calls = []
    def build(port, decoder_name=None):
        calls.append((port, decoder_name))
        host.pipeline = None
        host.decoder = ""
        if decoder_name in working:
            host.pipeline = Pipe(decoder_name)
            host.decoder = decoder_name
            return None
        return {"ok": False, "error": "refused"}
    host._build = build
    host._runtime_failure("boom")
    return [calls, host.decoder, host.pipeline is not None]

def busy():
    host = v.NativeVideoHost(None)
    host.pipeline = Pipe("start")
    host.decoder = "vah264dec"
    host.port = 7100
    host.fallback_chain = ["avdec_h264"]
    calls = []
    host._build = lambda port, decoder_name=None: calls.append(decoder_name)
    host._fallback_busy = True
    host._runtime_failure("boom")
    return [calls, host.decoder, host.pipeline is not None]

print("skip", json.dumps(harness("vah264dec", ["vaapih264dec", "qsvh264dec", "avdec_h264"], {"qsvh264dec"})))
print("software", json.dumps(harness("vah264dec", ["vaapih264dec", "avdec_h264"], {"avdec_h264"})))
print("exhausted", json.dumps(harness("vah264dec", ["vaapih264dec", "avdec_h264"], set())))
print("none", json.dumps(harness("vah264dec", [], set())))
print("software-current", json.dumps(harness("avdec_h264", ["avdec_h264"], set())))
print("busy", json.dumps(busy()))
PYINNER
	my $fb = `cd "$root" && PYTHONPATH=desktop python3 "$script" 2>&1`;
	like($fb, qr/^skip \[\[\[7100, "vaapih264dec"\], \[7100, "qsvh264dec"\]\], "qsvh264dec", true\]$/m,
		'a working candidate ends the pass at the first success');
	like($fb, qr/^software \[\[\[7100, "vaapih264dec"\], \[7100, "avdec_h264"\]\], "avdec_h264", true\]$/m,
		'the final candidate is the software fallback');
	like($fb, qr/^exhausted \[\[\[7100, "vaapih264dec"\], \[7100, "avdec_h264"\]\], "", false\]$/m,
		'an exhausted chain stops after one try per candidate');
	like($fb, qr/^none \[\[\], "", false\]$/m,
		'no candidate stops the picture without a rebuild');
	like($fb, qr/^software-current \[\[\], "", false\]$/m,
		'software already in use is never retried');
	like($fb, qr/^busy \[\[\], "vah264dec", true\]$/m,
		'a fallback already in progress is not re-entered');
}

# The shell-side lifecycle contract: show() answers with the starter's real
# result, a missing port is refused instead of starting a test pattern, the
# sink's handle return is checked, and an exhausted fallback chain tells the
# page. The fakes stand in for Qt and GStreamer so this runs headless.
{
	my $tmp = tempdir(CLEANUP => 1);
	my $script = "$tmp/lifecycle.py";
	write_file($script, <<'PYINNER');
import json
from jawnos_desktop import video_native as v

class FakeWindow:
    def __init__(self):
        self.visible = False
        self.hidden = False
    def show(self):
        self.visible = True
        self.hidden = False
    def hide(self):
        self.visible = False
        self.hidden = True
    def raise_(self):
        pass
    def stackUnder(self, other):
        pass
    def setGeometry(self, *args):
        pass
    def isVisible(self):
        return self.visible
    def windowHandle(self):
        return None

class FakePage:
    def __init__(self):
        self.scripts = []
    def runJavaScript(self, script):
        self.scripts.append(script)

class FakeView:
    def __init__(self):
        self.pg = FakePage()
    def page(self):
        return self.pg
    def testAttribute(self, attr):
        return False
    def setAttribute(self, attr, on):
        pass

def make_host():
    host = v.NativeVideoHost(None)
    host.view = FakeView()
    host.window = FakeWindow()
    host._ensure_window = lambda: None
    host.events = []
    host._set_page_translucent = lambda on: host.events.append(["translucent", on])
    return host

def show_harness(ok):
    host = make_host()
    def build(port):
        host.events.append(["build", port])
        host.pipeline = object()
        host.port = port
        host.decoder = "avdec_h264"
        return None
    host._build = build
    def await_start(*_args):
        host.events.append(["await", None])
        if ok:
            host.playing = True
            host._start_result = {"ok": True}
        else:
            host._start_result = {"ok": False, "error": "the sink rejected the window"}
        return host._start_result
    host._await_start = await_start
    result = host.show(7100, (0, 0, 100, 50), False)
    return {"result": result, "events": host.events,
            "hidden": host.window.hidden, "playing": host.playing}

print("show-success", json.dumps(show_harness(True), sort_keys=True))
print("show-failure", json.dumps(show_harness(False), sort_keys=True))

calls = []
v.start_test_pattern = lambda: calls.append("started") or {"ok": True, "port": 7101}
host = make_host()
print("missing-port", json.dumps(host.show(0, (0, 0, 10, 10), False), sort_keys=True),
      json.dumps(calls))
host = make_host()
print("bad-port", json.dumps(host.show("nope", (0, 0, 10, 10), False), sort_keys=True),
      json.dumps(calls))
host = make_host()
host._build = lambda port: calls.append(["build", port]) or None
host._await_start = lambda *_args: {"ok": True}
host.show(0, (0, 0, 10, 10), False, start_test=True)
print("test-start", json.dumps(calls))

class HandleWindow:
    def winId(self):
        return 4242

class HandleSink:
    def __init__(self):
        self.handle = None
    def set_window_handle(self, handle):
        self.handle = handle
        return True

class Overlay:
    def __init__(self, accepted):
        self.accepted = accepted
        self.seen = []
    def set_window_handle(self, sink, handle):
        self.seen.append(handle)
        return self.accepted

host = v.NativeVideoHost(None)
host.window = HandleWindow()
host.sink = HandleSink()
overlay = Overlay(True)
host._set_handle(overlay=overlay)
print("handle-ok", json.dumps(overlay.seen))
overlay = Overlay(None)
host._set_handle(overlay=overlay)
print("handle-none", json.dumps(overlay.seen))
overlay = Overlay(False)
try:
    host._set_handle(overlay=overlay)
    print("handle-fail", "no exception")
except RuntimeError as error:
    print("handle-fail", "rejected" in str(error))

class RaisingOverlay:
    def set_window_handle(self, sink, handle):
        raise AttributeError("only on the instance")

host = v.NativeVideoHost(None)
host.window = HandleWindow()
host.sink = HandleSink()
host._set_handle(overlay=RaisingOverlay())
print("handle-instance", host.sink.handle)

class Message:
    type = "ERR"
    def parse_error(self):
        return ("bus exploded", None)

class Bus:
    def __init__(self):
        self.messages = [Message()]
    def pop_filtered(self, flags):
        return self.messages.pop(0) if self.messages else None

class Pipe:
    def __init__(self):
        self.bus = Bus()
        self.state = None
    def get_bus(self):
        return self.bus
    def set_state(self, state):
        self.state = state
        return "OK"

v._gst_state = lambda name: name
v._gst_message_errors = lambda: "ERR"
v._gst_message_error = lambda: "ERR"

def bus_harness(chain):
    host = make_host()
    host.pipeline = Pipe()
    host.port = 7100
    host.decoder = "vah264dec"
    host.fallback_chain = list(chain)
    host._shown = True
    if chain:
        def build(port, decoder_name=None):
            host.pipeline = Pipe()
            host.decoder = decoder_name or ""
            host.port = port
            return None
        host._build = build
    host._poll_bus()
    return {"result": host._start_result, "hidden": host.window.hidden,
            "pipeline": host.pipeline is not None,
            "scripts": host.view.pg.scripts}

print("bus-failure", json.dumps(bus_harness([]), sort_keys=True))
print("bus-fallback", json.dumps(bus_harness(["avdec_h264"]), sort_keys=True))
PYINNER
	my $lifecycle = `cd "$root" && PYTHONPATH=desktop python3 "$script" 2>&1`;
	like($lifecycle, qr/^show-success .*"events": \[\["translucent", false\], \["build", 7100\], \["await", null\]\].*"hidden": false.*"playing": true.*"result": \{[^}]*"ok": true[^}]*\}/m,
		'show replies ok only after the deferred starter reports PLAYING');
	like($lifecycle, qr/^show-failure .*"hidden": true.*"playing": false.*"result": \{"error": "the sink rejected the window", "ok": false\}/m,
		'a failed start hides the window and replies the real failure');
	like($lifecycle, qr/^missing-port \{"error": "missing port", "ok": false\} \[\]$/m,
		'a show with no port is refused and starts no test pattern');
	like($lifecycle, qr/^bad-port \{"error": "bad port", "ok": false\} \[\]$/m,
		'and a non-numeric port is refused without a pattern');
	like($lifecycle, qr/^test-start \["started", \["build", 7101\]\]$/m,
		'test:true is the only path that may start the pattern');
	like($lifecycle, qr/^handle-ok \[4242\]$/m,
		'_set_handle passes the X window and accepts a true return');
	like($lifecycle, qr/^handle-none \[4242\]$/m,
		'a None return is the PyGObject void binding, not a refusal');
	like($lifecycle, qr/^handle-fail True$/m,
		'_set_handle fails when the sink explicitly rejects the handle');
	like($lifecycle, qr/^handle-instance 4242$/m,
		'the instance-method fallback is still checked');
	like($lifecycle, qr/^bus-failure .*"hidden": true.*"pipeline": false.*"scripts": \["window\.musicNativeVideoFailed && window\.musicNativeVideoFailed\(\{\\"ok\\": false, \\"error\\": \\"bus exploded\\", \\"id\\": \d+\}\)"\]/m,
		'an exhausted bus failure stops, hides and notifies the page with its show id');
	like($lifecycle, qr/^bus-fallback .*"hidden": false.*"pipeline": true.*"scripts": \[\]/m,
		'a live fallback decoder does not emit the page failure');
}

# Leaving behind mode restores an opaque known ground even when the page's
# background could not be read; never leave the page transparent.
{
	my $trans = `cd "$root" && QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop python3 -c '
from jawnos_desktop import video_native as v
from PySide6.QtGui import QColor
class Page:
    def __init__(self, fail):
        self.fail = fail
        self.bg = []
    def backgroundColor(self):
        if self.fail:
            raise RuntimeError("unreadable")
        return QColor(10, 20, 30, 255)
    def setBackgroundColor(self, color):
        self.bg.append((color.red(), color.green(), color.blue(), color.alpha()))
class View:
    def __init__(self, page):
        self.p = page
        self.attrs = {}
    def page(self):
        return self.p
    def testAttribute(self, attr):
        return self.attrs.get(attr, False)
    def setAttribute(self, attr, on):
        self.attrs[attr] = on
for fail in (False, True):
    page = Page(fail)
    host = v.NativeVideoHost(None)
    host.view = View(page)
    host._set_page_translucent(True)
    host._set_page_translucent(False)
    print("translucent", fail, host.page_translucent, page.bg[-1])
' 2>&1`;
	SKIP: {
		skip 'PySide6 is not installed here', 2
			if $trans =~ /No module named .PySide6|ModuleNotFoundError/;
		like($trans, qr/^translucent False False \(10, 20, 30, 255\)$/m,
			'leaving behind mode restores the remembered page ground');
		like($trans, qr/^translucent True False \(0, 0, 0, 255\)$/m,
			'an unreadable background restores opaque black, never transparent');
	}
}

# A zoomed WebEngine lays the page out in CSS pixels while the window is in
# DIP; the rect must carry the view zoom, and nonsense zoom is refused.
my $zoom = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop import bridge as b
r = {"x": 4, "y": 6, "width": 80, "height": 40}
print("zoom-1", b.video_embed_rect(r, 1, (1000, 1000), 1))
print("zoom-2", b.video_embed_rect(r, 1, (1000, 1000), 2))
print("zoom-clip", b.video_embed_rect(r, 1, (100, 100), 2))
print("zoom-bad", b.video_embed_rect(r, 1, None, 0))
print("zoom-nan", b.video_embed_rect(r, 1, None, "nan"))
' 2>&1`;
like($zoom, qr/^zoom-1 \(4, 6, 80, 40\)$/m, 'zoom 1 leaves the rect unchanged');
like($zoom, qr/^zoom-2 \(8, 12, 160, 80\)$/m, 'a 2x view scales offset and size');
like($zoom, qr/^zoom-clip \(8, 12, 92, 80\)$/m, 'the scaled rect is clipped to the view bounds');
like($zoom, qr/^zoom-bad None$/m, 'a zero zoom is refused');
like($zoom, qr/^zoom-nan None$/m, 'a nonsense zoom is refused');
like($qt, qr/def view_zoom_factor\(view_obj\):/, 'the shell reads the view zoom once');
like($qt, qr/view_zoom_factor\(view_obj\)\)/, 'and both video paths pass it to the validator');
like($bridge, qr/def video_embed_rect\(rect, dpr=1\.0, bounds=None, zoom=1\.0\):/,
	'the bridge validator gains the zoom factor as a named default');

# set_state(PLAYING) can return ASYNC; that is not a picture. Only get_state
# reporting PLAYING makes the start a success.
{
	my $tmp = tempdir(CLEANUP => 1);
	my $script = "$tmp/playing.py";
	write_file($script, <<'PYINNER');
import json
import time
from jawnos_desktop import video_native as v

v._gst_state = lambda name: name
v._gst_state_failure = lambda: "FAILURE"

class Pipe:
    def __init__(self, set_ret, get_ret):
        self.set_ret = set_ret
        self.get_ret = get_ret
        self.set_calls = []
    def set_state(self, state):
        self.set_calls.append(state)
        return self.set_ret
    def get_state(self, timeout):
        return self.get_ret

class Window:
    def winId(self):
        return 77
    def isVisible(self):
        return True
    def windowHandle(self):
        return None

def make_host(set_ret, get_ret):
    host = v.NativeVideoHost(None)
    host.window = Window()
    host.pipeline = Pipe(set_ret, get_ret)
    host.port = 7100
    host.decoder = "avdec_h264"
    host.fallback_chain = []
    host._generation = 5
    host._show_seq = 3
    host._start_show_id = 3
    host._show_deadline = time.monotonic() + 2
    host._set_handle = lambda: None
    host._start_timer = lambda: None
    host._stack = lambda: None
    host.failed = []
    host._runtime_failure = lambda reason: host.failed.append(reason)
    return host

host = make_host("ASYNC", ("ASYNC", "PAUSED", "PLAYING"))
host._start_when_mapped(5)
print("async", json.dumps({"failed": host.failed, "playing": host.playing,
                           "ok": (host._start_result or {}).get("ok")},
                          sort_keys=True))

host = make_host("ASYNC", ("SUCCESS", "PLAYING", "VOID_PENDING"))
host._start_when_mapped(5)
print("playing", json.dumps({"failed": host.failed, "playing": host.playing,
                             "ok": (host._start_result or {}).get("ok")},
                            sort_keys=True))

host = make_host("FAILURE", ("FAILURE", "PAUSED", "PLAYING"))
host._start_when_mapped(5)
print("refused", json.dumps({"failed": host.failed, "playing": host.playing},
                            sort_keys=True))

host = make_host("ASYNC", ("SUCCESS", "PLAYING", "VOID_PENDING"))
print("states", host._playing_state(), end=" ")
host.pipeline.get_ret = ("ASYNC", "PAUSED", "PLAYING")
print(host._playing_state(), end=" ")
host.pipeline.get_ret = ("FAILURE", "PAUSED", "PLAYING")
print(host._playing_state())
PYINNER
	my $playing = `cd "$root" && PYTHONPATH=desktop python3 "$script" 2>&1`;
	like($playing, qr/^async \{"failed": \["the pipeline did not reach PLAYING"\], "ok": null, "playing": false\}$/m,
		'an ASYNC PLAYING that never resolves is not a successful start');
	like($playing, qr/^playing \{"failed": \[\], "ok": true, "playing": true\}$/m,
		'only get_state PLAYING proves the picture is live');
	like($playing, qr/^refused \{"failed": \["the pipeline refused PLAYING"\], "playing": false\}$/m,
		'a FAILURE state is a start failure');
	like($playing, qr/^states playing pending failed$/m,
		'the state probe separates playing, pending and failed');
}

# A hide/news show during the nested wait supersedes the old starter: it must
# not hide the new window, restore translucency, or call the page failure hook.
{
	my $tmp = tempdir(CLEANUP => 1);
	my $script = "$tmp/superseded.py";
	write_file($script, <<'PYINNER');
import json
from PySide6.QtCore import QTimer
from PySide6.QtWidgets import QApplication
from jawnos_desktop import video_native as v

app = QApplication.instance() or QApplication([])

class Window:
    def __init__(self):
        self.hidden = False
    def show(self):
        self.hidden = False
    def hide(self):
        self.hidden = True
    def raise_(self):
        pass
    def stackUnder(self, other):
        pass
    def setGeometry(self, *args):
        pass

class Page:
    def __init__(self):
        self.scripts = []
    def runJavaScript(self, script):
        self.scripts.append(script)

class View:
    def __init__(self):
        self.pg = Page()
    def page(self):
        return self.pg

host = v.NativeVideoHost(View())
host.window = Window()
host._ensure_window = lambda: None
calls = []
host._set_page_translucent = lambda on: calls.append(bool(on))

def build(port):
    host.pipeline = object()
    host.port = port
    host.decoder = "avdec_h264"
    host._start_show_id = host._show_seq
    QTimer.singleShot(0, host.hide)
    return None

host._build = build
result = host.show(7100, (0, 0, 100, 50), True)
print("superseded", json.dumps(result, sort_keys=True),
      json.dumps(host.view.pg.scripts), json.dumps(calls))

stale = v.NativeVideoHost(View())
stale.window = Window()
stale._show_seq = 5
stale._start_show_id = 4
stale_result = stale._fail_page("late failure")
print("stale", json.dumps(stale_result, sort_keys=True),
      json.dumps(stale.view.pg.scripts), stale.window.hidden)

newer = v.NativeVideoHost(View())
newer.window = Window()
newer._show_seq = 2
newer._start_show_id = 1
newer_result = newer._await_start(1)
print("new-show", json.dumps(newer_result, sort_keys=True),
      json.dumps(newer.view.pg.scripts), newer.window.hidden)
PYINNER
	my $superseded = `cd "$root" && QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop python3 "$script" 2>&1`;
	SKIP: {
		skip 'PySide6 is not installed here', 3
			if $superseded =~ /No module named .PySide6|ModuleNotFoundError/;
		like($superseded, qr/^superseded \{[^}]*"superseded": true[^}]*\} \[\] \[true, false\]$/m,
			'a hide during the nested wait returns quietly and restores the ground');
		like($superseded, qr/^stale \{[^}]*"superseded": true[^}]*\} \[\] False$/m,
			'a failure from a superseded show never reaches the page');
		like($superseded, qr/^new-show \{[^}]*"superseded": true[^}]*\} \[\] False$/m,
			'a newer show makes the older waiter quiet without a callback');
	}
}

# Behind is stacking, not a licence to make the page transparent with no
# picture behind it.
{
	my $behind = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop import video_native as v
class Window:
    def raise_(self):
        pass
    def stackUnder(self, other):
        pass
host = v.NativeVideoHost(None)
host.window = Window()
calls = []
def translucent(on):
    calls.append(bool(on))
    host.page_translucent = bool(on)
host._set_page_translucent = translucent
print("behind-no-show", host.set_behind(True), calls)
host.pipeline = object()
host.port = 0
host._shown = True
print("behind-no-port", host.set_behind(True), calls)
host.port = 7100
print("behind-live", host.set_behind(True), calls)
print("behind-off", host.set_behind(False), calls)
' 2>&1`;
	like($behind, qr/^behind-no-show False \[False\]$/m,
		'behind without a show is refused, leaving the page opaque');
	like($behind, qr/^behind-no-port False \[False, False\]$/m,
		'and a shown host with no port is not a live picture either');
	like($behind, qr/^behind-live True \[False, False, True\]$/m,
		'a live port-bearing show may reveal the page ground');
	like($behind, qr/^behind-off True \[False, False, True, False\]$/m,
		'and leaving behind restores it');
	like($qt, qr/if not host\.set_behind\(bool\(message\.get\("behind"\)\)\):/,
		'the bridge rejects the refused behind');
	like($qt, qr/return \{"ok": False, "error": "not showing"\}/,
		'with the ordinary not-showing error');
}

# The native flag is local-only: a peer/remote Manager window gets the normal
# page host but not the native capability flag.
my $localmgr = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop.qt_shell import local_manager_url as l
print("loop", l("https://127.0.0.1:3000/manager", "dev.local"))
print("localhost", l("https://localhost/manager", "dev.local"))
print("local-host", l("https://dev.local/manager", "dev.local"))
print("peer", l("https://peer.example/manager", "dev.local"))
print("schemeless", l("/manager", "dev.local"))
print("empty", l("", "dev.local"))
' 2>&1`;
like($localmgr, qr/^loop True$/m, 'a loopback Manager is local');
like($localmgr, qr/^localhost True$/m, 'localhost is local');
like($localmgr, qr/^local-host True$/m, 'the main view\'s own Manager host is local');
like($localmgr, qr/^peer False$/m, 'a peer machine is not local');
like($localmgr, qr/^schemeless False$/m, 'a bare path is not a Manager origin');
like($localmgr, qr/^empty False$/m, 'an empty override is not local');
like($qt, qr/def local_manager_url\(url, local_host=""\):/,
	'one pure rule decides the local Manager');
like($qt, qr/if video_native\.available\(\) and native_local:/,
	'the native flag is injected only for a local Manager');
like($qt, qr/native_local=bool\(manager\) and local_manager_url\(manager_override, host\)/,
	'a Manager window derives locality from its override and the main host');
like($qt, qr/native_local=bool\(manager\), host_backdrop=host_backdrop,\s*\n\s*host_native_coordinator=host_native_coordinator\)/,
	'the main view is the primary Manager only');
like($qt, qr/def black_page/, 'the empty engine is painted before the page loads');
like($qt, qr/def transparent_page/, 'and the main view can be transparent over a host backdrop');
like($qt, qr/native_coordinator\.evaluate\(/, 'the Qt shell gates the native coordinator handoff on the launch gate');
like($qt, qr/native_coordinator\.HOST_MARKER_JS/, 'the native coordinator handoff injects its page marker');
like($qt, qr/host_backdrop=False, host_native_coordinator=False\):/, 'install_bridge takes the native coordinator flag');
like($qt, qr/host_native_coordinator=host_native_coordinator\)/, 'the main view passes the native coordinator handoff flag');
like($qt, qr/bridge\.HOST_BACKDROP_JS/, 'host_backdrop marks the page for the compositor backdrop');
like($qt, qr/host_backdrop = \(not args\.probe\) and bool\(compositor_ipc\.available\(\)\)/,
	'the JawnOS compositor takes the main backdrop');
like($qt, qr/page_obj\.destroyed\.connect\(_drop_video_native\)/,
	'a dead page drops its own native teardown closure');
like($qt, qr/video_native_hosts\["teardowns"\]\.remove\(_forget_video_native\)/,
	'instead of holding every window until shell exit');
like($qt, qr/def _drop_video_native\(\*_args\):/,
	'and the drop closes the host first');

# The native picture's bridge is a local-only capability: the page must be the
# local primary Manager's exact origin (scheme + host + port), not merely any
# loopback page, and a peer/remote window (native_local false) is always out.
my $nativegate = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop.qt_shell import url_origin as o, native_origin_allowed as a
print("origin", o("https://127.0.0.1:3000/manager?x=1#f"))
print("origin-default", o("https://127.0.0.1/manager"))
print("origin-v6", o("https://[::1]:3000/manager"))
print("origin-userinfo", o("https://u:p\@127.0.0.1:3000/x"))
print("origin-bad", repr(o("javascript:alert(1)")), repr(o("")), repr(o("https://127.0.0.1:notaport/x")))
print("same", a("https://127.0.0.1:3000/manager", "https://127.0.0.1:3000", True))
print("scheme", a("http://127.0.0.1:3000/manager", "https://127.0.0.1:3000", True))
print("port", a("https://127.0.0.1:3001/manager", "https://127.0.0.1:3000", True))
print("loop-other", a("https://localhost:3000/manager", "https://127.0.0.1:3000", True))
print("peer", a("https://peer.example/manager", "https://peer.example", False))
print("public", a("https://example.com/", "https://127.0.0.1:3000", True))
print("noexpect", a("https://127.0.0.1:3000/manager", "", True))
print("default-port", a("https://127.0.0.1/manager", "https://127.0.0.1:443", True))
' 2>&1`;
like($nativegate, qr/^origin https:\/\/127\.0\.0\.1:3000$/m,
	'an origin is scheme, host and port, without path or query');
like($nativegate, qr/^origin-default https:\/\/127\.0\.0\.1:443$/m,
	'an omitted port is the scheme default');
like($nativegate, qr/^origin-v6 https:\/\/\[::1\]:3000$/m,
	'an IPv6 host keeps its brackets');
like($nativegate, qr/^origin-userinfo https:\/\/127\.0\.0\.1:3000$/m,
	'user info never joins the origin');
like($nativegate, qr/^origin-bad '' '' ''$/m,
	'a non-http scheme, an empty URL and a bad port are no origin');
like($nativegate, qr/^same True$/m,
	'the exact Manager origin is accepted');
like($nativegate, qr/^scheme False$/m, 'a different scheme is refused');
like($nativegate, qr/^port False$/m, 'a different port is refused');
like($nativegate, qr/^loop-other False$/m,
	'another loopback spelling of the Manager is refused');
like($nativegate, qr/^peer False$/m,
	'a peer/remote window is refused even on its own origin');
like($nativegate, qr/^public False$/m, 'a public page is refused');
like($nativegate, qr/^noexpect False$/m, 'a window with no Manager origin is refused');
like($nativegate, qr/^default-port True$/m,
	'https without :443 and https with :443 are one origin');

like($qt, qr/def url_origin\(url\):/, 'one pure rule names an origin');
like($qt, qr/def native_origin_allowed\(page_url, expected_origin, native_local\):/,
	'and one rule decides the native request');
like($qt, qr/def install_bridge\([^)]*native_origin=""/s,
	'install_bridge takes the window\'s expected origin');
like($qt, qr/view_obj\._jawn_native_origin = str\(native_origin or ""\)/,
	'the expected origin is kept on the view');
like($qt, qr/view_obj\._jawn_native_local = bool\(native_local\)/,
	'and so is the locality flag');
like($qt, qr/native_origin=url_origin\(manager_base\)/,
	'a Manager window carries the primary Manager origin');
like($qt, qr/native_origin=url_origin\(manager\) if manager else ""/,
	'the main view carries the primary Manager origin');
like($qt, qr/if not native_origin_allowed\(page_url, native_origin, native_local\):/,
	'the handler gates video_native on the exact origin and locality');
like($qt, qr/\{"ok": False, "error": "not authorized"\}/,
	'and answers a refused caller clearly');
my $gate_at = index($qt, 'if not native_origin_allowed(page_url, native_origin, native_local):');
my $command_at = index($qt, 'reply = video_native_command(message, view_obj)');
my $native_at = index($qt, 'if action == "video_native":');
my $media_at = index($qt, 'if action == "media_state":');
ok($native_at >= 0 && $gate_at > $native_at && $command_at > $gate_at,
	'the gate is reached before video_native_command');
ok($gate_at < $media_at,
	'and only inside the video_native branch');
like($qt, qr/if host not in allowed:/,
	'every other action keeps the existing host allowlist');

# The native run's capability: the shell reads the route's record, uses its
# port, and refuses a missing/malformed/expired/symlinked/wrong request before
# a host exists. The pure helpers run without Qt; the command's ordering is
# pinned at the source level below.
{
	my $tmp = tempdir(CLEANUP => 1);
	my $script = "$tmp/native-record.py";
	write_file($script, <<'PYINNER');
import json
import os
import time
import tempfile
from jawnos_desktop import video_native as v

PORT = 47001
STREAM = "stream-one"
TOK = "a" * 64
TOK2 = "b" * 64
TOK_EXP = "c" * 64
TOK_BAD = "d" * 64
TOK_SHAPE = "e" * 64
TOK_SYM = "f" * 64
TOK_MISSING = "z" * 64
home = tempfile.mkdtemp()
directory = v.native_record_dir(home)
os.makedirs(directory, mode=0o700)
os.chmod(directory, 0o700)

def write(tok, **over):
    record = {"v": 1, "port": PORT, "stream": STREAM,
              "exp": time.time() + 120, "route": v.NATIVE_RECORD_ROUTE}
    record.update(over)
    path = v.native_record_path(tok, home)
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(record, handle)
    os.chmod(path, 0o600)
    return path

valid_path = write(TOK)
write(TOK2)
write(TOK_EXP, exp=time.time() - 10)
with open(v.native_record_path(TOK_BAD, home), "w", encoding="utf-8") as handle:
    handle.write("{")
write(TOK_SHAPE, port=0)
os.symlink(valid_path, v.native_record_path(TOK_SYM, home))

def auth(message, state=None, env=None):
    if env is None:
        env = {}
    return v.authorize_native_request(message, state if state is not None else {},
                                      home=home, env=env)

def show(token=TOK, port=PORT, stream=STREAM):
    return {"op": "show", "token": token, "port": port, "stream": stream,
            "rect": {"x": 0, "y": 0, "width": 10, "height": 10}}

record = v.read_native_record(TOK, home=home)
print("record", bool(record), record["port"], record["stream"], record["token"] == TOK)

request, error = auth(show())
print("valid", error is None, request["port"], request["stream"], request["rebuild"])
for label, message in (
    ("wrong-token", show(token=TOK_MISSING)),
    ("wrong-port", show(port=47002)),
    ("wrong-stream", show(stream="other")),
    ("missing-token", {"op": "show", "port": PORT, "stream": STREAM}),
    ("traversal", show(token="../../etc/passwd")),
    ("expired", show(token=TOK_EXP)),
    ("malformed", show(token=TOK_BAD)),
    ("bad-shape", show(token=TOK_SHAPE)),
    ("symlink", show(token=TOK_SYM)),
):
    request, error = auth(message)
    print(label, request is None, (error or {}).get("error"))

link_home = os.path.join(home + "-link")
os.makedirs(os.path.join(link_home, ".president"))
os.symlink(directory, os.path.join(link_home, ".president", "music_native"))
print("symlink-dir", v.read_native_record(TOK, home=link_home) is None)

state = {"native_token": TOK, "native_port": PORT, "native_stream": STREAM}
for op in ("rect", "behind", "hide", "caption"):
    request, error = auth({"op": op, "token": TOK}, state)
    print("pin-" + op, error is None)
request, error = auth({"op": "rect", "token": TOK2}, state)
print("pin-wrong-token", request is None, (error or {}).get("error"))
request, error = auth({"op": "rect", "token": TOK, "port": 47002}, state)
print("pin-wrong-port", request is None, (error or {}).get("error"))
request, error = auth({"op": "caption", "token": TOK2}, state)
print("caption-wrong-token", request is None, (error or {}).get("error"))
request, error = auth({"op": "caption"}, state)
print("caption-missing-token", request is None, (error or {}).get("error"))
request, error = auth({"op": "caption", "token": TOK, "test": True},
                      {"native_test": True},
                      env={"JAWNOS_VIDEO_NATIVE_TEST": "1"})
print("caption-test", request is None, (error or {}).get("error"))

request, error = auth({"op": "show", "test": True}, env={})
print("test-off", request is None, (error or {}).get("error"))
request, error = auth({"op": "show", "test": True},
                      env={"JAWNOS_VIDEO_NATIVE_TEST": "1"})
print("test-on", error is None, request["test"], request["port"])
request, error = auth({"op": "hide", "test": True},
                      env={"JAWNOS_VIDEO_NATIVE_TEST": "1"}, state={"native_test": True})
print("test-hide", error is None)
PYINNER
	my $records = `cd "$root" && PYTHONPATH=desktop python3 "$script" 2>&1`;
	like($records, qr/^record True 47001 stream-one True$/m,
		'a valid record is read and names its port, stream and token');
	like($records, qr/^valid True 47001 stream-one False$/m,
		'a matching show is accepted against the record\'s port and stream');
	like($records, qr/^wrong-token True not authorized$/m,
		'a wrong token is refused');
	like($records, qr/^wrong-port True not authorized$/m,
		'a wrong request port is refused');
	like($records, qr/^wrong-stream True not authorized$/m,
		'a wrong request stream is refused');
	like($records, qr/^missing-token True not authorized$/m,
		'a missing token is refused');
	like($records, qr/^traversal True not authorized$/m,
		'a path traversal token is refused');
	like($records, qr/^expired True not authorized$/m,
		'an expired record is refused');
	like($records, qr/^malformed True not authorized$/m,
		'malformed JSON is refused');
	like($records, qr/^bad-shape True not authorized$/m,
		'a malformed port/shape is refused');
	like($records, qr/^symlink True not authorized$/m,
		'a symlinked record file is refused');
	like($records, qr/^symlink-dir True$/m,
		'a symlinked record directory is refused');
	like($records, qr/^pin-rect True$/m, 'rect accepts the pinned token');
	like($records, qr/^pin-behind True$/m, 'behind accepts the pinned token');
	like($records, qr/^pin-hide True$/m, 'hide accepts the pinned token');
	like($records, qr/^pin-caption True$/m,
		'caption accepts the pinned token for the live host');
	like($records, qr/^caption-wrong-token True not authorized$/m,
		'caption refuses another run\'s token');
	like($records, qr/^caption-missing-token True not authorized$/m,
		'caption refuses a missing token');
	like($records, qr/^caption-test True not authorized$/m,
		'a tokenless test pattern cannot carry captions');
	like($records, qr/^pin-wrong-token True not authorized$/m,
		'rect refuses a different valid run token');
	like($records, qr/^pin-wrong-port True not authorized$/m,
		'rect refuses a mismatched port');
	like($records, qr/^test-off True not authorized$/m,
		'test:true is refused without the debug switch');
	like($records, qr/^test-on True True 0$/m,
		'the debug switch allows a tokenless test pattern');
	like($records, qr/^test-hide True$/m,
		'a test host may still be hidden');
}

like($native, qr/def read_native_record\(/, 'the shell has one record reader');
like($native, qr/NATIVE_TOKEN_RE = re\.compile\(r"\\A\[A-Za-z0-9_-\]\{32,64\}\\Z"\)/,
	'the token syntax is the route\'s alphabet and length');
like($native, qr/os\.path\.basename\(token\)/, 'path traversal is checked explicitly');
like($native, qr/os\.O_NOFOLLOW|getattr\(os, "O_NOFOLLOW"/,
	'the record is opened without following a symlink');
like($native, qr/if record\.get\("route"\) != NATIVE_RECORD_ROUTE:/,
	'the record must name the Music route');
like($native, qr/float\(exp\) < when/, 'expiry is enforced');
like($native, qr/def authorize_native_request\(/, 'one pure decision gates every op');
like($native, qr/JAWNOS_VIDEO_NATIVE_TEST/, 'test:true has a separate debug switch');
like($qt, qr/request, refusal = video_native\.authorize_native_request\(message, state\)/,
	'the bridge asks the pure gate before touching a host');
like($qt, qr/host\.show\(request\["port"\], rect/,
	'the shell dials the record\'s port, not the page\'s');
like($qt, qr/if request\["rebuild"\]:\s*\n\s*host\.hide\(\)/,
	'a new token/stream rebuilds the host even on the same port');
like($qt, qr/video_native\.pin_native_state\(state, request\["record"\]\)/,
	'a successful show pins the run capability');
my $auth_at = index($qt, 'video_native.authorize_native_request(message, state)');
my $host_at = index($qt, 'host = state.get("host")');
my $show_at = index($qt, 'host.show(request["port"], rect');
ok($auth_at >= 0 && $host_at > $auth_at && $show_at > $auth_at,
	'authorization happens before any host is obtained or shown');
like($native, qr/def set_paused\(self, paused: bool\)/,
	'the host can hold its last frame by pausing the pipeline in place');
like($native, qr/_gst_state\("PAUSED" if paused else "PLAYING"\)/,
	'pause goes to PAUSED and resume back to PLAYING, window stays mapped');
like($native, qr/"pause", "resume"/, 'the pure gate admits the hold ops');
like($qt, qr/if op in \("pause", "resume"\):[\s\S]*?host\.set_paused\(op == "pause"\)/,
	'the shell dispatches pause/resume to the hold');

# The caption overlay: its own transparent top-level window, above the page and
# the picture, click-through, wrapped and outlined. Empty text hides it, and a
# hide/stop/close drops it with the run.
{
	my $tmp = tempdir(CLEANUP => 1);
	my $script = "$tmp/caption.py";
	write_file($script, <<'PYINNER');
import json
from PySide6.QtCore import Qt
from PySide6.QtWidgets import QApplication
from jawnos_desktop import video_native as v

app = QApplication.instance() or QApplication([])
RECT = (120, 700, 800, 120)

def live_host():
    host = v.NativeVideoHost(None)
    host._shown = True
    host.pipeline = object()
    host.port = 7100
    return host

host = live_host()
result = host.set_caption("first line\nsecond line", RECT, 28)
window = host.caption
flags = window.windowFlags()
print("caption", json.dumps({
    "ok": result.get("ok"),
    "text": window.caption_text,
    "font": window.caption_font_px,
    "geom": [window.x(), window.y(), window.width(), window.height()],
    "frameless": bool(flags & Qt.WindowType.FramelessWindowHint),
    "top": bool(flags & Qt.WindowType.WindowStaysOnTopHint),
    "nofocus": bool(flags & Qt.WindowType.WindowDoesNotAcceptFocus),
    "input": bool(flags & Qt.WindowType.WindowTransparentForInput),
    "mouse": window.testAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents),
    "translucent": window.testAttribute(Qt.WidgetAttribute.WA_TranslucentBackground),
    "nosystem": window.testAttribute(Qt.WidgetAttribute.WA_NoSystemBackground),
    "nofocuspolicy": window.focusPolicy() == Qt.FocusPolicy.NoFocus,
    "visible": window.isVisible(),
}, sort_keys=True))

print("empty", json.dumps(host.set_caption("", RECT, 28), sort_keys=True),
      window.isVisible())
host.set_caption("again", RECT, 28)
host.hide()
print("hide", window.isVisible(), host.pipeline is None)

host = live_host()
host.set_caption("stop", RECT, 28)
window = host.caption
host.stop_pipeline()
print("stop", window.isVisible(), host.pipeline is None)

host = live_host()
host.set_caption("close", RECT, 28)
window = host.caption
host.close()
print("close", host.caption is None, window.isVisible())

dead = v.NativeVideoHost(None)
print("dead", json.dumps(dead.set_caption("x", RECT, 28), sort_keys=True))

print("text", json.dumps(v.caption_text("line\nline")),
      repr(v.caption_text("   ")), v.caption_text(None))
print("font", v.caption_font_px(28, 120), v.caption_font_px(0, 720),
      v.caption_font_px(500, 720))
PYINNER
	my $caption = `cd "$root" && QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop python3 "$script" 2>&1`;
	SKIP: {
		skip 'PySide6 is not installed here', 12
			if $caption =~ /No module named .PySide6|ModuleNotFoundError/;
		like($caption, qr/^caption \{[^}]*"ok": true[^}]*"text": "first line\\nsecond line"[^}]*\}$/m,
			'a valid caption is drawn with its text');
		like($caption, qr/^caption \{[^}]*"font": 28\.0[^}]*"geom": \[120, 700, 800, 120\][^}]*\}$/m,
			'at the supplied rect and font size');
		like($caption, qr/^caption \{(?=.*"frameless": true)(?=.*"top": true)(?=.*"nofocus": true)(?=.*"input": true).*\}$/m,
			'the caption window is frameless, always-on-top, unfocused and input-transparent');
		like($caption, qr/^caption \{(?=.*"mouse": true)(?=.*"translucent": true)(?=.*"nosystem": true)(?=.*"nofocuspolicy": true).*\}$/m,
			'it is click-through and paints on a translucent ground');
		unlike($caption, qr/^caption \{.*"mouse": false/m,
			'and never intercepts a click');
		like($caption, qr/^empty \{"ok": true\} False$/m,
			'empty text hides the caption');
		like($caption, qr/^hide False True$/m,
			'hide drops the caption with the picture');
		like($caption, qr/^stop False True$/m,
			'stopping the pipeline hides it too');
		like($caption, qr/^close True False$/m,
			'close destroys the caption window');
		like($caption, qr/^dead \{"error": "not showing", "ok": false\}$/m,
			'a caption needs a live show');
		like($caption, qr/^text "line\\nline" '' None$/m,
			'caption text keeps its line breaks, whitespace hides, non-text is refused');
		like($caption, qr/^font 28\.0 54\.0 96\.0$/m,
			'a missing size is proportional, and an oversized one is clamped');
	}
}

# The caption rect uses the same zoom/bounds validation as the picture, then
# adds the view's screen origin.
my $captionrect = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop.qt_shell import caption_screen_rect as c
r = {"x": 120, "y": 700, "width": 800, "height": 120}
print("rect-1", c(r, 1, (4000, 4000), 1, (0, 0)))
print("rect-origin", c(r, 1, (4000, 4000), 1, (37, 53)))
print("rect-zoom", c(r, 1, (4000, 4000), 2, (100, 50)))
print("rect-bad", c(r, 1, (4000, 4000), 0, (0, 0)))
print("rect-offscreen", c(r, 1, (100, 100), 1, (0, 0)))
' 2>&1`;
like($captionrect, qr/^rect-1 \(120, 700, 800, 120\)$/m,
	'the caption rect is the viewport rect at zoom 1');
like($captionrect, qr/^rect-origin \(157, 753, 800, 120\)$/m,
	'the view origin moves it onto the screen');
like($captionrect, qr/^rect-zoom \(340, 1450, 1600, 240\)$/m,
	'zoom scales offset and size before the origin is added');
like($captionrect, qr/^rect-bad None$/m, 'a nonsense zoom is refused');
like($captionrect, qr/^rect-offscreen None$/m,
	'a rect outside the view is refused like the picture');
like($qt, qr/def caption_screen_rect\(rect, dpr, bounds, zoom, origin\):/,
	'one helper maps the caption to screen pixels');
like($qt, qr/if op == "caption":/, 'the video_native branch handles caption');
like($qt, qr/host\.set_caption\(text, rect, font_px\)/,
	'and hands it to the host with the validated text and size');
like($native, qr/if op not in \("show", "rect", "behind", "hide", "caption", "pause", "resume"\):/,
	'caption is an allowlisted native op');
like($native, qr/def set_caption\(self, text: str, rect: Tuple\[int, int, int, int\],/,
	'the host owns the caption window');
like($native, qr/class CaptionWindow\(QWidget\):/, 'the caption is a real Qt window');
like($native, qr/QPainter\(self\)/, 'painted with QPainter');
like($native, qr/TextWordWrap/, 'wrapped to the supplied rect');
like($native, qr/font\.setPixelSize/, 'sized from font_px');
like($native, qr/QColor\(255, 255, 255, 255\)/, 'white text');
like($native, qr/QColor\(0, 0, 0, 235\)/, 'with a black outline');
like($native, qr/WindowStaysOnTopHint/, 'above the page and the picture');
like($native, qr/WindowTransparentForInput/, 'and input-transparent');
like($native, qr/def hide_caption\(self\):/, 'empty text/hide can drop it');
like($qt, qr/window\.JawnDesktop\.videoHost\.captions = true/,
	'the page marker advertises caption support');

# The table blocker was a false refusal: PyGObject's set_window_handle returns
# None (the C gboolean is not annotated). Only an explicit false is a refusal;
# a real refusal rotates through GL then appsink, without dropping captions or
# notifying the page (which would fall back to MSE).
{
	my $tmp = tempdir(CLEANUP => 1);
	my $script = "$tmp/sinks.py";
	write_file($script, <<'PYINNER');
import json
from jawnos_desktop import video_native as v

def find_in(names):
    return lambda name: name if name in names else None

print("sinks", ",".join(v.sink_candidates()))
print("choose-first", v.choose_sink(find=find_in(("xvimagesink", "glimagesink", "appsink"))))
print("choose-gl", v.choose_sink(find=find_in(("glimagesink", "appsink"))))
print("choose-app", v.choose_sink(find=find_in(("appsink",))))
print("next-xv", v.next_sink("xvimagesink", find=find_in(("xvimagesink", "glimagesink", "appsink"))))
print("next-gl", v.next_sink("glimagesink", find=find_in(("xvimagesink", "glimagesink", "appsink"))))
print("next-app", v.next_sink("appsink", find=find_in(("xvimagesink", "glimagesink", "appsink"))))
print("next-gap", v.next_sink("xvimagesink", find=find_in(("xvimagesink", "appsink"))))
print("debug-off", v.native_debug_enabled({}))
print("debug-on", v.native_debug_enabled({"JAWNOS_VIDEO_NATIVE_DEBUG": "1"}))

class Caption:
    def __init__(self):
        self.visible = True
        self.shows = 0
    def isVisible(self):
        return self.visible
    def hide(self):
        self.visible = False
    def show(self):
        self.visible = True
        self.shows += 1
    def raise_(self):
        pass
    def update(self):
        pass

class Window:
    frame_image = None

def rotate_harness(fail_gl=False):
    host = v.NativeVideoHost(None)
    host.window = Window()
    host.pipeline = object()
    host.port = 7100
    host.decoder = "avdec_h264"
    host.sink_name = "xvimagesink"
    host.rect = (11, 22, 333, 444)
    host.caption = Caption()
    calls = []
    def build(port, decoder_name=None, sink_name=None):
        calls.append([port, decoder_name, sink_name])
        if fail_gl and sink_name == "glimagesink":
            return {"ok": False, "error": "gl build failed"}
        host.sink_name = sink_name
        host.pipeline = object()
        host.port = port
        return None
    host._build = build
    ok = host._rotate_sink("the GStreamer sink rejected the window handle")
    return {"ok": ok, "calls": calls, "sink": host.sink_name,
            "caption": host.caption.visible, "shows": host.caption.shows,
            "rect": list(host.rect)}

v.next_sink = lambda current, find=None: {
    "xvimagesink": "glimagesink",
    "glimagesink": "appsink",
}.get(current)
print("rotate", json.dumps(rotate_harness(), sort_keys=True))
print("rotate-two", json.dumps(rotate_harness(True), sort_keys=True))

end = v.NativeVideoHost(None)
end.window = Window()
end.sink_name = "appsink"
end.caption = Caption()
v.next_sink = lambda current, find=None: None
print("rotate-end", end._rotate_sink("nothing left"), end.caption.visible)

class Page:
    def __init__(self):
        self.scripts = []
    def runJavaScript(self, script):
        self.scripts.append(script)
class View:
    def __init__(self):
        self.pg = Page()
    def page(self):
        return self.pg

def start_harness(fallback):
    host = v.NativeVideoHost(View())
    host.window = Window()
    host.sink = object()
    host.sink_name = "xvimagesink"
    host.pipeline = object()
    host.port = 7100
    host.decoder = "avdec_h264"
    host._generation = 1
    host._start_show_id = 1
    host._show_seq = 1
    host._exposed = lambda: True
    def refuse():
        raise v.WindowHandleError("the GStreamer sink rejected the window handle")
    host._set_handle = refuse
    host.rotated = []
    host._rotate_sink = lambda reason: host.rotated.append(reason) or fallback
    host.failed = []
    host._fail_page = lambda reason: host.failed.append(reason)
    host._runtime_failure = lambda reason: host.failed.append(reason)
    host._watch_playing = lambda *args: None
    host._start_when_mapped(1)
    return {"rotated": host.rotated, "failed": host.failed,
            "scripts": host.view.pg.scripts}

print("start-fallback", json.dumps(start_harness(True), sort_keys=True))
print("start-exhausted", json.dumps(start_harness(False), sort_keys=True))

reply = v.NativeVideoHost(None)
reply.sink_name = "glimagesink"
reply.port = 7100
reply.decoder = "avdec_h264"
reply.playing = True
reply._show_seq = 7
print("reply", json.dumps(reply._reply(), sort_keys=True))

try:
    import gi
    gi.require_version("Gst", "1.0")
    gi.require_version("GstVideo", "1.0")
    from gi.repository import Gst
    from PySide6.QtGui import QImage
    Gst.init(None)
except Exception as error:
    print("appsink-skip", type(error).__name__)
else:
    caps = Gst.Caps.from_string("video/x-raw,format=RGBA,width=2,height=2")
    buffer = Gst.Buffer.new_wrapped(b"\xff\x00\x00\xff" * 4)
    sample = Gst.Sample.new(buffer, caps, None, None)
    class Sink:
        def emit(self, name):
            return sample
    app_host = v.NativeVideoHost(None)
    app_host.window = Window()
    app_host._frame_signal = None
    flow = app_host._on_appsink_sample(Sink())
    image = app_host.window.frame_image
    print("appsink", flow == Gst.FlowReturn.OK,
          image.width() if image is not None else None,
          image.height() if image is not None else None)
PYINNER
	my $sinks = `cd "$root" && PYTHONPATH=desktop python3 "$script" 2>&1`;
	like($sinks, qr/^sinks xvimagesink,glimagesink,appsink$/m,
		'the sink order is overlay, GL, then appsink');
	like($sinks, qr/^choose-first xvimagesink$/m, 'xvimagesink is preferred');
	like($sinks, qr/^choose-gl glimagesink$/m, 'glimagesink is the GL fallback');
	like($sinks, qr/^choose-app appsink$/m, 'appsink is the last resort');
	like($sinks, qr/^next-xv glimagesink$/m, 'a refused Xv handle moves to GL');
	like($sinks, qr/^next-gl appsink$/m, 'a refused GL handle moves to appsink');
	like($sinks, qr/^next-app None$/m, 'appsink has no further overlay fallback');
	like($sinks, qr/^next-gap appsink$/m, 'a missing GL build skips straight to appsink');
	like($sinks, qr/^debug-off False$/m, 'handle diagnostics stay off by default');
	like($sinks, qr/^debug-on True$/m, 'and turn on only with the debug switch');
	like($sinks, qr/^rotate \{(?=.*"caption": true)(?=.*"calls": \[\[7100, "avdec_h264", "glimagesink"\]\])(?=.*"ok": true)(?=.*"rect": \[11, 22, 333, 444\])(?=.*"shows": 1)(?=.*"sink": "glimagesink").*\}$/m,
		'a handle refusal rebuilds on GL and keeps the caption and rect');
	like($sinks, qr/^rotate-two \{(?=.*"calls": \[\[7100, "avdec_h264", "glimagesink"\], \[7100, "avdec_h264", "appsink"\]\])(?=.*"ok": true)(?=.*"sink": "appsink").*\}$/m,
		'and falls through a failed GL build to appsink');
	like($sinks, qr/^rotate-end False False$/m,
		'an exhausted sink chain stops instead of looping');
	like($sinks, qr/^start-fallback \{"failed": \[\], "rotated": \["the GStreamer sink rejected the window handle"\], "scripts": \[\]\}$/m,
		'a handle mismatch with a working fallback sends no page failure (no MSE)');
	like($sinks, qr/^start-exhausted \{"failed": \["the GStreamer sink rejected the window handle"\], "rotated": \["the GStreamer sink rejected the window handle"\], "scripts": \[\]\}$/m,
		'only an exhausted fallback becomes the host failure');
	like($sinks, qr/^reply \{.*"decoder": "avdec_h264".*"ok": true.*"sink": "glimagesink".*\}$/m,
		'the show reply names the sink actually in use');
	SKIP: {
		skip 'the GStreamer or Qt Python bindings are not installed here', 1
			if $sinks =~ /^appsink-skip /m;
		like($sinks, qr/^appsink True 2 2$/m,
			'an appsink sample becomes a QImage frame for the window');
	}
	like($native, qr/^SINK_CANDIDATES = \("xvimagesink", "glimagesink", "appsink"\)$/m,
		'the sink policy is one ordered list');
	like($native, qr/if accepted is not None and not accepted:/,
		'only an explicit false return refuses the handle');
	like($native, qr/raise WindowHandleError\("the GStreamer sink rejected the window handle"\)/,
		'a real refusal has its own error type');
	like($native, qr/def _rotate_sink\(self, reason\):/,
		'the host rotates sinks after a refusal');
	like($native, qr/next_sink\(current\)/, 'through the ordered install check');
	like($native, qr/if self\.sink_name != "appsink":\s*\n\s*self\._set_handle\(\)/,
		'appsink skips the window handle entirely');
	like($native, qr/self\.sink\.connect\("new-sample", self\._on_appsink_sample\)/,
		'and paints frames from new-sample');
	like($native, qr/QImage\.Format\.Format_RGBA8888/, 'as RGBA QImages');
	like($native, qr/"sink": self\.sink_name/, 'the reply reports the chosen sink');
	like($native, qr/def native_debug_enabled\(/,
		'handle diagnostics have their own debug switch');
	like($native, qr/platform=%s.*accepted=%r/s,
		'which logs platform and return without leaking to a normal night');
}

my $videohost = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop import bridge
import json, os
print("external", repr(bridge.video_host_js(False, True)))
print("noembed", json.dumps(bridge.video_host_flags(True, False), sort_keys=True))
print("embed", json.dumps(bridge.video_host_flags(True, True), sort_keys=True))
print("js", bridge.video_host_js(True, True).replace("\\n", " "))
' 2>&1`;
like($videohost, qr/^external ''$/m,
	'an external page gets no marker at all');
like($videohost, qr/^noembed .*"canEmbed": false.*"embedded": false.*"kind": "qwebengine".*$/m,
	'our shell without the opt-in still names itself and admits no embed');
like($videohost, qr/^embed .*"canEmbed": true.*$/m,
	'with the opt-in, the same marker offers the embed');
like($videohost, qr/^js .*window\.jawnosVideoHost = "qwebengine".*window\.JawnDesktop\.videoHost = \{.*"canEmbed": true.*$/m,
	'the script exposes the documented hook');

# The flag is env-gated at shell start and defaults off.
my $embedflag = `cd "$root" && PYTHONPATH=desktop python3 -c '
import os
from jawnos_desktop import qt_shell as q
for key in ("JAWN_VIDEO_EMBED",):
    os.environ.pop(key, None)
print("absent", q.video_embed_enabled())
os.environ["JAWN_VIDEO_EMBED"] = "1"
print("on", q.video_embed_enabled())
os.environ["JAWN_VIDEO_EMBED"] = "0"
print("off", q.video_embed_enabled())
os.environ["JAWN_VIDEO_EMBED"] = "true"
print("true", q.video_embed_enabled())
' 2>&1`;
like($embedflag, qr/^absent False$/m, 'the embed is off when the operator does not ask');
like($embedflag, qr/^on True$/m, 'JAWN_VIDEO_EMBED=1 turns it on');
like($embedflag, qr/^off False$/m, 'an explicit 0 pins it off');
like($embedflag, qr/^true True$/m, 'true is accepted too');

# The request contract's validation is pure, so it runs without Qt.
my $embedpure = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop import bridge as b
print("src-play", b.video_embed_src("/play?track=x"))
print("src-file", b.video_embed_src("/file_open?file=x"))
print("src-cross", b.video_embed_src("https://evil/play"))
print("src-proto", b.video_embed_src("//evil/play"))
print("src-prefix", b.video_embed_src("/player"))
print("src-route", b.video_embed_src("/manager/play"))
print("src-scheme", b.video_embed_src("javascript:/play"))
print("rect", b.video_embed_rect({"x": 4, "y": 6, "width": 80, "height": 40}, 2))
print("rect-dpr", b.video_embed_rect({"x": 4, "y": 6, "width": 80, "height": 40}, "nan"))
print("rect-shape", b.video_embed_rect("nope"))
print("rect-zero", b.video_embed_rect({"x": 0, "y": 0, "width": 0, "height": 10}))
print("rect-clamp", b.video_embed_rect({"x": -1, "y": 2, "width": 999999, "height": 999999}))
print("rect-bounds", b.video_embed_rect({"x": 10, "y": 10, "width": 100, "height": 100}, 1, (50, 50)))
print("ctl-none", b.video_embed_control_js({}))
ctl = b.video_embed_control_js({"play": False, "muted": True, "volume": 5, "currentTime": -9})
print("ctl", ctl)
print("html-video", b.video_embed_html("/play?track=x").count("<video"))
print("html-script", "<script" in b.video_embed_html("/play?track=x"))
print("html-escape", b.video_embed_html("/play?track=a&b=1").count("&amp;"))
' 2>&1`;
like($embedpure, qr/^src-play \/play\?track=x$/m, 'a /play path is accepted');
like($embedpure, qr/^src-file \/file_open\?file=x$/m, 'and a /file_open path');
like($embedpure, qr/^src-cross None$/m, 'another origin is refused');
like($embedpure, qr/^src-proto None$/m, 'a protocol-relative path is refused');
like($embedpure, qr/^src-prefix None$/m, 'a path that merely starts with /play is refused');
like($embedpure, qr/^src-route None$/m, 'a Manager route that ends in play is refused');
like($embedpure, qr/^src-scheme None$/m, 'a scheme is refused');
like($embedpure, qr/^rect \(4, 6, 80, 40\)$/m,
	'CSS px map 1:1 to widget geometry; dpr does not scale');
like($embedpure, qr/^rect-dpr None$/m, 'a nonsense dpr is refused');
like($embedpure, qr/^rect-shape None$/m, 'a non-dict rect is refused');
like($embedpure, qr/^rect-zero None$/m, 'a zero-size rect is refused');
like($embedpure, qr/^rect-clamp \(-1, 2, 16384, 16384\)$/m,
	'a hostile rect is clamped to the sane maximum');
like($embedpure, qr/^rect-bounds \(10, 10, 40, 40\)$/m,
	'and clipped to the main view');
like($embedpure, qr/^ctl-none None$/m, 'an empty control is not a script');
like($embedpure, qr/^ctl .*jawnos-video.*v\.volume=1\.0000.*v\.muted=true.*v\.pause\(\).*$/m,
	'control values are clamped and become one safe script');
like($embedpure, qr/^html-video 1$/m, 'the child page carries exactly one video');
like($embedpure, qr/^html-script False$/m, 'and no script of the page\'s own');
like($embedpure, qr/^html-escape 1$/m, 'the stream URL is HTML-escaped');

# A reload cannot re-enter fullscreen on its own, but the shell can hand the
# page a trusted click: Qt-delivered input is a real gesture to Chromium.
like($qt, qr/"resume_fullscreen"/, 'the bridge can supply the fullscreen gesture');
like($qt, qr/def synthetic_click\(view, x=8, y=None\)/, 'the shell has one way to deliver it');
like($qt, qr/view\.focusProxy\(\)/, 'the page lives in the view\'s focus proxy');
like($qt, qr/QMouseEvent\(kind, QPointF\(pt\), proxy\.mapToGlobal\(pt\)/,
	'as a press and release, which Chromium treats as a click');
like($qt, qr/QEvent\.Type\.MouseButtonPress,[\s\S]{0,80}QEvent\.Type\.MouseButtonRelease/,
	'the release follows the press');
like($qt, qr/reply = \{"ok": synthetic_click\(view_obj, px, py\)\}/, 'and the action answers through the bridge');
like($qt, qr/from PySide6\.QtGui import QGuiApplication, QIcon, QMouseEvent/, 'with the trusted event type imported');

# The two capabilities WebKitGTK gave a page by default and Qt does not:
# downloads (Qt cancels one nothing accepts) and window.open/target=_blank
# (Qt drops one whose page returns no window). A same-origin Manager URL keeps
# the session cookie; everything else goes to Browse or the desktop.
like($qt, qr/class JawnPage\(QWebEnginePage\)/, 'the pages are a page subclass');
like($qt, qr/downloadRequested/, 'a download is accepted, not cancelled');
like($qt, qr/setDownloadDirectory/, 'with the save location the person picks');
like($qt, qr/setDownloadFileName/, 'and the file name they chose');
like($qt, qr/item\.accept\(\)/, 'then handed to the engine');
like($qt, qr/note\("Downloaded"/, 'the end is reported through the tray');
like($qt, qr/def createWindow/, 'a popup gets a page instead of a silent drop');
like($qt, qr/newWindowRequested/, 'Qt 6.2+ hands over the requested URL');
like($qt, qr/def acceptNavigationRequest/, 'and a non-http navigation is caught');
like($qt, qr/QDesktopServices\.openUrl/, 'a desktop scheme goes to the OS');
like($qt, qr/def open_external/, 'through one allowlisted opener');
like($qt, qr/def classify_new_window/, 'the same-origin rule is a pure helper');
like($qt, qr/def _launch_browse/, 'an outside link starts Browse');
like($qt, qr/bridge\.browse_launcher\(\)/, 'through the shared launcher');
like($qt, qr/_launch_browse\(\n\s+url, manager_base,/, 'the bridge action uses it too');
like($qt, qr/"--mode", mode/, 'with the same argv as before');

# A renderer is a separate Chromium process: earlyoom can SIGTERM it under
# memory pressure and Blink can trap it (int3/SIGTRAP), while this process and
# the window survive. The page must ask for a new renderer instead of keeping
# its black ground, and a page that kills every renderer must not reload in a
# tight loop.
like($qt, qr/renderProcessTerminated/, 'a terminated renderer is noticed');
like($qt, qr/def _renderer_terminated/, 'and handled on the page');
like($qt, qr/RENDER_RESTART_MAX[\s\S]{0,120}RENDER_RESTART_BACKOFF_MS/,
	'with a capped restart budget');
like($qt, qr/QTimer\.singleShot\(delay, self\._reload_after_termination\)/,
	'which reloads after a pause');
like($qt, qr/triggerAction\(QWebEnginePage\.WebAction\.Reload\)/,
	'through the page action this binding exposes');
like($qt, qr/NormalTerminationStatus/, 'a deliberate page close is not a crash');
like($qt, qr/closing\.get\("now"\)/, 'and teardown does not schedule a reload');
like($qt, qr/def _close_native_video/, 'the renderer path can close the native host');
like($qt, qr/_jawn_video_native_teardown/, 'the page carries its host teardown');
my ($terminated_src) = $qt =~ /(\n        def _renderer_terminated\(self.*?\n(?=        def ))/s;
ok(defined $terminated_src, 'the renderer handler body is found');
my $native_close_at = index($terminated_src, 'self._close_native_video()');
my $reload_schedule_at = index($terminated_src,
	'QTimer.singleShot(delay, self._reload_after_termination)');
ok($native_close_at >= 0 && $reload_schedule_at > $native_close_at,
	'the native host is closed before the reload is scheduled');

# The Music overlay's bounds audit is a page console line; the shell routes its
# prefix to a state log so a night that ends in a black window leaves the last
# buffered span and queue on disk.
like($qt, qr/javaScriptConsoleMessage/, 'the page console is received');
like($qt, qr/jawnos-mse:/, 'the Music overlay prefix is recognised');
like($qt, qr/mse\.log/, 'and written to a state log');

# The classifier, without Qt: same-origin (loopback and a known house host) is
# the Manager, any other http(s) is Browse, a known scheme is the desktop, and
# file:, javascript:, about:blank, an empty request and a bare relative URL are
# refused (the engine resolves relative URLs before asking).
my $kinds = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop.qt_shell import classify_new_window as c
hosts = {"127.0.0.1", "house.test"}
for url in (
    "https://127.0.0.1:45545/manager/x",
    "https://HOUSE.test/manager/x",
    "https://example.com/a",
    "mailto:email_test",
    "file:///etc/passwd",
    "javascript:alert(1)",
    "/store/print/pdf",
    "about:blank",
    "",
):
    print(c(url, "127.0.0.1", hosts))
' 2>&1`;
like($kinds, qr/^manager\nmanager\nbrowse\nexternal\ndeny\ndeny\ndeny\ndeny\ndeny$/m,
	'a new window is placed by origin and scheme, never by a file: link');
like($qt, qr/EXTERNAL_SCHEMES = frozenset\(\{/, 'the delegated schemes are one named list');
like($qt, qr/LOOPBACK_HOSTS/, 'and loopback is named once');

like($qt, qr/def prepare_wayland_env/, 'a Wayland session sets the Qt platform');
like($qt, qr/--ozone-platform-hint=auto/,
	'Chromium gets the Ozone hint (the Wayland platform is not in every build)');
unlike($qt, qr/flags \+ " --ozone-platform=wayland"/,
	'and never the explicit platform Arch\'s QtWebEngine lacks');

# The embedded card stays in use: a GPU environment, then Chromium flags that
# keep rasterisation off the CPU (the GTK Skylake fallback was a WebKit bug and
# is deliberately not ported).
like($gpu, qr/--ignore-gpu-blocklist/, 'the GPU blocklist does not strand an older Intel card');
like($gpu, qr/--enable-gpu-rasterization/, 'raster work stays on the card');
like($gpu, qr/LIBVA_DRIVER_NAME.*iHD|iHD.*LIBVA_DRIVER_NAME/s,
	'hardware video decode gets the iHD driver');
like($gpu, qr/startswith\("WEBKIT_"\)/,
	'webkit.env\'s WebKit-only switches are not copied into Chromium');
like($gpu, qr/qt\.env/, 'qt.env is the Qt escape hatch');
like($gpu, qr/--disable-gpu/, 'and JAWNOS_GPU=0 can ask for software rendering');
like($gpu, qr/--use-gl=angle.*--use-angle=swiftshader.*--enable-unsafe-swiftshader/,
	'the software path keeps a SwiftShader WebGL context for WebGL pages');
like($gpu, qr/WebRtcHideLocalIpsWithMdns/,
	'the remote screen turns off mDNS hiding of host ICE candidates');
like($gpu, qr/def without_mdns_hiding/,
	'and merges it into --disable-features instead of a second switch');
like($qt, qr/gpu\.prepare_env\(remote_ice=True\)/,
	'the manager view asks for the ICE flag');
unlike($browse, qr/remote_ice=True/,
	'Browse does not, so a web page still cannot read this machine\'s LAN addresses');
like($qt, qr/gpu\.prepare_env\(remote_ice=True\)/, 'the shell applies it');
like($qt, qr/QT_LINUX_ACCESSIBILITY_ALWAYS_ON/,
	'the shell exposes its controls over AT-SPI for the desktop companion');
like($browse, qr/QT_LINUX_ACCESSIBILITY_ALWAYS_ON/,
	'and Browse does too');
my $gpu_at = index($qt, 'gpu.prepare_env(remote_ice=True)');
my $app_at = index($qt, 'app = QApplication');
ok($gpu_at >= 0 && $app_at > $gpu_at,
	'before QApplication, because Qt WebEngine reads it at init');

# The tray: no browser item, and a badge that carries jawn's state.
unlike($qt, qr/"Open in browser"/, 'the tray menu does not offer a browser');
like($qt, qr/def tray_icon/, 'the tray badge is painted with a state dot');
like($qt, qr/core\.jawn_status\(jawn_up\)/, 'and follows the shared status rule');
like($theme, qr/GREEN = \(0x34, 0xC7, 0x59\)/, 'the green is the dashboard\'s green');
like($theme, qr/AMBER = \(0xFF, 0xB0, 0x20\)/, 'the amber is the same amber');
like($theme, qr/RED = \(0xFF, 0x45, 0x3A\)/, 'and the red is the same red');

like($qt, qr/setDesktopFileName\("jawnos"\)/,
	'the Wayland app id is the desktop entry, not python3');
like($qt, qr/def black_page/, 'the empty engine is painted before the page loads');
like($qt, qr/page_obj\.setBackgroundColor\(black\)/,
	'with the page background, not a white default');
like($qt, qr/black_page\(page, view\)/, 'applied to the main view');
like($qt, qr/black_page\(page_obj, win\)/, 'and to each peer Manager window');
like($qt, qr/ErrorPageEnabled, False/, 'the built-in white error page is off');
# Fullscreen: Qt WebEngine leaves the Fullscreen API off until a page is told
# it is supported, and then drops a request the app does not accept. Browse
# enables it; the Manager view and every peer window must too, or a player's
# fullscreen button only fills its own box.
like($qt, qr/FullScreenSupportEnabled/, 'a page may ask to fill the screen');
like($qt, qr/def _allow_fullscreen/, 'the shell accepts the request itself');
like($qt, qr/request\.accept\(\)/, 'and Qt is told to honour it');
like($qt, qr/_allow_fullscreen\(page, view, qt, restore_window\)/,
	'the Manager view gets it, and restores the saved window state on exit');
like($qt, qr/_allow_fullscreen\(page_obj, win, qt\)/,
	'and so does each peer Manager window');
# Scrolling feel: Qt WebEngine leaves Chromium's scroll animator off, so the
# shell turns it on for the profile and every page inherits it. This is the port
# of the removed WebKitGTK view's enable-smooth-scrolling.
like($qt, qr/ScrollAnimatorEnabled, True/,
	'scroll animation is on, so a wheel scroll glides instead of stepping');
like($qt, qr/profile\.settings\(\)\.setAttribute\b/,
	'set on the profile, so the Manager and peer windows share it');
# The animator stops when the deltas stop, and the laptop's touchpad driver
# (libinput) has no coasting, so a flick would end with the fingers. The shell
# carries the burst's velocity and keeps the container moving. The wardrobe
# canvases already glide, so they are explicitly left alone.
like($qt, qr/_MOMENTUM_JS/, 'a momentum shim is injected into the Manager');
like($qt, qr/if momentum_enabled\(\):/, 'only when it is wanted');
like($qt, qr/closest\('\.background'\)/,
	'the wardrobe canvases keep their own glide');
like($qt, qr/e\.defaultPrevented/, 'and a wheel the app handled is left alone');
like($qt, qr/requestAnimationFrame\(step\)/, 'the coast decays frame by frame');
my $moff = `cd "$root" && JAWNOS_MOMENTUM=0 PYTHONPATH=desktop python3 -c 'from jawnos_desktop.qt_shell import momentum_enabled; print(momentum_enabled())' 2>&1`;
like($moff, qr/^False$/m, 'JAWNOS_MOMENTUM=0 turns coasting off');
like($qt, qr/errorpage\.dark_page/, 'the manager shows a dark page after its retries');
like($qt, qr/LOAD_TIMEOUT_MS = 20000/, 'a navigation that never finishes has its own deadline');
like($qt, qr/page\.loadStarted\.connect\(load_begun\)/,
	'the deadline is armed by every navigation');
# Qt calls a document served under an HTTP error status a failed load: the
# locked screen answers 423 and the Gate can answer 4xx, and both send a page.
# Before the fix the shell read that as no answer at all, drew the dark page
# over the lock screen and retried, so the lock screen flashed and Unlock could
# not be pressed.
like($qt, qr/page\.loadingChanged\.connect\(on_loading\)/,
	'the manager view learns why a load failed');
like($qt, qr/errorpage\.answered_by_server\(info\.status\(\), info\.isErrorPage\(\), info\.errorDomain\(\)\)/,
	'and keeps a server answer apart from a silent Manager');
like($qt, qr/nav\["answered_error"\] = True/,
	'so the HTTP-status failure is remembered');
like($qt, qr/if not _ok and nav\.pop\("answered_error", False\)/,
	'and the settled load counts as answered');
like($qt, qr/QTimer\.singleShot\(0, lambda: settle\(_ok\)\)/,
	'waiting a turn for loadingChanged to name the domain');
like($qt, qr/view\.stop\(\)/, 'a stalled navigation is stopped, not left running');
like($qt, qr/this page retries by itself/, 'and the dark page says it retries by itself');
# The dark page is a setHtml load, and its loadFinished arrives ok=True. The
# handler cleared nav["retry"] and stopped the retry timer, so drawing the page
# cancelled the retry it promises: the window sat there until Try again.
like($qt, qr/nav\["drawing_error"\] = True/,
	'the dark page load is marked as its own');
like($qt, qr/if nav\.pop\("drawing_error", False\):.*?nav\["stalled"\] = False\s*return/s,
	'so that load leaves the armed retry running');
like($qt, qr/errorpage\.watch\(page_obj\)/, 'and peer windows show one at once');
like($errpage, qr/background:#000000/, 'the error page is on the black ground');
like($errpage, qr/#ffcc00/, 'with the jawn yellow for the retry');
like($errpage, qr/answered_by_server\(info\.status\(\), info\.isErrorPage\(\), info\.errorDomain\(\)\)/,
	'a peer window keeps a page the server answered with, too');
my $answered = `cd "$root" && PYTHONPATH=desktop python3 -c 'from jawnos_desktop.errorpage import answered_by_server as a; print(a("LoadStatus.LoadFailedStatus", False, "ErrorDomain.HttpStatusCodeDomain"), a("LoadStatus.LoadFailedStatus", False, "ErrorDomain.NoErrorDomain"), a("LoadStatus.LoadFailedStatus", True, "ErrorDomain.HttpStatusCodeDomain"), a("LoadStatus.LoadSucceededStatus", False, "ErrorDomain.NoErrorDomain"))' 2>&1`;
SKIP: {
	skip 'python3 is not installed here', 1
		if $answered =~ /command not found|No such file|No module named/;
	like($answered, qr/^True False False False$/m,
		'an HTTP-status page is an answer; a transport failure and Chromium\'s own page are not');
}
like($qt, qr/QSystemTrayIcon/, 'the shell keeps a tray');
like($qt, qr/def make_layer_tray\(\):/,
	'the Qt tray is a self-hosted layer-shell surface on Wayland');
like($qt, qr/LayerTrayIcon/, 'with a layer-shell status dot');
like($qt, qr/QGuiApplication\.platformName\(\)\.startswith\("wayland"\)/,
	'chosen on a Wayland session');
like($qt, qr/return make_layer_tray\(\)/, 'instead of QSystemTrayIcon');
like($qt, qr/class Supervisor/, 'and supervises jawn');
like($qt, qr/auto_update_available/, 'including the desktop self-update');
like($qt, qr/jawnos_desktop_app/, 'the desktop page is marked pill-only');
like($qt, qr/version_mismatch/, 'and the version restart');
like($qt, qr/core\.jawn_health\(jawn_dir, timeout=3\.0\)/,
	'the supervisor asks the health route, not just the port');
# The two-second tray tick asked for a fresh TLS health request every time: 43 ms
# per call on `table` (2026-12-16), about 3% of a core to draw a dot. The cheap
# listener check covers the ticks between; a manager that is not up is still
# asked on every tick, so a starting tree is noticed at once.
like($qt, qr/def health_due\(/, 'the deep health check has a cadence');
like($qt, qr/_jawn_checked_at/, 'and the supervisor remembers when it last ran');
like($qt, qr/core\.jawn_listening\(jawn_dir\)/,
	'while the cheap listener check covers the ticks between');
like($core, qr/def jawn_listening\(/, 'the listener check is port-only, not the health route');
my $healthdue = `cd "$root" && PYTHONPATH=desktop python3 -c 'from jawnos_desktop.qt_shell import health_due as d; print(d(10,0), d(11,0), d(10.5,10), d(20,10), d(0,0))' 2>&1`;
is($healthdue, "True True False True False\n",
	'the health beat is ten seconds, and a manager that is not up is asked on every tick');
like($qt, qr/restarted a manager that stopped answering/,
	'and restarts a manager whose HTTP stopped answering');
like($qt, qr/core\.game_running\(\)/, 'a game in progress is not read as a wedged manager');
# A code sync writes VERSION while the tree keeps running the build it booted.
# The restart path follows that mismatch. A completed update is the page's own
# to take: its socket reconnects and the revision handler offers the
# press-to-update note, so the shell records the move and never reloads a page
# out from under a show.
like($qt, qr/self\._version = self\._manager_version\(\)/,
	'the supervisor seeds its version from the disk at startup');
like($qt, qr/running = core\.running_version\(jawn_dir\)\n\s*if running and running != self\._version:/,
	'it follows the version the manager actually serves');
like($qt, qr/self\._version = running\n\s*self\.note\.emit\("running %s" % running\)/,
	'a completed update is recorded rather than taken');
unlike($qt, qr/self\._version = running\n\s*self\.reload\.emit\(\)/,
	'an update moves the recorded version, never the page');
like($qt, qr/permissionRequested/, 'the newer permission signal is handled');
like($qt, qr/PermissionType/, 'through QWebEnginePermission');
like($qt, qr/featurePermissionRequested/, 'with the older signal kept as a fallback');

# Permissions: Qt WebEngine starts from deny-everything, and the WebKitGTK
# view this shell replaced granted the house's features only to the house's
# own origins. The Qt handler keeps both the grant list and the origin check,
# so a public page loaded in the Manager view inherits nothing.
like($qt, qr/_HOUSE_PERMISSIONS = \(/, 'the granted features are one named list');
like($qt, qr/"MediaAudioCapture"/, 'the microphone is in it');
like($qt, qr/"DesktopVideoCapture"/, 'screen sharing is granted');
like($qt, qr/"DesktopAudioVideoCapture"/, 'including a screen with its audio');
like($qt, qr/"MouseLock"/, 'pointer lock is granted to the remote control');
like($qt, qr/"ClipboardReadWrite"/, 'and clipboard reads and writes');
like($qt, qr/"Notifications"/, 'and chat notifications');
like($qt, qr/def _feature_permission\(page, qt, allowed_hosts, gps_on=False\)/,
	'the handler is given the origin allowlist and the GPS decision');
like($qt, qr/_permission_host\(\s*permission\.origin\(\)\)\s+in allowed_hosts/,
	'a grant checks the request origin on the modern path');
like($qt, qr/_permission_host\(origin\) in allowed_hosts/,
	'and on the featurePermissionRequested path');
like($qt, qr/permission\.deny\(\)/, 'anything else is denied');
like($qt, qr/allowed_hosts = set\(LOOPBACK_HOSTS\)/,
	'the allowlist starts with loopback');
like($qt, qr/allowed_hosts\.add\(host\.lower\(\)\)/, 'the Manager host joins it');
like($qt, qr/allowed_hosts\.add\(peer_host\)/, 'and so does each peer window host');
like($qt, qr/_allow_screen_capture\(page, qt, allowed_hosts\)/,
	'the Manager page can share its screen');
like($qt, qr/_allow_screen_capture\(page_obj, qt, allowed_hosts\)/,
	'and so can a peer window');
like($qt, qr/ScreenCaptureEnabled, True/, 'Qt leaves screen capture off until asked');
like($qt, qr/desktopMediaRequested\.connect\(handle\)/, 'then hands over the request');
like($qt, qr/request\.selectScreen/, 'the shell picks a screen from the request');
like($qt, qr/request\.cancel\(\)/, 'and cancels one from an origin outside the house');
like($qt, qr/JavascriptCanAccessClipboard,\s+True/,
	'the clipboard attribute is switched on');
like($qt, qr/def _install_notifications/, 'a notification presenter is installed');
like($qt, qr/setNotificationPresenter\(presenter\)/, 'Qt has no default one');
like($qt, qr/showMessage\(title, body/, 'notifications surface through the tray');
like($qt, qr/_install_notifications\(profile, qt, allowed_hosts, tray_holder\)/,
	'installed on the shared profile in main');
like($qt, qr/gps\.has_gps\(settings\.get\("jawn_dir"\)\)/,
	'the GPS receiver decides whether location is offered');
like($qt, qr/names\.append\(_GPS_PERMISSION\)/,
	'and only then is Geolocation granted');

# Passkeys: Qt WebEngine renders no WebAuthn UX itself. A page's
# navigator.credentials call waits until the embedder draws one, so the Manager
# view and every peer window connect the signal. The wording is a pure mapping,
# checked without a display; the dialog follows Qt's state changes in place.
like($qt, qr/webauthn\.install_webauthn\(page, view\)/,
	'the Manager page answers passkey requests');
like($qt, qr/webauthn\.install_webauthn\(page_obj, win\)/,
	'and so does each peer Manager window');
like($webauthn, qr/webAuthUxRequested/,
	'the Qt 6.8+ signal is the entry point');
like($webauthn, qr/def install_webauthn\(page, window\)/,
	'through one small installer');
like($webauthn, qr/stateChanged/,
	'a request is followed across its states, not assumed');
like($webauthn, qr/setSelectedAccount\(/,
	'the chosen resident account is sent back');
like($webauthn, qr/setPin\(/,
	'and the PIN');
like($webauthn, qr/FinishTokenCollection/,
	'the touch state is shown while the key is touched');
like($webauthn, qr/requestFailureReason\(\)/,
	'a failure names its reason');
like($webauthn, qr/def request_text\(state, reason="", pin_reason="", relying_party=""\)/,
	'the wording is a Qt-free function');
unlike($webauthn, qr/^(?:from|import)\s+PySide6/m,
	'and nothing imports PySide6 at module scope');

my $passkey_text = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop.webauthn import request_text, pin_error_text
for state, kw in (
    ("SelectAccount", {"relying_party": "house.test"}),
    ("CollectPin", {"pin_reason": "Challenge"}),
    ("CollectPin", {"pin_reason": "Set"}),
    ("FinishTokenCollection", {}),
):
    t = request_text(state, **kw)
    print(state, "|", t["title"], "|", t["body"])
for reason in ("KeyAlreadyRegistered", "KeyNotRegistered", "Timeout", "HardPinBlock"):
    t = request_text("RequestFailed", reason=reason)
    print(reason, "|", t["title"], "|", t["body"])
print("completed-empty", request_text("Completed")["title"] == "" and request_text("Completed")["body"] == "")
print("pinretry", pin_error_text("WrongPin", 2))
' 2>&1`;
like($passkey_text, qr/^SelectAccount \| Choose a passkey \| Which passkey do you want to use for house[.]test[?]$/m,
	'the account state names the house and asks which passkey');
like($passkey_text, qr/^CollectPin \| Security key PIN \| Enter the PIN for your security key[.]$/m,
	'a challenge asks for the existing PIN');
like($passkey_text, qr/^CollectPin \| Choose a security key PIN \| Set a PIN for this security key[.]$/m,
	'a new PIN is labelled as one');
like($passkey_text, qr/^FinishTokenCollection \| Touch your security key \| Touch your security key now/m,
	'the touch state tells the person what to do');
like($passkey_text, qr/^KeyAlreadyRegistered \| Passkey request failed \| .*already registered/m,
	'a key already registered is explained');
like($passkey_text, qr/^KeyNotRegistered \| Passkey request failed \| .*not registered/m,
	'and so is a key the house does not know');
like($passkey_text, qr/^Timeout \| Passkey request failed \| .*did not answer/m,
	'and a timeout');
like($passkey_text, qr/^HardPinBlock \| Passkey request failed \| .*locked/m,
	'and a key locked by too many wrong PINs');
like($passkey_text, qr/^completed-empty True$/m,
	'a completed request needs no words');
like($passkey_text, qr/^pinretry Wrong PIN[.] 2 attempts remaining[.]$/m,
	'a wrong PIN is cleared and explained on the retry');
my $noqt = `cd "$root" && PYTHONPATH=desktop python3 -c 'import sys, jawnos_desktop.webauthn; print("qt-loaded", any(m == "PySide6" or m.startswith("PySide6.") for m in sys.modules))' 2>&1`;
like($noqt, qr/^qt-loaded False$/m,
	'the module imports on a machine with no Qt stack');

# The real page connection, offscreen: the signal exists on this binding and
# the installer reports it. No authenticator is present, so only the wiring is
# proved -- the dialog itself needs hardware to reach.
my $wa_live = `cd "$root" && QT_QPA_PLATFORM=offscreen QTWEBENGINE_CHROMIUM_FLAGS='--disable-gpu --no-sandbox' PYTHONPATH=desktop timeout 45 python3 -c '
from PySide6.QtWidgets import QApplication
from PySide6.QtWebEngineCore import QWebEnginePage, QWebEngineProfile
from jawnos_desktop import webauthn
app = QApplication([])
page = QWebEnginePage(QWebEngineProfile("webauthn-test"), None)
print("webauthn-installed", webauthn.install_webauthn(page, None))
' 2>&1`;
SKIP: {
	skip 'PySide6 is not installed here', 1
		if $wa_live =~ /No module named .PySide6|ModuleNotFoundError/;
	like($wa_live, qr/^webauthn-installed True$/m,
		'the page signal is connected on this Qt (no authenticator present)');
}

# The GPS rule, as a plain function (no Qt bindings): an explicit opt-in, a
# named device, or a receiver the USB bus names. A machine with none still
# gets the location service's coarse, ISP position, which the house disregards.
my $gps_dir = tempdir(CLEANUP => 1);
my $gps_rule = 'from jawnos_desktop import gps; import sys; '
	. 'print(gps.has_gps(sys.argv[1], sockets=(), usb=sys.argv[2]))';
sub gps_says {
	my ($config, $usb) = @_;
	write_file("$gps_dir/config.json", $config);
	return `cd "$root" && PYTHONPATH=desktop python3 -c '$gps_rule' "$gps_dir" "$usb" 2>&1`;
}
like(gps_says('{"gps": true}', ''), qr/^True$/m,
	'an explicit "gps": true in config.json offers location');
like(gps_says('{}', 'Bus 001 Device 002: ID 1546:01a7 u-blox GNSS receiver'),
	qr/^True$/m, 'a u-blox receiver on the USB bus counts as one');
like(gps_says('{}', 'Bus 001 Device 003: ID 046d:c31c Logitech USB keyboard'),
	qr/^False$/m, 'a machine with no receiver is denied');
my $gps_dev = "$gps_dir/ttyGPS0";
write_file($gps_dev, "");
like(gps_says(qq({"gps_device": "$gps_dev"}), ''), qr/^True$/m,
	'a named gps_device that exists counts too');
unlike($session, qr/--engine webkit|WebKitGTK/,
	'the Sway session no longer falls back to WebKitGTK');
like($session, qr/desktop view exited with status/,
	'and reports a failed desktop view instead of silently dropping to nothing');
like($qt, qr/from \.qt_panel import ControlPanel/, 'the shell loads the Qt panel');
like($qt, qr/\("Control panel", show_panel\)/, 'the tray opens it');
# A view can be left wedged - an update restarts jawn and the shell reloads the
# page, and a reload that lands mid-action leaves an idle renderer and nothing
# on screen. The tray and F5 bring it back; quitting the app was the only way.
like($qt, qr/\("Reload view", reload_view\)/, 'the tray reloads the page in place');
like($qt, qr/def reload_view\(\):/, 'and the shell has one way to do it');
like($qt, qr/target = manager or url/, 'the tray reload targets the Manager, not the error page');
like($qt, qr/QTimer\.singleShot\(6000, reload_view\)/, 'and the supervisor reload uses it');
like($qt, qr/Key_F5[\s\S]{0,400}?self\.reload\(\)/, 'F5 reloads a view left wedged, without quitting');
like($qt, qr/Key_F11[\s\S]{0,900}?jawnosRemoteInputForceRelease/,
	'Ctrl+Super+F11 releases a remote hold from the shell');
like($qt, qr/ControlModifier[\s\S]{0,200}?MetaModifier/,
	'and only when both modifiers are held');
like($qt, qr/self\._toggle_fullscreen\(\)/, 'an unmodified F11 still fills the screen');
like($qt, qr/admin_opener\["open"\] = show_panel/, 'and the page admin icon does too');
like($panel, qr/class ControlPanel/, 'the panel is a Qt dialog');
like($panel, qr/theme\.PANEL_CSS/, 'it carries the desktop\'s shared look');
like($panel, qr/class StatusDot/, 'with painted status dots, not just coloured text');
like($panel, qr/core\.jawn_status/, 'and the shared starting/running/stopped rule');
like($theme, qr/QFrame#card/, 'the cards are rounded on the black ground');
like($theme, qr/#ffcc00/, 'with the jawn yellow as the primary accent');
like($panel, qr/Import ticket/, 'with the login ticket controls');
like($panel, qr/Start VPN/, 'the tailnet');
like($panel, qr/Start bridge/, 'the BLE bridge');
like($panel, qr/Start the BLE bridge at login/, 'the autostart setting');
like($panel, qr/update_available/, 'and the app update');
unlike($keepawake, qr/import gi|from gi\.repository/, 'the Qt keep-awake does not need PyGObject');
like($keepawake, qr/systemd-inhibit/, 'it uses logind\'s idle inhibitor');

like($qt, qr/def webkit_localstorage/, 'the shell can read the legacy WebKit localStorage store');
like($qt, qr/base = base or data_dir\(\)/, 'reading the shared XDG data root');
unlike($qt, qr/expanduser\("~\/\.local\/share"\)/, 'not a hand-built home path');
unlike($browse, qr/XDG_DATA_HOME/, 'Browse does not hand-build the XDG data path');
like($browse, qr/return os\.path\.join\(data_dir\(\), "jawnos", "browser"\)/,
	'it asks core_paths for the data root');
like($ble, qr/from \.core_paths import ble_pid_path, config_dir/,
	'the BLE daemon reads its paths from core_paths');
unlike($ble, qr/from \.core import BRIDGE_PORT, ble_pid_path, config_dir/,
	'not through the core.py facade');
for my $module ([$qt, 'the Qt shell'], [$browse, 'Browse'], [$ble, 'the BLE daemon']) {
	unlike($module->[0], qr/XDG_DATA_HOME|expanduser\("~\/\.local\/share"\)/,
		"$module->[1] does not hand-build an XDG/home data path");
}
like($qt, qr/def device_seed_js/, 'and carries the desktop device identity across');
like($qt, qr/__jawn_device_seeded/, 'seeding it once per profile');
like($qt, qr/__jawn_qt_migrated/, 'the migration is marked, so later Qt changes are kept');
like($qt, qr/background_images/, 'the layout family it copies is the one the page reads');
like($qt, qr/window_width/, 'the window geometry is restored from desktop.json');
like($qt, qr/showMaximized/, 'including maximized');
like($qt, qr/core\.save_settings/, 'and saved back on close');

# The reader, against a fixture in WebKit's shape: an ItemTable whose values
# are UTF-16LE blobs, under <base>/<app>/localstorage/https_<host>_<port>.
{
	my $tmp = tempdir(CLEANUP => 1);
	my $dir = "$tmp/base/jawnos-desktop/localstorage";
	make_path($dir);
	my $db = "$dir/https_127.0.0.1_45545.localstorage";
	my $fixture = "$tmp/fixture.py";
	open(my $fh, '>', $fixture) or die "$fixture: $!";
	print {$fh} <<'PYINNER';
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("create table ItemTable (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB NOT NULL ON CONFLICT FAIL)")
for key, value in (("layout", "desk"), ("background_images", '["one"]'), ("device_uuid", "keep-me"), ("browser_tab", "tab-1")):
    c.execute("insert into ItemTable (key, value) values (?, ?)", (key, value.encode("utf-16-le")))
c.commit()
PYINNER
	close $fh;
	system("python3", $fixture, $db) == 0 or die "fixture failed";
	my $out = `cd "$root" && PYTHONPATH=desktop python3 -c 'import json,sys; from jawnos_desktop.qt_shell import webkit_localstorage; p,d = webkit_localstorage("127.0.0.1", 45545, base=sys.argv[1]); print(json.dumps(d))' "$tmp/base" 2>&1`;
	like($out, qr/"layout": "desk"/, 'the reader returns the legacy layout key');
	like($out, qr/background_images/, 'and the background list');
	like($out, qr/"device_uuid": "keep-me"/, 'and the desktop device identity');
	unlike($out, qr/browser_tab/, 'but not the live tab id');
	my $seed = `cd "$root" && PYTHONPATH=desktop python3 -c 'import sys; from jawnos_desktop.qt_shell import device_seed_js; print(device_seed_js("127.0.0.1", 45545, base=sys.argv[1]))' "$tmp/base" 2>&1`;
	like($seed, qr/__jawn_device_seeded/, 'the seed runs only once');
	like($seed, qr/keep-me/, 'and writes the legacy device identity');
}

# The real engine, when this machine has it. A machine without the PySide6
# QtWebEngine package skips: the source pins above still run everywhere. The
# probe page is a file:// URL: a data: page is an opaque origin, so the
# QWebChannel transport is absent and bridge/ping would report false.
my $probe_dir = tempdir(CLEANUP => 1);
my $blank = "$probe_dir/blank.html";
open(my $bfh, '>', $blank) or die "$blank: $!";
print {$bfh} "<!doctype html><html><body>probe</body></html>\n";
close $bfh;
my $probe = `cd "$root" && timeout 45 xvfb-run -a env QTWEBENGINE_CHROMIUM_FLAGS='--disable-gpu --no-sandbox' python3 desktop/jawnos-qt --probe --url 'file://$blank' 2>&1`;
SKIP: {
	skip 'the Qt WebEngine package is not installed here', 7
		if $probe =~ /needs PySide6|No module named .PySide6/ || $probe !~ /qt-probe /;
	my ($line) = $probe =~ /^(qt-probe .*)$/m;
	like($line, qr/"rtc":"function"/, 'the real engine has RTCPeerConnection');
	like($line, qr/"offer":"offer"/, 'and it completes an offer on the spot');
	like($line, qr/"bridge":true/, 'the QWebChannel bridge connects');
	like($line, qr/"ping":true/, 'a message round-trips through the bridge');
	like($line, qr/"desktop":true/, 'and the page sees the desktop marker');
	like($line, qr/"gpu":"[^"]+"/,
		'and the probe names the renderer it is using');
	unlike($probe, qr/NameError|Traceback/,
		'a real (origin-checked) action does not crash the handler');
}

# The panel itself, built without a display. It reads the shared core; the
# controls are the panel's own.
my $panel_run = `cd "$root" && QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop python3 -c 'from PySide6.QtWidgets import QApplication; from jawnos_desktop.qt_panel import ControlPanel; app=QApplication([]); p=ControlPanel({"jawn_dir":"/tmp","ble_with_jawn":True},{"show_view":lambda:None,"show_log":lambda:None,"restart":lambda:None}); print("panel-ok", p.windowTitle())' 2>&1`;
SKIP: {
	skip 'the PySide6 panel cannot be built here', 1
		if $panel_run =~ /No module named .PySide6|ModuleNotFoundError/;
	like($panel_run, qr/panel-ok JawnOS\n/, 'the panel builds offscreen');
}

# The blank-page colour: the engine's own background plus the widget's palette
# and stylesheet, so a launch never flashes white. The text colour is set with
# the ground: the engine's own confirm/alert dialog is a QMessageBox parented to
# this view, so an unreadable black-on-black prompt is what a bare background
# produces (the AI-model Test button hit exactly that).
my $black = `cd "$root" && QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop python3 -c 'from PySide6.QtGui import QPalette; from jawnos_desktop.qt_shell import black_page
class P:
  def setBackgroundColor(self, c): self.c = c.name()
class V:
  def __init__(self): self.p = QPalette()
  def palette(self): return self.p
  def setPalette(self, p): self.p = p
  def setAutoFillBackground(self, on): self.fill = on
  def setStyleSheet(self, css): self.css = css
p, v = P(), V(); black_page(p, v); print(p.c, v.fill, v.css, v.p.color(QPalette.ColorRole.Window).name())' 2>&1`;
SKIP: {
	skip 'PySide6 is not installed here', 1
		if $black =~ /No module named .PySide6|ModuleNotFoundError/;
	like($black, qr/^#000000 True background-color: #000000; color: #ffffff; #000000$/m,
		'the page, view palette and stylesheet are all black, with white text');
}
my $trans = `cd "$root" && QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop python3 -c 'from jawnos_desktop.qt_shell import transparent_page
class P:
  def setBackgroundColor(self, c): self.rgba = (c.red(), c.green(), c.blue(), c.alpha())
class V:
  def setAttribute(self, a, on): self.translucent = on
  def setAutoFillBackground(self, on): self.fill = on
  def setStyleSheet(self, css): self.css = css
p, v = P(), V(); transparent_page(p, v); print(p.rgba, v.translucent, v.fill, v.css)' 2>&1`;
SKIP: {
	skip 'PySide6 is not installed here', 1
		if $trans =~ /No module named .PySide6|ModuleNotFoundError/;
	like($trans, qr/^\(0, 0, 0, 0\) True False background: transparent; color: #ffffff;$/m,
		'the host-backdrop page and view are transparent');
}
my $dialog = `cd "$root" && QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop python3 -c 'from PySide6.QtGui import QPalette; from PySide6.QtWidgets import QApplication, QWidget, QMessageBox; from jawnos_desktop.qt_shell import black_page
class P:
  def setBackgroundColor(self, c): pass
app = QApplication([])
v = QWidget(); black_page(P(), v)
box = QMessageBox(QMessageBox.Icon.Question, "Confirm", "Continue?", QMessageBox.StandardButton.Ok | QMessageBox.StandardButton.Cancel, v)
box.show(); app.processEvents()
print(box.palette().color(QPalette.ColorRole.Window).name(), box.palette().color(QPalette.ColorRole.WindowText).name(), box.palette().color(QPalette.ColorRole.ButtonText).name())' 2>&1`;
SKIP: {
	skip 'PySide6 is not installed here', 1
		if $dialog =~ /No module named .PySide6|ModuleNotFoundError/;
	like($dialog, qr/^#000000 #ffffff #ffffff$/m,
		'a dialog under the view is white text on the black ground');
}

# The dark error page: escaped inputs, the retry only for a real URL, and the
# phrase the user sees instead of Chromium's white page.
my $errtest = `cd "$root" && PYTHONPATH=desktop python3 -c 'from jawnos_desktop.errorpage import dark_page; h=dark_page("<b>x</b>", "https://h/p?q=<1>"); print("err-ok", "&lt;b&gt;" in h, "Try again" in h, "background:#000000" in h, "<title>This page cannot be displayed</title>" in h)' 2>&1`;
SKIP: {
	skip 'python3 is not installed here', 1
		if $errtest =~ /command not found|No such file/;
	like($errtest, qr/^err-ok True True True True$/m,
		'the dark page escapes, retries and names the failure');
}

# The status rule the panel and the tray share: red when down, amber while a
# start this process asked for is young, green once it answers.
my $states = `cd "$root" && PYTHONPATH=desktop python3 -c 'import time; from jawnos_desktop import core; core.clear_start_requested(); a=core.jawn_status(False); core.mark_start_requested(now=time.monotonic()-5); b=core.jawn_status(False); core.mark_start_requested(now=time.monotonic()-151); c=core.jawn_status(False); print(a, b, c, core.jawn_status(True))' 2>&1`;
like($states, qr/\('not running', 'red'\) \('starting\.\.\. \(\d+s\)', 'amber'\) \('not running', 'red'\) \('running', 'green'\)/,
	'start-up reads red -> amber (with its age) -> green');
like($core, qr/STARTING_WINDOW = 150\.0/, 'the amber window is the dashboard\'s 150 s');
like($core_process, qr/mark_start_requested\(\)/, 'a start marks the clock');
like($core_process, qr/def restart_jawn[^\n]*\n(?:.*\n)*?\s+_core\.mark_start_requested\(\)/,
	'and a restart marks it before the stop, so it never flashes red');
like($core, qr/clear_start_requested\(\)/, 'a deliberate stop clears it');

# A restart another process began (jawnosctl, scripts/restart.pl) marks no
# clock here, so a port that is down while a jawn master is alive is adopted as
# a boot: amber for the usual window, red once no master is left.
my $booting = `cd "$root" && PYTHONPATH=desktop python3 -c '
from jawnos_desktop import core
core.clear_start_requested()
core._jawn_master_pids = lambda: [1234]
core.is_held = lambda: False
a = core.jawn_booting()
b = bool(core.start_requested_at())
core.clear_start_requested()
core.is_held = lambda: True
c = core.jawn_booting()
core.clear_start_requested()
core.is_held = lambda: False
core._jawn_master_pids = lambda: []
d = core.jawn_booting()
print(a, b, c, d)
' 2>&1`;
like($booting, qr/^True True False False$/m,
	'a master alive with no deliberate stop adopts a boot another process began');
like($qt, qr/core\.jawn_booting\(\)/, 'the Qt supervisor adopts it for its tray');
like($panel, qr/core\.jawn_booting\(\)/, 'and so does the control panel');

# The self-update marker moved off the deleted GTK dashboard: a repo desktop
# tree counts only when it has the Qt shell.
my $ready = `cd "$root" && PYTHONPATH=desktop python3 -c '
import os, tempfile
from jawnos_desktop import core
d = tempfile.mkdtemp()
os.makedirs(os.path.join(d, "desktop", "jawnos_desktop"))
print(core.repo_desktop_ready({"jawn_dir": d}))
open(os.path.join(d, "desktop", "jawnos_desktop", "ui.py"), "w").close()
print(core.repo_desktop_ready({"jawn_dir": d}))
open(os.path.join(d, "desktop", "jawnos_desktop", "qt_shell.py"), "w").close()
print(core.repo_desktop_ready({"jawn_dir": d}))
' 2>&1`;
like($ready, qr/^False\nFalse\nTrue$/m,
	'the repo-desktop marker is qt_shell.py, not the deleted ui.py');

# The tray badge: one icon per tone, built and cached, distinct by colour.
my $icons = `cd "$root" && QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop python3 -c 'from PySide6.QtWidgets import QApplication; from jawnos_desktop.qt_shell import tray_icon; from jawnos_desktop import theme; app=QApplication([]); xs=[tray_icon("desktop/icons/jawnos.png", c) for c in (theme.GREEN, theme.AMBER, theme.RED)]; print("icons-ok", len(xs), xs[0] is tray_icon("desktop/icons/jawnos.png", theme.GREEN), all(not x.isNull() for x in xs))' 2>&1`;
SKIP: {
	skip 'PySide6 is not installed here', 1
		if $icons =~ /No module named .PySide6|ModuleNotFoundError/;
	like($icons, qr/^icons-ok 3 True True$/m,
		'the three state badges build and are cached per colour');
}

my $hostkit = `cd "$root" && QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop python3 -c 'from PySide6.QtCore import QUrl; from jawnos_desktop.qt_shell import _qurl_host; print(_qurl_host(QUrl("https://Example.COM:45545/x")), _qurl_host(QUrl("https://[::1]:1/")))' 2>&1`;
SKIP: {
	skip 'PySide6 is not installed here', 1
		if $hostkit =~ /No module named .PySide6|ModuleNotFoundError/;
	like($hostkit, qr/^example\.com ::1$/m,
		'the QUrl host is lower-cased and IPv6 brackets are stripped');
}

# The graphics environment: a WebKit-only switch is not copied into Chromium,
# qt.env wins over it, and the real environment always wins over both.
{
	my $tmp = tempdir(CLEANUP => 1);
	write_file("$tmp/webkit.env", "WEBKIT_DMABUF_RENDERER_FORCE_SHM=1\nLIBVA_DRIVER_NAME=i965\n");
	write_file("$tmp/qt.env", "QTWEBENGINE_CHROMIUM_FLAGS=--from-qt-env\n");
	my $out = `cd "$root" && PYTHONPATH=desktop python3 -c 'import json; from jawnos_desktop import gpu; e={"QTWEBENGINE_CHROMIUM_FLAGS":"--from-real"}; a=gpu.prepare_env(e, config_dir="$tmp", cards=[("0x8086","0x9a49")], render_nodes=["/dev/dri/renderD128"], drivers={"iHD"}); print(json.dumps([a, e]))' 2>&1`;
	like($out, qr/"--from-real --ignore-gpu-blocklist --enable-gpu-rasterization"/,
		'the real flags are kept and the GPU flags appended');
	like($out, qr/"LIBVA_DRIVER_NAME": "i965"/,
		'webkit.env\'s non-WebKit keys still reach Chromium');
	unlike($out, qr/WEBKIT_DMABUF_RENDERER_FORCE_SHM|--from-qt-env/,
		'but WebKit-only switches and a shadowed qt.env value do not');
}

# The WebRTC flag is opt-in and preserves every flag the environment already
# held: a second --disable-features= would make Chromium drop the first one.
{
	my $out = `cd "$root" && PYTHONPATH=desktop python3 -c '
import json
from jawnos_desktop import gpu

def run(env, remote_ice=False):
    gpu.prepare_env(env, config_dir="/nonexistent", cards=[("0x8086", "0x9a49")], render_nodes=["/dev/dri/renderD128"], drivers={"iHD"}, remote_ice=remote_ice)
    return env.get("QTWEBENGINE_CHROMIUM_FLAGS")

default = run({})
merged = run({"QTWEBENGINE_CHROMIUM_FLAGS": "--disable-gpu --disable-features=Foo,Bar"}, remote_ice=True)
plain = run({}, remote_ice=True)
first = gpu.without_mdns_hiding("--disable-features=Foo")
again = gpu.without_mdns_hiding(first)
print(json.dumps({
    "default": default,
    "merged": merged,
    "plain": plain,
    "again": again,
    "idempotent": first == again,
    "one_switch": merged.count("--disable-features=") == 1,
}))
' 2>&1`;
	like($out, qr/"default": "--ignore-gpu-blocklist --enable-gpu-rasterization"/,
		'without remote_ice the Chromium flags are unchanged');
	like($out, qr/"merged": "--disable-gpu --disable-features=Foo,Bar,WebRtcHideLocalIpsWithMdns"/,
		'an existing feature list keeps every name and gains the mDNS one');
	like($out, qr/"one_switch": true/, 'and there is only one --disable-features switch');
	like($out, qr/"plain": "--ignore-gpu-blocklist --enable-gpu-rasterization --disable-features=WebRtcHideLocalIpsWithMdns"/,
		'otherwise the feature gets its own switch after the GPU flags');
	like($out, qr/"again": "--disable-features=Foo,WebRtcHideLocalIpsWithMdns"/, 'the merge keeps the first name');
	like($out, qr/"idempotent": true/, 'and a second call changes nothing');
}

# The vendor matrix, without the hardware: cards, render nodes and installed
# VA-API drivers are injected. A real card with a render node keeps Chromium's
# GPU path; a virtual display GPU or a machine with no render node gets the
# software path instead of a failing GPU process.
{
	my $matrix = `cd "$root" && PYTHONPATH=desktop python3 -c '
import json
from jawnos_desktop import gpu
cases = {
    "intel": ([("0x8086", "0x1912")], ["/dev/dri/renderD128"], {"iHD", "i965"}, {}),
    "intel_i965": ([("0x8086", "0x1912")], ["/dev/dri/renderD128"], {"i965"}, {}),
    "intel_no_driver": ([("0x8086", "0x1912")], ["/dev/dri/renderD128"], set(), {}),
    "amd": ([("0x1002", "0x73ff")], ["/dev/dri/renderD128"], {"radeonsi"}, {}),
    "amd_no_driver": ([("0x1002", "0x73ff")], ["/dev/dri/renderD128"], set(), {}),
    "nvidia": ([("0x10de", "0x1c82")], ["/dev/dri/renderD128"], {"nvidia"}, {}),
    "nvidia_no_driver": ([("0x10de", "0x1c82")], ["/dev/dri/renderD128"], set(), {}),
    "virtio": ([("0x1af4", "0x1050")], ["/dev/dri/renderD128"], set(), {}),
    "bochs": ([("0x1234", "0x1111")], ["/dev/dri/renderD128"], set(), {}),
    "vmware": ([("0x15ad", "0x0405")], ["/dev/dri/renderD128"], set(), {}),
    "vbox": ([("0x80ee", "0xbeef")], ["/dev/dri/renderD128"], set(), {}),
    "qxl": ([("0x1b36", "0x0100")], ["/dev/dri/renderD128"], set(), {}),
    "no_node": ([("0x8086", "0x1912")], [], {"iHD"}, {}),
    "force_virtual": ([("0x1af4", "0x1050")], ["/dev/dri/renderD128"], set(), {"JAWNOS_GPU": "1"}),
    "intel_modern": ([("0x8086", "0x9a49")], ["/dev/dri/renderD128"], {"iHD"}, {}),
    "intel_forced": ([("0x8086", "0x1912")], ["/dev/dri/renderD128"], {"iHD"}, {"JAWNOS_GPU": "1"}),
    "intel_auto": ([("0x8086", "0x1912")], ["/dev/dri/renderD128"], {"iHD"}, {"JAWNOS_GPU": "auto"}),
    "hybrid": ([("0x8086", "0x1912"), ("0x1002", "0x73ff")], ["/dev/dri/renderD128"], {"iHD", "radeonsi"}, {}),
    "gpu_zero": ([("0x8086", "0x1912")], ["/dev/dri/renderD128"], {"iHD"}, {"JAWNOS_GPU": "0"}),
    "disable_gpu": ([("0x8086", "0x1912")], ["/dev/dri/renderD128"], {"iHD"}, {"QTWEBENGINE_CHROMIUM_FLAGS": "--disable-gpu --from-real"}),
    "real_driver": ([("0x8086", "0x1912")], ["/dev/dri/renderD128"], {"iHD"}, {"LIBVA_DRIVER_NAME": "i965"}),
    "unknown": ([("0x9999", "0x0001")], ["/dev/dri/renderD128"], {"iHD"}, {}),
    "no_sysfs": ([], ["/dev/dri/renderD128"], set(), {}),
}
out = {}
for name, (cards, nodes, drivers, env) in cases.items():
    e = dict(env)
    gpu.prepare_env(e, config_dir="/nonexistent", cards=cards, render_nodes=nodes, drivers=drivers)
    out[name] = [e.get("LIBVA_DRIVER_NAME"), e.get("QTWEBENGINE_CHROMIUM_FLAGS")]
print(json.dumps(out))
' 2>&1`;
	like($matrix, qr/"intel": \["iHD", "--disable-gpu --disable-gpu-compositing --use-gl=angle --use-angle=swiftshader --enable-unsafe-swiftshader"\]/,
		'a weak integrated Intel (Skylake HD 530, the Table) picks iHD decode but the software path');
	like($matrix, qr/"intel_i965": \["i965", "--disable-gpu --disable-gpu-compositing --use-gl=angle --use-angle=swiftshader --enable-unsafe-swiftshader"\]/,
		'older Intel falls back to i965, still software-rendered');
	like($matrix, qr/"intel_no_driver": \[null, "--disable-gpu --disable-gpu-compositing --use-gl=angle --use-angle=swiftshader --enable-unsafe-swiftshader"\]/,
		'with no Intel VA driver the variable is left unset');
	like($matrix, qr/"intel_modern": \["iHD", "--ignore-gpu-blocklist --enable-gpu-rasterization"\]/,
		'a modern integrated Intel (Iris Xe) keeps the GPU path');
	like($matrix, qr/"intel_forced": \["iHD", "--ignore-gpu-blocklist --enable-gpu-rasterization"\]/,
		'JAWNOS_GPU=1 forces the GPU path even on a weak integrated Intel');
	like($matrix, qr/"intel_auto": \["iHD", "--disable-gpu --disable-gpu-compositing --use-gl=angle --use-angle=swiftshader --enable-unsafe-swiftshader"\]/,
		'JAWNOS_GPU=auto is the heuristic, not a force');
	like($matrix, qr/"hybrid": \["iHD", "--ignore-gpu-blocklist/,
		'a discrete card beside a weak Intel keeps the GPU path');
	like($matrix, qr/"amd": \["radeonsi", "--ignore-gpu-blocklist/,
		'AMD uses Mesa radeonsi');
	like($matrix, qr/"amd_no_driver": \[null, "--ignore-gpu-blocklist/,
		'and AMD without radeonsi_drv_video.so is not named');
	like($matrix, qr/"nvidia": \["nvidia", "--ignore-gpu-blocklist/,
		'NVIDIA uses libva-nvidia-driver');
	like($matrix, qr/"nvidia_no_driver": \[null, "--ignore-gpu-blocklist/,
		'and nouveau (no shim) is left unset');
	for my $virt (qw(virtio bochs vmware vbox qxl)) {
		like($matrix, qr/"$virt": \[null, "--disable-gpu --disable-gpu-compositing --use-gl=angle --use-angle=swiftshader --enable-unsafe-swiftshader"\]/,
			"a virtual $virt GPU gets the software path, not a failing GPU process");
	}
	like($matrix, qr/"no_node": \[null, "--disable-gpu --disable-gpu-compositing --use-gl=angle --use-angle=swiftshader --enable-unsafe-swiftshader"\]/,
		'no render node means software rendering');
	like($matrix, qr/"force_virtual": \[null, "--ignore-gpu-blocklist/,
		'JAWNOS_GPU=1 forces the GPU path even on a virtual card');
	like($matrix, qr/"gpu_zero": \["iHD", "--disable-gpu --disable-gpu-compositing --use-gl=angle --use-angle=swiftshader --enable-unsafe-swiftshader"\]/,
		'JAWNOS_GPU=0 asks for software rendering');
	like($matrix, qr/"disable_gpu": \["iHD", "--disable-gpu --from-real"\]/,
		'an existing --disable-gpu is never touched');
	like($matrix, qr/"real_driver": \["i965", "--disable-gpu --disable-gpu-compositing --use-gl=angle --use-angle=swiftshader --enable-unsafe-swiftshader"\]/,
		'a driver chosen by the real environment wins over auto-detection');
	like($matrix, qr/"unknown": \[null, "--ignore-gpu-blocklist/,
		'an unknown vendor is not guessed, but keeps the GPU path');
	like($matrix, qr/"no_sysfs": \[null, "--ignore-gpu-blocklist/,
		'a render node without sysfs still keeps the GPU path');
}

# Coasting, measured in the engine the shell embeds. A synthetic wheel event
# scrolls nothing by itself, so every pixel here is the shim's: a burst of small
# deltas must keep the box moving after they stop, and a single mouse-wheel
# notch must not. Skipped where the engine or a display server is missing; the
# static checks above still cover the shim's shape.
SKIP: {
	my $xvfb = `command -v xvfb-run 2>/dev/null`;
	chomp $xvfb;
	my $qt_here = `cd "$root" && PYTHONPATH=desktop python3 -c 'import PySide6.QtWebEngineWidgets' 2>&1`;
	skip 'needs xvfb-run and PySide6 with Qt WebEngine', 2
		if !$xvfb || $qt_here =~ /ModuleNotFoundError|No module named/;
	my $tmp = tempdir(CLEANUP => 1);
	my $script = "$tmp/coast.py";
	open(my $fh, '>', $script) or die "$script: $!";
	print $fh <<'PY';
import json, os, time
from PySide6.QtCore import QTimer
from PySide6.QtWidgets import QApplication
from PySide6.QtWebEngineWidgets import QWebEngineView
from jawnos_desktop.qt_shell import _MOMENTUM_JS

PAGE = """<!doctype html><html><body style="margin:0">
<div id="box" style="height:200px;overflow-y:auto"><div style="height:4000px"></div></div>
<script>%s</script>
<script>
window.__samples = null;
window.__run = function (kind) {
  var box = document.getElementById('box');
  box.scrollTop = 0;
  var t0 = performance.now(), samples = [];
  function rec() {
    var t = performance.now() - t0;
    samples.push([Math.round(t), Math.round(box.scrollTop)]);
    if (t < 1500) { requestAnimationFrame(rec); } else { window.__samples = samples; }
  }
  requestAnimationFrame(rec);
  var count = kind === 'flick' ? 12 : 1;
  var delta = kind === 'flick' ? 8 : 100;
  // Paced by the clock, not by setTimeout: a busy first paint coalesces the
  // timer callbacks, the burst then arrives with no span, and the shim has no
  // velocity to carry (correctly). Spin instead, so the gap is real.
  for (var k = 0; k < count; k++) {
    box.dispatchEvent(new WheelEvent('wheel', {
      deltaY: delta, bubbles: true, cancelable: true
    }));
    var until = performance.now() + 12;
    while (performance.now() < until) {}
  }
};
</script></body></html>""" % _MOMENTUM_JS

queue = ['flick', 'notch']
results = {}

app = QApplication([])
view = QWebEngineView()
view.resize(400, 300)
view.show()
page = view.page()
page.setHtml(PAGE, 'data:text/html,,')


def start_next():
    if not queue:
        report()
        return
    kind = queue.pop(0)
    page.runJavaScript('window.__samples = null; window.__run(%s)' % json.dumps(kind))
    poll(kind, time.time() + 8)


def poll(kind, deadline):
    def got(value):
        text = str(value or '')
        if text:
            try:
                results[kind] = json.loads(text)
            except ValueError:
                results[kind] = []
            QTimer.singleShot(150, start_next)
        elif time.time() > deadline:
            results[kind] = []
            start_next()
        else:
            QTimer.singleShot(100, lambda: poll(kind, deadline))
    page.runJavaScript("window.__samples ? JSON.stringify(window.__samples) : ''", got)


def report():
    for kind in ('flick', 'notch'):
        samples = results.get(kind) or []
        print('%s: final=%s' % (kind, samples[-1][1] if samples else -1), flush=True)
    os._exit(0)


page.loadFinished.connect(lambda ok: QTimer.singleShot(500, start_next))
QTimer.singleShot(60000, report)
app.exec()
PY
	close $fh;
	my $out;
	my ($flick, $notch);
	# A busy first paint can coalesce the synthetic burst. The shim then has no
	# velocity to carry - the right answer for that input, not a broken one - and
	# the suite's own job count decides the result. Retry the whole measurement a
	# couple of times and judge the first run that actually recorded motion,
	# with that run's own notch sample.
	for my $attempt (1 .. 3) {
		$out = `cd "$root" && PYTHONPATH=desktop QTWEBENGINE_CHROMIUM_FLAGS="--disable-gpu --no-sandbox" timeout 120 xvfb-run -a python3 -u "$script" 2>&1`;
		my %got = ($out =~ /^(flick|notch): final=([\d.]+)/mg);
		$flick = $got{flick};
		$notch = $got{notch};
		last if defined $flick && $flick > 60;
		select(undef, undef, undef, 1) if $attempt < 3;
	}
	cmp_ok($flick // 0, '>', 60,
		'a flick keeps the container moving after the wheel stops')
		or diag(substr($out // '', 0, 600));
	is($notch // -1, 0, 'a single wheel notch does not coast');
}

# --- the screen list a panel can show ---------------------------------------
{
	my $dir = tempdir(CLEANUP => 1);
	my $py = "$dir/screen.py";
	write_file($py, <<'SCREEN');
from PySide6.QtCore import QUrl
from jawnos_desktop.qt_shell import _allow_screen_capture

class Signal:
    def __init__(self):
        self.callback = None
    def connect(self, callback):
        self.callback = callback

class Settings:
    def setAttribute(self, *args):
        return None

class Model:
    def __init__(self, names):
        self.names = names
    def rowCount(self):
        return len(self.names)
    def index(self, row, column):
        return (row, column)
    def data(self, item, role):
        return self.names[item[0]]

class Request:
    def __init__(self):
        self.selected = None
        self.cancelled = False
        self.screens = Model(['Entire screen', 'Built-in display'])
        self.windows = Model(['JawnOS', 'Editor'])
    def screensModel(self):
        return self.screens
    def windowsModel(self):
        return self.windows
    def selectScreen(self, item):
        self.selected = ('screen', item)
    def selectWindow(self, item):
        self.selected = ('window', item)
    def cancel(self):
        self.cancelled = True

class Page:
    def __init__(self, url):
        self._url = QUrl(url)
        self._settings = Settings()
        self.js = []
        self._jawn_screen_mode = ''
        self._jawn_screen_want = ''
        self._jawn_screen_want_name = ''
        self.desktopMediaRequested = Signal()
    def settings(self):
        return self._settings
    def url(self):
        return self._url
    def runJavaScript(self, script):
        self.js.append(script)

page = Page('https://127.0.0.1:3001/manager')
_allow_screen_capture(page, {}, {'127.0.0.1'})

page._jawn_screen_mode = 'list'
listing = Request()
page.desktopMediaRequested.callback(listing)
print('list-selected', listing.selected)
print('list-cancelled', listing.cancelled)
joined = ' '.join(page.js)
print('list-sources', 'Entire screen' in joined and 'JawnOS' in joined)
print('list-js', 'window.jawnosScreenSources' in joined)

page._jawn_screen_mode = 'capture'
page._jawn_screen_want = 'window:0'
capture = Request()
page.desktopMediaRequested.callback(capture)
print('capture-selected', capture.selected)

# A remote recorder's list is its own, so a row index there can point at a
# different screen. The name the person chose wins over the index.
page._jawn_screen_mode = 'capture'
page._jawn_screen_want = 'screen:0'
page._jawn_screen_want_name = 'JawnOS'
named = Request()
page.desktopMediaRequested.callback(named)
print('named-selected', named.selected)
print('named-cleared', page._jawn_screen_want_name == '')

page._jawn_screen_mode = 'capture'
page._jawn_screen_want = 'screen:1'
page._jawn_screen_want_name = 'Gone elsewhere'
missing = Request()
page.desktopMediaRequested.callback(missing)
print('missing-selected', missing.selected)

page._jawn_screen_mode = ''
auto = Request()
page.desktopMediaRequested.callback(auto)
print('auto-selected', auto.selected)

page._url = QUrl('https://example.com/')
public = Request()
page.desktopMediaRequested.callback(public)
print('public-cancelled', public.cancelled)
SCREEN
	my $out = `cd "$root" && QT_QPA_PLATFORM=offscreen PYTHONPATH=desktop timeout 30 python3 "$py" 2>&1`;
	SKIP: {
		skip 'PySide6 is not installed here', 11
			if $out =~ /No module named .PySide6|ModuleNotFoundError/;
		like($out, qr/^list-selected None$/m,
			'a list request waits instead of choosing');
		like($out, qr/^list-cancelled False$/m, 'and is not cancelled');
		like($out, qr/^list-sources True$/m,
			'the page receives the screens and windows');
		like($out, qr/^list-js True$/m, 'through jawnosScreenSources');
		like($out, qr/^capture-selected \('window', \(0, 0\)\)$/m,
			'a named row is the one captured');
		like($out, qr/^named-selected \('window', \(0, 0\)\)$/m,
			'a stale row index loses to the chosen name');
		like($out, qr/^named-cleared True$/m,
			'and the name is spent once the capture is made');
		like($out, qr/^missing-selected \('screen', \(1, 0\)\)$/m,
			'a name absent from this machine falls back to the row index');
		like($out, qr/^auto-selected \('screen', \(0, 0\)\)$/m,
			'an unnamed request keeps the first screen');
		like($out, qr/^public-cancelled True$/m,
			'a public origin is still cancelled');
	}
}

done_testing();
