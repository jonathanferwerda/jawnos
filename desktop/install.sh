#!/bin/sh
# Install the JawnOS desktop app for the current user. No root required
# (except the optional --input-access grant, which needs sudo once).
#
#   ./desktop/install.sh                 # app + CLI + dashboard into ~/.local
#                                        # (installs missing distro dependencies too)
#   ./desktop/install.sh --no-deps       # skip the automatic dependency install
#   ./desktop/install.sh --autostart     # also start the BLE bridge and app/site time at login
#   ./desktop/install.sh --systemd       # also install systemd --user units
#   ./desktop/install.sh --input-access  # let the desk read all keyboards/mice
#   ./desktop/install.sh --with-wallet   # also install Sparrow + USB wallet rules
#   ./desktop/install.sh --headless      # a server: CLI only, plus a SYSTEM
#                                        # service (installing it needs root)
#
# Everything lands under ~/.local, so removing it is just deleting the
# directories this prints at the end.
set -eu

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
DESKTOP_SRC="$REPO_ROOT/desktop"
DEST="$HOME/.local/share/jawnos/desktop"
BIN="$HOME/.local/bin"
APPS="$HOME/.local/share/applications"
ICON_DIR="$HOME/.local/share/icons/hicolor/256x256/apps"
UNITS="$HOME/.config/systemd/user"

JAWN_DIR=${JAWNOS_DIR:-$REPO_ROOT}

WITH_AUTOSTART=0
WITH_SYSTEMD=0
WITH_INPUT_ACCESS=0
WITH_HEADLESS=0
WITH_WALLET=0
WITH_DEPS=1
for arg in "$@"; do
	case "$arg" in
		--autostart) WITH_AUTOSTART=1 ;;
		--systemd) WITH_SYSTEMD=1 ;;
		--input-access) WITH_INPUT_ACCESS=1 ;;
		--with-wallet|--wallet) WITH_WALLET=1 ;;
		--headless|--server) WITH_HEADLESS=1 ;;
		--no-deps) WITH_DEPS=0 ;;
		-h|--help)
			sed -n '2,17p' "$0"
			exit 0
			;;
		*) echo "install.sh: unknown option $arg" >&2; exit 2 ;;
	esac
done

PYTHON=${PYTHON:-$(command -v python3 || true)}
PERL=${PERL:-$(command -v perl || true)}
if [ -z "$PYTHON" ]; then
	echo "install.sh: python3 is required" >&2
	exit 1
fi

# Set when a piece the desktop window needs is missing; the final verdict below
# refuses to report success in that case.
DESKTOP_INCOMPLETE=0

# --- dependency sanity (warn, do not fail: distro package names differ) -----
if [ "$WITH_HEADLESS" -eq 0 ]; then
missing=""
"$PYTHON" -c 'import gi' 2>/dev/null || missing="$missing python3-gi"
"$PYTHON" -c 'import dbus' 2>/dev/null || missing="$missing python3-dbus"
if [ -n "$missing" ]; then
	echo "install.sh: warning - missing:$missing"
	echo "  the CLI still works; the BLE bridge needs PyGObject (python3-gi, for"
	echo "  its GLib main loop -- not GTK) and python3-dbus. Install them with your"
	echo "  package manager."
fi
if ! command -v bluetoothctl >/dev/null 2>&1; then
	echo "install.sh: warning - bluez not found; the BLE bridge needs it"
fi
fi

# The default desktop view is Qt WebEngine (Chromium), with WebKitGTK as
# the opt-in second engine. PySide6 with its QtWebEngine bindings is the
# default requirement; warn with the exact command. The CLI still works
# without it, but the Qt window will not open.
if [ "$WITH_HEADLESS" -eq 0 ]; then
os_id=$( . /etc/os-release 2>/dev/null || true; echo "${ID:-}${ID_LIKE:-}" )
if ! "$PYTHON" -c 'import PySide6.QtWebEngineWidgets' 2>/dev/null; then
	DESKTOP_INCOMPLETE=1
	echo "install.sh: warning - the desktop view requires PySide6 with Qt WebEngine."
	case "$os_id" in
		*arch*|*manjaro*)
			echo "  sudo pacman -S pyside6 qt6-webengine qt6-wayland"
			;;
		*debian*|*ubuntu*)
			echo "  sudo apt install python3-pyside6.qtwebenginewidgets"
			;;
		*fedora*|*rhel*)
			echo "  sudo dnf install python3-pyside6 qt6-qtwebengine qt6-qtwayland"
			;;
		*)
			echo "  install PySide6 Qt WebEngine and the Qt Wayland plugin with your"
			echo "  package manager. Without them jawnos-desktop exits with an error."
			;;
	esac
	echo "  (Or install WebKitGTK -- python3-gi gir1.2-webkit2-4.1 on Debian,"
	echo "   python-gobject webkit2gtk-4.1 on Arch -- and use --engine webkit.)"
fi

# Chat carries SMS, and a phone's message is full of emoji: without a colour
# emoji font every one is a blank box. Same non-fatal treatment as the view.
# The dependency checker installs it with the other desktop extras (--desktop).
#
# fc-list arrives with fontconfig, and a clean box only gets fontconfig when
# PySide6/Qt pulls it in -- so looking only for fc-list would skip this check
# exactly where it matters. Read the font directories the same way the checker
# does, and use fc-list when it is present.
emoji_font=0
if command -v fc-list >/dev/null 2>&1 && fc-list 2>/dev/null | grep -qi emoji; then
	emoji_font=1
else
	for font in "$HOME"/.local/share/fonts/*Emoji* /usr/share/fonts/*/*Emoji* /usr/share/fonts/*/*/*Emoji*; do
		if [ -e "$font" ]; then
			emoji_font=1
			break
		fi
	done
fi
if [ "$emoji_font" -eq 0 ]; then
	DESKTOP_INCOMPLETE=1
	echo "install.sh: no colour emoji font found; Chat's emoji (SMS) will not draw."
	case "$os_id" in
		*arch*|*manjaro*) echo "  sudo pacman -S noto-fonts-emoji" ;;
		*debian*|*ubuntu*) echo "  sudo apt install fonts-noto-color-emoji" ;;
		*fedora*|*rhel*) echo "  sudo dnf install google-noto-emoji-color-fonts" ;;
		*) echo "  install a colour emoji font (Noto Color Emoji) with your package manager" ;;
	esac
	echo "  or install the desktop extras: perl $REPO_ROOT/scripts/jawnos_deps.pl --desktop --install"
fi
fi

# --- copy the tree ----------------------------------------------------------
echo "Installing to $DEST"
mkdir -p "$DEST"
# desktop/mkosi is the image build tree, not the app. A build can leave
# root-owned .stage/output files there, and copying the whole desktop aborted on
# them. Copy the app's own entries only, and clear an older install that still
# carried the build tree.
for entry in "$DESKTOP_SRC"/* "$DESKTOP_SRC"/.[!.]*; do
	[ -e "$entry" ] || continue
	case "$(basename "$entry")" in
		mkosi) continue ;;
	esac
	cp -R "$entry" "$DEST/"
done
rm -rf "$DEST/mkosi"
find "$DEST" -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true
chmod +x "$DEST/jawnosctl" "$DEST/jawnos-desktop" "$DEST/jawnos-qt" "$DEST/jawnos-bt-daemon" "$DEST/jawnos-voice-daemon" "$DEST/jawnos-voice-widget" "$DEST/install-wallet.sh" "$DEST/jawnos-browse" "$DEST/jawnos-shell" "$DEST/jawnos-usage" "$DEST/jawnos-wallpaper" "$DEST/jawnos-idle" "$DEST/jawnos-lock" "$DEST/jawnos-compositor-ctl" "$DEST/wayland/jawnos-session-select" "$DEST/wakeword/build.sh"
# Record what was installed, so the app's own Update button offers only a newer
# repo tree - a plain install is "up to date" from the start.
"$PYTHON" -c "import sys; sys.path.insert(0, r'$DEST'); from jawnos_desktop import core; core.apply_update(dict(jawn_dir=r'$JAWN_DIR'))" >/dev/null 2>&1 || true

# --- entry points -----------------------------------------------------------
mkdir -p "$BIN"
if [ "$WITH_HEADLESS" -eq 1 ]; then
	ln -sf "$DEST/jawnosctl" "$BIN/jawnosctl"
	echo "Linked jawnosctl into $BIN"
else
	for tool in jawnosctl jawnos-desktop jawnos-qt jawnos-bt-daemon jawnos-voice-daemon jawnos-voice-widget jawnos-browse jawnos-shell jawnos-usage jawnos-wallpaper jawnos-idle jawnos-lock jawnos-compositor-ctl; do
		ln -sf "$DEST/$tool" "$BIN/$tool"
	done
	ln -sf "$DEST/wayland/jawnos-session-select" "$BIN/jawnos-session-select"
	echo "Linked jawnosctl, jawnos-desktop, jawnos-qt, jawnos-bt-daemon, jawnos-voice-daemon, jawnos-voice-widget, jawnos-browse, jawnos-shell, jawnos-usage, jawnos-wallpaper, jawnos-idle, jawnos-lock, jawnos-compositor-ctl and jawnos-session-select into $BIN"
fi

# --- icon and desktop entry -------------------------------------------------
if [ "$WITH_HEADLESS" -eq 0 ]; then
mkdir -p "$ICON_DIR" "$APPS"
cp "$DESKTOP_SRC/icons/jawnos.png" "$ICON_DIR/jawnos.png"
sed "s|@DESKTOP@|$DEST|g" "$DESKTOP_SRC/jawnos.desktop.in" > "$APPS/jawnos.desktop"
if [ -f "$DESKTOP_SRC/applications/fuzzel.desktop" ]; then
	cp "$DESKTOP_SRC/applications/fuzzel.desktop" "$APPS/fuzzel.desktop"
	echo "Installed the fuzzel desktop-entry override"
fi
echo "Installed desktop entry and icon"
fi

# --- remember the jawn directory -------------------------------------------
# The installed copy lives under ~/.local, not in the checkout, so store where
# jawn actually is.
"$DEST/jawnosctl" dir "$JAWN_DIR" >/dev/null

# --- the app's own forever ticket -------------------------------------------
# A machine that holds the house mints the app a ticket that never expires, so
# the embedded view opens the manager without ever asking for a login. Skipped
# when a ticket is already stored (a routine code update must never rotate it)
# and when there is no house here to mint from; JAWNOS_NO_TICKET=1 turns it off.
if [ "$WITH_HEADLESS" -eq 0 ] && [ -z "${JAWNOS_NO_TICKET:-}" ] && [ -f "$REPO_ROOT/scripts/app_ticket.pl" ] \
	&& ! "$DEST/jawnosctl" ticket show >/dev/null 2>&1; then
	app_ticket=$(cd "$REPO_ROOT" && "$PERL" scripts/app_ticket.pl desktop 2>/dev/null | head -n 1 || true)
	case "$app_ticket" in
		https://*) "$DEST/jawnosctl" ticket import "$app_ticket" >/dev/null \
			&& echo "Stored the desktop's forever ticket" ;;
esac
fi

# --- desk input access (opt-in) --------------------------------------------
# Keyboard/mouse sharing reads the physical devices below the compositor (the
# same path on X11 and Wayland) and creates virtual ones through uinput. This
# grants the installing user's own group access to every keyboard, mouse,
# touchpad and tablet, and to /dev/uinput. It is opt-in because it widens what
# the app may read; new hardware matches the same ID_INPUT tags, so replacing a
# mouse or keyboard needs no rerun.
if [ "$WITH_INPUT_ACCESS" -eq 1 ] && [ "$WITH_HEADLESS" -eq 0 ]; then
	INPUT_USER=${SUDO_USER:-$(id -un)}
	INPUT_GROUP=$(id -gn "$INPUT_USER" 2>/dev/null || id -gn)
	RULE_OUT="${TMPDIR:-/tmp}/99-jawnos-input.rules"
	sed -e "s|@GROUP@|$INPUT_GROUP|g" "$DEST/udev/99-jawnos-input.rules.in" > "$RULE_OUT"
	if [ "$(id -u)" -eq 0 ]; then
		SUDO=""
	elif command -v sudo >/dev/null 2>&1; then
		SUDO=sudo
	else
		SUDO=""
	fi
	if [ "$(id -u)" -eq 0 ] || [ -n "$SUDO" ]; then
		if $SUDO install -m 0644 "$RULE_OUT" /etc/udev/rules.d/99-jawnos-input.rules; then
			$SUDO modprobe uinput >/dev/null 2>&1 || true
			$SUDO udevadm control --reload-rules 2>/dev/null || true
			$SUDO udevadm trigger --subsystem-match=input 2>/dev/null || true
			$SUDO udevadm trigger --action=change --subsystem-match=misc 2>/dev/null || true
			if [ -e /dev/uinput ]; then
				$SUDO chgrp "$INPUT_GROUP" /dev/uinput 2>/dev/null || true
				$SUDO chmod 0660 /dev/uinput 2>/dev/null || true
			fi
			echo "Granted $INPUT_GROUP access to keyboards, mice, touchpads and uinput"
		else
			echo "Could not install the input rule; run these as root:"
			echo "  sudo install -m 0644 $RULE_OUT /etc/udev/rules.d/99-jawnos-input.rules"
			echo "  sudo udevadm control --reload-rules && sudo udevadm trigger --subsystem-match=input"
			echo "  sudo udevadm trigger --action=change --subsystem-match=misc"
			echo "  sudo chgrp $INPUT_GROUP /dev/uinput && sudo chmod 0660 /dev/uinput"
		fi
	else
		echo "No sudo available; to grant the desk input access run as root:"
		echo "  install -m 0644 $RULE_OUT /etc/udev/rules.d/99-jawnos-input.rules"
		echo "  udevadm control --reload-rules && udevadm trigger --subsystem-match=input"
		echo "  udevadm trigger --action=change --subsystem-match=misc"
		echo "  chgrp $INPUT_GROUP /dev/uinput && chmod 0660 /dev/uinput"
	fi
elif [ "$WITH_INPUT_ACCESS" -eq 1 ]; then
echo "--input-access is not used by a headless install (no desk input)"
fi

# --- hardware wallet (opt-in) ----------------------------------------------
# Sparrow is the desktop companion for a Ledger, Trezor or Coldcard. It is a
# GUI app, so a headless server skips it. The helper is safe to re-run, and it
# prints the manual commands when it cannot install (no AUR helper, no sudo).
if [ "$WITH_WALLET" -eq 1 ] && [ "$WITH_HEADLESS" -eq 0 ]; then
	echo
	if [ -f "$DEST/install-wallet.sh" ]; then
		sh "$DEST/install-wallet.sh" || true
	else
		echo "install.sh: install-wallet.sh missing from $DEST"
	fi
elif [ "$WITH_WALLET" -eq 1 ]; then
	echo "--with-wallet is not used by a headless install (no GUI wallet)"
fi

# --- systemd --user units (a desktop, not a server) -------------------------
if [ "$WITH_SYSTEMD" -eq 1 ] && [ "$WITH_HEADLESS" -eq 0 ]; then
	mkdir -p "$UNITS"
	for unit in jawnos-bt jawnos jawnos-watch jawnos-voice jawnos-voice-widget jawnos-usage; do
		sed -e "s|@PYTHON@|$PYTHON|g" \
			-e "s|@PERL@|${PERL:-/usr/bin/perl}|g" \
			-e "s|@DESKTOP@|$DEST|g" \
			-e "s|@JAWN_DIR@|$JAWN_DIR|g" \
			"$DESKTOP_SRC/systemd/$unit.service.in" > "$UNITS/$unit.service"
	done
	echo "Wrote $UNITS/jawnos-bt.service, jawnos.service, jawnos-watch.service, jawnos-voice.service, jawnos-voice-widget.service and jawnos-usage.service"
	if command -v systemctl >/dev/null 2>&1; then
		systemctl --user daemon-reload || true
		systemctl --user enable --now jawnos-bt.service 2>/dev/null \
			&& echo "Enabled jawnos-bt.service" \
			|| echo "Enable it with: systemctl --user enable --now jawnos-bt.service"
		systemctl --user enable --now jawnos-watch.service 2>/dev/null \
			&& echo "Enabled jawnos-watch.service (starts jawn when down, restarts it when stale)" \
			|| echo "Enable it with: systemctl --user enable --now jawnos-watch.service"
		systemctl --user enable --now jawnos-usage.service 2>/dev/null \
			&& echo "Enabled jawnos-usage.service (app/site time; restarted after a crash)" \
			|| echo "Enable it with: systemctl --user enable --now jawnos-usage.service"
		# The wake-word listener belongs to the desktop app session: the unit
		# exists, but the app starts it when voice.json is enabled and stops
		# it on the way out. Never start the microphone at login.
		systemctl --user disable jawnos-voice.service >/dev/null 2>&1 || true
		if VOICE_JSON="${XDG_CONFIG_HOME:-$HOME/.config}/jawnos/voice.json" \
			"$PYTHON" -c 'import json,os,sys; p=os.environ["VOICE_JSON"]; sys.exit(0 if os.path.exists(p) and json.load(open(p)).get("enabled") else 1)' 2>/dev/null; then
			echo "The wake-word listener is on; it starts and stops with jawnos-desktop"
		else
			echo "The wake-word listener is off; turn it on with: jawnosctl voice enable"
		fi
		# The floating Jawn is owned by the desktop app, not a login service:
		# it starts with jawnos-desktop and goes away when that quits. Keep
		# the unit for a manual run, but never start it at login.
		systemctl --user disable jawnos-voice-widget.service >/dev/null 2>&1 || true
		echo "The floating Jawn starts with jawnos-desktop and stops when it quits"
		if systemctl --user is-enabled jawnos.service >/dev/null 2>&1; then
			echo "Note: jawnos.service is also enabled. The watcher already starts"
			echo "jawn; to keep one supervisor: systemctl --user disable --now jawnos.service"
		else
			echo "jawn is supervised by jawnos-watch.service; jawnos.service is optional"
		fi
	fi
fi

# --- systemd system unit (the headless server) ------------------------------
# A server has no login session, so it takes a plain system service that starts
# at boot: the same jawn, run like a daemon rather than in a tmux pane.
if [ "$WITH_HEADLESS" -eq 1 ]; then
	JAWN_USER=${SUDO_USER:-$(id -un)}
	JAWN_GROUP=$(id -gn "$JAWN_USER" 2>/dev/null || echo "$JAWN_USER")
	JAWN_HOME=$(getent passwd "$JAWN_USER" 2>/dev/null | cut -d: -f6)
	[ -n "$JAWN_HOME" ] || JAWN_HOME=$HOME
	mkdir -p "$JAWN_HOME/.local/state/jawnos" 2>/dev/null || true
	UNIT_OUT="${TMPDIR:-/tmp}/jawnos-server.service"
	sed -e "s|@PERL@|${PERL:-/usr/bin/perl}|g" \
		-e "s|@JAWN_DIR@|$JAWN_DIR|g" \
		-e "s|@JAWN_USER@|$JAWN_USER|g" \
		-e "s|@JAWN_GROUP@|$JAWN_GROUP|g" \
		-e "s|@JAWN_HOME@|$JAWN_HOME|g" \
		"$DESKTOP_SRC/systemd/jawnos-server.service.in" > "$UNIT_OUT"
	echo "Wrote the server unit to $UNIT_OUT"
	if [ "$(id -u)" -eq 0 ] && command -v systemctl >/dev/null 2>&1; then
		install -m 0644 "$UNIT_OUT" /etc/systemd/system/jawnos.service
		systemctl daemon-reload
		systemctl enable --now jawnos.service && echo "Enabled jawnos.service (starts at boot)"
	else
		echo "Install it as root (and, if jawn is already up in tmux, stop that first):"
		echo "  sudo install -m 0644 $UNIT_OUT /etc/systemd/system/jawnos.service"
		echo "  sudo systemctl daemon-reload && sudo systemctl enable --now jawnos.service"
	fi

	# The certificate timer lives on the same headless machine. DNS-01 needs no
	# inbound port, so a server behind NAT can still renew. It is installed but
	# left disabled: there is no DNS credential yet, and an enabled timer on a
	# fresh install would only burn a Let's Encrypt attempt and log a failure.
	TLS_SERVICE_OUT="${TMPDIR:-/tmp}/jawnos-tls.service"
	TLS_TIMER_OUT="${TMPDIR:-/tmp}/jawnos-tls.timer"
	sed -e "s|@PERL@|${PERL:-/usr/bin/perl}|g" \
		-e "s|@JAWN_DIR@|$JAWN_DIR|g" \
		-e "s|@JAWN_USER@|$JAWN_USER|g" \
		-e "s|@JAWN_GROUP@|$JAWN_GROUP|g" \
		"$DESKTOP_SRC/systemd/jawnos-tls.service.in" > "$TLS_SERVICE_OUT"
	cp "$DESKTOP_SRC/systemd/jawnos-tls.timer.in" "$TLS_TIMER_OUT"
	echo "Wrote the TLS units to $TLS_SERVICE_OUT and $TLS_TIMER_OUT"
	if [ "$(id -u)" -eq 0 ] && command -v systemctl >/dev/null 2>&1; then
		install -m 0644 "$TLS_SERVICE_OUT" /etc/systemd/system/jawnos-tls.service
		install -m 0644 "$TLS_TIMER_OUT" /etc/systemd/system/jawnos-tls.timer
		systemctl daemon-reload
		echo "Installed jawnos-tls.timer (not enabled). Once a DNS credential is saved:"
		echo "  sudo systemctl enable --now jawnos-tls.timer"
	else
		echo "Install them as root, then enable the timer once a DNS credential exists:"
		echo "  sudo install -m 0644 $TLS_SERVICE_OUT /etc/systemd/system/jawnos-tls.service"
		echo "  sudo install -m 0644 $TLS_TIMER_OUT /etc/systemd/system/jawnos-tls.timer"
		echo "  sudo systemctl daemon-reload && sudo systemctl enable --now jawnos-tls.timer"
	fi
fi

# --- XDG autostart ----------------------------------------------------------
# The BLE bridge and the app/site time watcher; the watcher's unit is skipped
# under Sway, where sway.conf already starts it.
if [ "$WITH_AUTOSTART" -eq 1 ]; then
	"$DEST/jawnosctl" autostart enable
fi
# A systemd --user install also enables jawnos-usage.service. The XDG entry
# stays as the fallback for a user manager that starts before the graphical
# session environment exists; jawnos-usage's single-instance lock lets one win
# and exit 3 stops the systemd unit from spinning.

# A listener that was on before the install stays on in voice.json; the next
# jawnos-desktop launch starts it and quitting ends it. Do not start the
# microphone from the installer.

# --- final verdict -----------------------------------------------------------
# Everything the window needs must be present before this says Done.: a clean
# box without PySide6/Qt WebEngine installs "successfully" and then jawnos-desktop
# exits with an error. Ask the dependency checker -- the same list this installer
# reads -- and refuse to claim success while it names a missing desktop extra.
# One command is the promise, so by default install the missing packages through
# the checker (which uses sudo); --no-deps keeps the old report-and-stop path.
if [ "$WITH_HEADLESS" -eq 0 ] && [ -f "$REPO_ROOT/scripts/jawnos_deps.pl" ]; then
	report_rc=0
	report=$("${PERL:-perl}" "$REPO_ROOT/scripts/jawnos_deps.pl" --desktop --report 2>&1) || report_rc=$?
	if [ "$report_rc" -ne 0 ] || [ "$DESKTOP_INCOMPLETE" -eq 1 ]; then
		if [ "$WITH_DEPS" -eq 1 ]; then
			echo
			echo "install.sh: installing the missing desktop dependencies..."
			if "${PERL:-perl}" "$REPO_ROOT/scripts/jawnos_deps.pl" --desktop --install; then
				DESKTOP_INCOMPLETE=0
				report_rc=0
				report=$("${PERL:-perl}" "$REPO_ROOT/scripts/jawnos_deps.pl" --desktop --report 2>&1) || report_rc=$?
			fi
		fi
		if [ "$report_rc" -ne 0 ] || [ "$DESKTOP_INCOMPLETE" -eq 1 ]; then
			echo
			echo "$report"
			echo "install.sh: the desktop app cannot run until its dependencies are installed."
			echo "  Install them with:"
			echo "    perl $REPO_ROOT/scripts/jawnos_deps.pl --desktop --install"
			if [ "$WITH_DEPS" -eq 0 ]; then
				echo "  (or re-run without --no-deps)"
			fi
			exit 1
		fi
	fi
fi

echo
echo "Done."
case ":$PATH:" in
	*":$BIN:"*) ;;
	*) echo "Note: $BIN is not on your PATH; add it to use jawnosctl by name." ;;
esac
echo "Try:  jawnosctl status     (report jawn and the BLE bridge)"
if [ "$WITH_HEADLESS" -eq 1 ]; then
	echo "      jawnosctl log -n 200 (tail the app's log)"
	echo "      systemctl status jawnos"
else
	echo "      jawnos-desktop       (open the dashboard)"
	echo "      jawnosctl ble scan   (list nearby Bluetooth LE devices)"
fi
