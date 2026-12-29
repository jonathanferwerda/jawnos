#!/usr/bin/perl
# tests-for: desktop/jawnos_desktop/engine.py desktop/jawnos_desktop/gtk_shell.py desktop/jawnos_desktop/gtk_panel.py desktop/jawnos_desktop/qt_panel.py desktop/jawnos_desktop/qt_shell.py desktop/jawnos_desktop/bridge.py desktop/jawnos_desktop/core.py desktop/jawnos_desktop/trust.py public/js/manager/screening.js public/js/manager/screen_sources.js public/js/music.js public/js/manager/junderground/01_junderground_iife.js engine/crates/jawn-video-core/src/screen.rs engine/crates/jawn-video/src/bin/jawn_video.rs engine/crates/jawn-video/src/remote.rs engine/crates/jawn-video/src/remote_session.rs engine/crates/jawn-video/src/remote_chunk.rs engine/crates/jawn-video/src/remote_turn.rs engine/crates/jawn-video/src/serve.rs lib/JawnOS/Video/Engine.pm lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Routes/manager_misc2.pm scripts/jawnos_deps.pl
# covers:    the desktop's engines: the engine registry (jawn-web default when
#            its staged host answers, Qt then WebKitGTK the legacy fallback,
#            webkit opt-in, the own jawn-web choice, ladybird deferred by name), the saved setting both
#            panels write and the launcher reads, the capability record the
#            shells publish and the GTK shell probes, the Qt sidecar a no-RTC
#            engine spawns for Connect me, the virtual-screen fallback in the
#            page, and the video engine's capture source and v4l2 sink.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);

my $root = "$FindBin::Bin/..";
my $engine = read_file("$root/desktop/jawnos_desktop/engine.py");
my $gtk_shell = read_file("$root/desktop/jawnos_desktop/gtk_shell.py");
my $gtk_panel = read_file("$root/desktop/jawnos_desktop/gtk_panel.py");
my $qt_panel = read_file("$root/desktop/jawnos_desktop/qt_panel.py");
my $qt_shell = read_file("$root/desktop/jawnos_desktop/qt_shell.py");
my $bridge = read_file("$root/desktop/jawnos_desktop/bridge.py");
my $core = read_file("$root/desktop/jawnos_desktop/core.py");
my $trust = read_file("$root/desktop/jawnos_desktop/trust.py");
my $screening = read_file("$root/public/js/manager/screening.js");
my $picker = read_file("$root/public/js/manager/screen_sources.js");
my $jg = read_file("$root/public/js/manager/junderground/01_junderground_iife.js");
my $screen_rs = read_file("$root/engine/crates/jawn-video-core/src/screen.rs");
my $video_bin = read_file("$root/engine/crates/jawn-video/src/bin/jawn_video.rs");
my $deps = read_file("$root/scripts/jawnos_deps.pl");

# --- the registry ------------------------------------------------------------
like($engine, qr/ENGINES = \("qt", "webkit", "jawn-web"\)/, 'qt, webkit and the own jawn-web are the engines');
like($engine, qr/DEFERRED = \("ladybird",\)/, 'ladybird is reserved and deferred, not offered');
like($engine, qr/def webkit_available/, 'WebKitGTK availability is probed, like Qt');
like($engine, qr/def jawn_web_host/, 'the staged jawn-web host is looked up, not assumed');
like($engine, qr/def probe_jawn_web/, 'its availability and JS backends are probed from the host');
like($engine, qr/JAWN_WEB_HINT/, 'an unbuilt host names the build command');
like($engine, qr/gi\.require_version\("WebKit2", "4\.1"\)/, 'the probe asks for the 4.1 typelib');
like($engine, qr/window\.JawnDesktop\.engine/, 'the caps record is published to the page');
like($engine, qr/def relaunch_argv/, 'a restart after an engine change drops the old --engine flag');
like($engine, qr/DISPLAY_NAME = "Jawnternet"/, 'the own engine display name is Jawnternet (job 649)');
like($engine, qr/"jawn-web": DISPLAY_NAME/, 'while its stored id stays jawn-web (settings and flags unchanged)');
like($engine, qr/def engine_label/, 'one label registry serves both panels and the hints');
like($engine, qr/"jawnternet"/, 'jawnternet is accepted as an alias spelling of jawn-web');
like($engine, qr/def desktop_launcher/, 'the sidecar launcher resolves this install entry');

my $caps = `cd "$root" && PYTHONPATH=desktop python3 -c 'from jawnos_desktop import engine; print(engine.declared_capabilities("qt")["rtc"], engine.declared_capabilities("webkit")["rtc"], engine.declared_capabilities("webkit")["displayCapture"], engine.normalize("gtk"), engine.available("ladybird")[0], engine.relaunch_argv(["--engine", "qt", "--webview"]))' 2>&1`;
like($caps, qr/^True False True webkit False \['--webview'\]$/m, 'Qt declares RTC, WebKitGTK the measured no-RTC floor with display capture');
like($caps, qr/^True False True webkit False/m, 'the gtk spelling means webkit and ladybird is unavailable by name');
my $jw_caps = `cd "$root" && PYTHONPATH=desktop python3 -c 'from jawnos_desktop import engine; c=engine.declared_capabilities("jawn-web"); print(c["kind"], c["rtc"], c["bridge"], engine.normalize("jawnweb"), engine.engine_label("jawn-web"), engine.normalize("jawnternet"))' 2>&1`;
like($jw_caps, qr/^jawn-web False True jawn-web Jawnternet jawn-web\s*$/m, 'jawn-web declares an honest floor, normalizes its spellings and displays as Jawnternet');

# --- the saved setting --------------------------------------------------------
my $home = tempdir(CLEANUP => 1);
my $cfg = "$home/.config/jawnos";
make_path($cfg);
write_file("$cfg/desktop.json", '{"engine": "webkit", "bogus_key": 1}');
# A hosted runner exports XDG_CONFIG_HOME=$HOME/.config, which would win over
# this temp HOME; pin every XDG directory to the fixture.
my $loaded = `cd "$root" && HOME="$home" XDG_CONFIG_HOME="$home/.config" XDG_STATE_HOME="$home/.local/state" XDG_DATA_HOME="$home/.local/share" PYTHONPATH=desktop python3 -c '
from jawnos_desktop import core
s = core.load_settings()
print(s.get("engine"), "bogus_key" in s)
' 2>&1`;
like($loaded, qr/^webkit False\s*$/m,
	'the saved engine survives a settings round-trip (and unknown keys still drop)');
like($core, qr/"engine": ""/, 'the default setting is empty so the launcher resolves the flipped default');
like($engine, qr/if available\(FLIPPED_DEFAULT\)\[0\]:\s+return FLIPPED_DEFAULT/s,
	'auto resolves the flipped jawn-web default when its staged host answers');
like($engine, qr/def legacy_default_engine/, 'the legacy Qt then WebKitGTK chain stays the fallback and rollback');

# --- both panels offer the choice and restart into it -------------------------
like($qt_panel, qr/QComboBox/, 'the Qt panel has an engine selector');
like($qt_panel, qr/WebKitGTK/, 'worded in the on-screen words');
like($qt_panel, qr/addItem\(engines\.engine_label\(value\), value\)/, 'the Qt panel offers the own engine as Jawnternet, saving the jawn-web id');
unlike($qt_panel, qr/jawn-web \(own engine\)/, 'and no longer shows the technical name in the dropdown');
like($qt_panel, qr/_save_settings_clicked/, 'saving an engine change asks about restarting');
like($qt_panel, qr/engines\.not_ready\(choice\)/, 'the Qt panel marks jawn-web not ready yet');
like($qt_panel, qr/QMessageBox\.information\(\s*self, "View engine", engines\.NOT_READY_MESSAGE\)/s,
	'saving jawn-web alerts "not ready yet"');
like($qt_panel, qr/engines\.revert_engine\(\s*self\.settings\.get\("engine"\), self\._running_engine\)/s,
	'and reverts to the previously saved engine');
like($qt_shell, qr/"engine": "qt"/, 'the Qt shell tells its panel which engine is running');
like($gtk_panel, qr/engine_combo/, 'the GTK panel has the same selector');
like($gtk_panel, qr/engine_combo\.append\(value, engines\.engine_label\(value\)\)/, 'and offers Jawnternet by the same label registry too');
like($gtk_panel, qr/engines\.not_ready\(choice\)/, 'the GTK panel marks jawn-web not ready yet');
like($gtk_panel, qr/text=engines\.NOT_READY_MESSAGE/, 'saving jawn-web alerts "not ready yet"');
like($gtk_panel, qr/engines\.revert_engine\(\s*self\.settings\.get\("engine"\), self\._running_engine\)/s,
	'and reverts to the previously saved engine');
like($gtk_panel, qr/_restart_self/, 'and restarts into the choice');
like($gtk_panel, qr/relaunch_argv/, 'dropping a pinned --engine flag on the way');
like($gtk_panel, qr/from \. import gtk_shell/, 'the GTK panel embeds the GTK shell view');
unlike($gtk_panel, qr/from \. import webview\b/, 'under the new module name, not the deleted one');

# --- the GTK dashboard reads the shared status rule ---------------------------
# The tray badge must read orange while a restart is in flight and red when
# stopped, exactly like the Qt tray: both panels share core.jawn_status, and a
# GTK version restart paints amber before its probe blocks (it used to keep a
# private start clock, so only its own buttons ever showed amber).
like($gtk_panel, qr/core\.jawn_status\(/,
	'the GTK dashboard follows the shared starting/running/stopped rule');
like($gtk_panel, qr/_TONES = \{"green": GREEN_RGB, "amber": AMBER_RGB, "red": RED_RGB, "dim": DIM_RGB\}/,
	'looking its tones up in the same greens/ambers/reds');
unlike($gtk_panel, qr/start_requested_at/, 'with no private copy of the start clock');
like($gtk_panel, qr/core\.jawn_status\(False if self\._restarting else jawn_up\)/,
	'a restart in flight reads as down even while the old master still answers');
like($gtk_panel, qr/def _restart_all\(self\)/,
	'holding that restart flag across the whole call');
like($gtk_panel, qr/self\._restarting = True\s*\n\s*core\.mark_start_requested\(\)\s*\n\s*GLib\.idle_add\(self\._render, False, ble, tail\)/,
	'and painting amber before a version restart blocks its probe');
like($gtk_panel, qr/_safe_tray_apply\(self, colour\)/,
	'so the tray badge mirrors the same colour');
like($gtk_panel, qr/def _display_is_wayland\(\):/, 'the GTK panel detects Wayland');
like($gtk_panel, qr/def _make_wayland_tray\(window\):/,
	'and hosts its tray dot and menu as layer-shell surfaces');
like($gtk_panel, qr/set_namespace\(win, "jawnos-tray"\)/, 'the tray dot surface');
like($gtk_panel, qr/set_namespace\(menu, "jawnos-tray-menu"\)/, 'and its menu surface');
like($gtk_panel, qr/if _display_is_wayland\(\):\n\s+return _make_wayland_tray\(window\)/,
	'with the X11 StatusIcon/AppIndicator path left to X11');
like($gtk_panel, qr/core\.jawn_booting\(\)/,
	'and adopts a restart another process began');
like($gtk_panel, qr/show_web=not args\.panel or args\.webview or bool\(args\.url\)/,
	'the GTK window opens on the JawnOS view, as the Qt shell does');
like($gtk_panel, qr/help="open the control panel \(the default view is JawnOS\)"/,
	'with --panel for the control panel');
like($gtk_panel, qr/help="do not start jawn when it is down"/,
	'and --no-start leaves a down tree alone, as in Qt');
like($gtk_panel, qr/start_now=not args\.url and not args\.no_start/,
	'the launch starts jawn when it is down, like the Qt shell');
like($gtk_panel, qr/if start_now and not jawn:\s*\n(?:\s*#[^\n]*\n)*\s*core\.start_all/,
	'from the first tick, before the status is painted');

# --- a moved version is the page's own to take -------------------------------
# The panel used to reload the embedded view whenever VERSION on disk moved,
# including landings that never touched the client. The Qt shell deliberately
# leaves it to the page's revision handler; the GTK panel now does the same, so
# the press-to-update note (and the IDE's Detach) decide.
like($gtk_panel, qr/A moved version is the page's own to take/,
	'the GTK panel leaves a moved version to the page');
like($gtk_panel, qr/if disk_version and disk_version != self\._view_version:\n\s*self\._view_version = disk_version\n(?!\s*GLib\.idle_add\(self\._reload_web_view\))/,
	'it records the version instead of reloading the view');

# A version-mismatch restart is the page's to follow as well: the socket
# reconnects and the revision handler offers the press-to-update note, so a
# person who asked to stay on a build is not taken away. Only a start from a
# down tree (no page to follow) reloads the view.
like($gtk_panel, qr/The page's own revision handler follows the new/,
	'the version restart leaves the view to the page');
my @view_reloads = ($gtk_panel =~ /GLib\.timeout_add_seconds\(6, self\._reload_web_view\)/g);
is(scalar(@view_reloads), 1,
	'one scheduled view reload remains, and only for a start from a down tree');

# --- the GTK shell ------------------------------------------------------------
like($gtk_shell, qr/require_version\("WebKit2", "4\.1"\)/, 'the view loads WebKitGTK 4.1');
like($gtk_shell, qr/jawnos_desktop_app/, 'the GTK page is marked pill-only');
like($gtk_shell, qr/enable-webrtc/, 'and asks the build for WebRTC where it has it');
like($gtk_shell, qr/_probe_caps/, 'then probes the loaded page for what the build carries');
like($gtk_shell, qr/evaluate_javascript_finish/, 'reading the probe answer back');
like($gtk_shell, qr/rtc_sidecar/, 'and answers a no-RTC page with the sidecar');
like($gtk_shell, qr/bridge\.sidecar_argv/, 'spawning this install Qt entry');
like($gtk_shell, qr/trust\.pem_trusted/, 'TLS errors go through the house trust anchors');
like($gtk_shell, qr/def probe_main/, 'and --probe measures a build before anyone chooses it');
like($gtk_shell, qr/webkit-probe /, 'in the qt-probe shape');
like($trust, qr/def pem_trusted/, 'the PEM trust answer lives in trust.py, shared by both shells');
like($gtk_shell, qr/trust\.set_tree\(settings\.get\("jawn_dir"\)\)/,
	'and the GTK shell records its tree anchors before any page loads');
like($gtk_shell, qr/def _is_intel_x11/, 'the GTK shell detects an Intel X11 display');
like($gtk_shell, qr/GST_PLUGIN_FEATURE_RANK/, 'and demotes the VA-API H.264 decoder that corrupts the picture');
like($gtk_shell, qr/vah264dec:0/, 'to software avdec_h264 while compositing stays on the GPU');

# --- the sidecar, page to host to Qt window -----------------------------------
like($bridge, qr/def sidecar_argv/, 'the sidecar command is built beside Browse launcher');
like($bridge, qr/"--engine", "qt", "--call"/, 'as this entry with --engine qt --call');
like($screening, qr/action: 'rtc_sidecar'/, 'Connect me asks for the sidecar where RTC is absent');
like($screening, qr/window\.jawnosConnectMe = function/, 'and exposes the hook the sidecar window calls');
like($screening, qr/if \(jawnScreenRtc\.pc\) \{ return; \}/, 'guarded so a refire cannot toggle a live call off');
like($qt_shell, qr/"--call"/, 'the Qt shell takes --call');
like($qt_shell, qr/_CALL_JOIN_JS/, 'and joins from the page hook once loaded');
like($qt_shell, qr/jawnosConnectMe/, 'by that name');

# --- the virtual screen fallback ----------------------------------------------
like($picker, qr/virtualDevice/, 'the picker looks for the engine virtual screen device');
like($picker, qr/deviceId: \{ exact:/, 'and captures it by exact device id through getUserMedia');
like($picker, qr/__jawnosVirtualScreen/, 'caching the answer for synchronous source lists');
like($jg, qr/__jawnosVirtualScreen/, 'junderground offers Screen from it too');
like($jg, qr/JawnScreen\.capture\('screen:virtual'\)/, 'and captures through the picker');

# --- the video engine half -----------------------------------------------------
like($screen_rs, qr/pub struct GrimScreenSource/, 'the capture source is a Source in jawn-video');
like($screen_rs, qr/pub struct V4l2Sink/, 'and the virtual camera is a Sink beside BroadcastSink');
like($screen_rs, qr/pub fn v4l2_arguments/, 'with a pure, testable ffmpeg argument list');
like($screen_rs, qr/does not exist \(load the v4l2loopback module first\)/,
	'a missing device is refused before ffmpeg spawns');
like($video_bin, qr/"screen" => options\.screen = true/, 'the screen subcommand is wired in the bin');
like($deps, qr/sub have_webkitgtk/, 'the dependency checker probes the opt-in engine');

# --- review fixes: the certificate property names, per-load probing ----------
like($gtk_shell, qr/certificate-pem/, 'the TLS handler asks GTlsCertificate for certificate-pem (there is no "pem" property)');
like($trust, qr/def der_trusted/, 'and trust.py answers DER digests too');

my $cert_home = tempdir(CLEANUP => 1);
make_path("$cert_home/server");
system("openssl req -x509 -newkey rsa:2048 -keyout /dev/null -out $cert_home/server/fullchain.pem -days 1 -nodes -subj /CN=engine-test >/dev/null 2>&1");
SKIP: {
	skip 'openssl is not available to mint a test certificate', 1
		unless -s "$cert_home/server/fullchain.pem";
	my $trust_probe = `cd "$root" && PYTHONPATH=desktop python3 -c 'import sys, base64, re; sys.path.insert(0, "desktop"); from jawnos_desktop import trust; trust.set_tree(sys.argv[1]); pem = open(sys.argv[1] + "/server/fullchain.pem").read(); der = base64.b64decode("".join(re.search(r"BEGIN CERTIFICATE-----(.*?)-----END", pem, re.S).group(1).split())); print(trust.pem_trusted(pem), trust.der_trusted(der), trust.pem_trusted("junk"), trust.der_trusted(b"junk"))' "$cert_home" 2>&1`;
	like($trust_probe, qr/^True True False False\s*$/m,
		'both trust answers accept this install leaf and refuse junk');
}
like($gtk_shell, qr/LoadEvent\.STARTED/,
	'a new document re-arms the caps probe (the injected record is the declared floor)');
like($picker, qr/if \(!found\) \{ virtualDevicePromise = null; \}/,
	'a virtual-device miss is retried, not cached forever');
my $eqform = `cd "$root" && python3 -c 'import runpy; m=runpy.run_path("desktop/jawnos-desktop"); print(m["_engine"](["--engine=webkit", "--webview"]))' 2>&1`;
like($eqform, qr/\('webkit', \['--webview'\]\)/, 'the launcher parses --engine=<name> too');
my $jw_engine = `cd "$root" && python3 -c 'import runpy; m=runpy.run_path("desktop/jawnos-desktop"); print(m["choose_engine"]("jawn-web"), m["choose_engine"]("jawnweb"), m["choose_engine"]("jawnternet"), m["choose_engine"]("auto") in ("qt", "webkit", "jawn-web"))' 2>&1`;
like($jw_engine, qr/^jawn-web jawn-web jawn-web True\s*$/m, 'the launcher accepts jawn-web, jawnweb and the Jawnternet alias (and auto resolves to a real engine, jawn-web once its host answers)');

# --- the mesh-call sidecar ----------------------------------------------------
like($jg, qr/function jgSidecarMesh\(handle, room\)/, 'the mesh asks for a sidecar where RTC is absent');
like($jg, qr/kind: 'mesh'/, 'as a JSON spec the Qt hook can dispatch on');
like($jg, qr/window\.jawnosJoinCall = function/, 'and the sidecar window joins by that hook');
like($jg, qr/jgPost\('\/manager\/junderground\/join'/, 'through the ordinary join grant, not a special path');
like($qt_shell, qr/window\.jawnosJoinCall/, 'the Qt --call hook dispatches mesh specs to it');
like($qt_shell, qr/JSON\.parse\(spec\)/, 'parsing the spec the page posted');
like($gtk_shell, qr/def _ticket_candidates/, 'the GTK shell walks ticket candidates like Qt');
like($gtk_shell, qr/ticket_candidates\(jawn_dir\)/, 'stored first, then the tree ticket a rotation writes');
like($gtk_shell, qr/_store_ticket\(self\._login_url\)/, 'and stores the winning ticket back');
like($gtk_shell, qr/try:\s*\n\s*view\.connect\("console-message"/, 'console routing is guarded (WebKitGTK >= 2.52 has no such signal)');

# --- laptop findings: gate retries, mse telemetry, SourceBuffer guards -------
like($gtk_shell, qr/delay = 2000 if self\._gate_retries <= 3 else 10000/,
	'gate retries slow down but never give up (a Manager restart can outlast three)');
like($gtk_shell, qr/self\._gate_retries = 0/,
	'and reset once a load proves the session again');
like($gtk_shell, qr/console-message/, 'the GTK shell routes page console lines');
like($gtk_shell, qr/jawnos-mse:/, 'the Music bounds audit reaches mse.log here too, as on Qt');
my $music = read_file("$root/public/js/music.js");
like($music, qr/try \{ m\.sb\.mode = 'segments'; \} catch/,
	'a SourceBuffer that refuses mode does not lose the stream');
like($music, qr/try \{ m\.sb\.timestampOffset = m\.start \|\| 0; \} catch/,
	'and the same for timestampOffset');
like($music, qr/parkUntilLanded/, 'the element parks only once media is actually buffered (WebKitGTK no-ops an early seek)');
like($music, qr/m\.sb\.addEventListener\('updateend', parkUntilLanded\);/, 'the park retries on updateend until it lands in a buffered range');
like($gtk_shell, qr/reload_bypass_cache\(\)/, 'a GTK reload bypasses the HTTP cache (the bundle URL is unversioned)');

# The native gaze overlay is advertised through the shared bridge.
like($bridge, qr/GAZE_OVERLAY_JS/, 'the bridge defines the native gaze overlay marker');
like($bridge, qr/JawnDesktop\.gazeOverlay = true/, 'the marker names the capability on JawnDesktop');

# The GTK shell draws the same ring natively.
like($gtk_shell, qr/class GazeOverlay:/, 'the GTK shell has a native gaze overlay');
like($gtk_shell, qr/set_keep_above\(True\)/, 'kept above other windows');
like($gtk_shell, qr/set_accept_focus\(False\)/, 'without taking focus');
like($gtk_shell, qr/input_shape_combine_region/, 'and letting pointer events through');
like($gtk_shell, qr/_gaze_overlay_command/, 'the shell routes the gaze_overlay action');
like($gtk_shell, qr/bridge\.GAZE_OVERLAY_JS/, 'and advertises the overlay to the page');
like($gtk_shell, qr/"gaze_overlay"/, 'gaze_overlay is allowlisted there');


done_testing();
