"""Graphics setup for the Qt WebEngine shell: keep the embedded GPU in use.

Chromium needs a blocklisted older GPU not to be left on SwiftShader, and the
raster work belongs on the card so scrolling stays smooth when the machine is
busy.

Two knobs are set here, both before Qt WebEngine initialises:

``LIBVA_DRIVER_NAME``
    Hardware video decode. The driver follows the DRM vendor: ``iHD`` (or
    ``i965``) on Intel, ``radeonsi`` on AMD, ``nvidia`` on NVIDIA when
    libva-nvidia-driver is installed. Virtual GPUs (virtio, bochs, VMware,
    VirtualBox, qxl) have no VA-API driver, and nouveau has none either, so
    those are left unset. A value the environment already chose is never
    replaced, and a driver is named only when its ``*_drv_video.so`` is
    actually installed.

``QTWEBENGINE_CHROMIUM_FLAGS``
    ``--ignore-gpu-blocklist`` and ``--enable-gpu-rasterization`` on a real
    card with a render node. A machine with no render node, only a virtual
    display GPU, or only a weak integrated Intel GPU (the pre-Ice Lake
    HD/UHD generations Chromium blocklists -- the Table's Skylake HD 530
    among them, which ran out of GL memory mid-session under the video
    engine's textures), gets the software path (``--disable-gpu`` and
    ``--disable-gpu-compositing`` plus the ANGLE SwiftShader WebGL flags
    ``--use-gl=angle --use-angle=swiftshader --enable-unsafe-swiftshader``) instead,
    so Chromium does not spin a failing hardware GPU process while WebGL pages
    (the camera-gesture recognizer among them) still get a context; the page
    still renders, on integrated graphics machines included. Discrete cards
    (AMD, NVIDIA) and modern integrated
    Intel (Iris/Iris Xe and newer) keep the GPU path, so a machine with a
    real GPU still opens on it. Append-only: a flag the user
    or an environment already set is never replaced, and ``--disable-gpu`` in
    the real environment wins outright. ``--enable-zero-copy`` is deliberately
    not added: it is the flag most likely to flicker on an older Intel X11
    compositor, and it is one line in ``qt.env`` for anyone who wants it.

The remote screen's WebRTC data channel needs one more flag. Chromium hides a
host ICE candidate's LAN address behind an mDNS name (`<uuid>.local`) unless
``WebRtcHideLocalIpsWithMdns`` is disabled. The Rust agent's str0m ICE rejects
that name as an invalid IP address, so the viewer's offer never connects.
:func:`without_mdns_hiding` adds the feature to ``--disable-features``, merging
into a switch the user already set rather than adding a second one (Chromium
keeps only the last). The Qt shell asks for it with ``remote_ice=True``; the
Browse window does not, so a general web page still cannot read this machine's
LAN addresses.

Escape hatches, in this order (the real environment always wins):

* ``~/.config/jawnos/webkit.env`` -- kept from the old GTK shell. Only its
  non-``WEBKIT_*`` keys are honoured, so ``JAWNOS_GPU`` and
  ``LIBVA_DRIVER_NAME`` still carry across; the ``WEBKIT_*`` switches mean
  nothing to Chromium and are skipped.
* ``~/.config/jawnos/qt.env`` -- ``KEY=VALUE`` per line, ``#`` comments; read
  after ``webkit.env``, so it wins.
* ``JAWNOS_GPU=0`` asks for the software path (``--disable-gpu``); any other
  truthy value keeps -- or forces -- the GPU flags, even on a virtual card or
  a weak integrated Intel; unset (or ``auto``) lets the hardware decide as
  above.
"""

import glob
import os

from . import core

IS_WINDOWS = os.name == "nt"

INTEL_VENDOR = "0x8086"

# DRM vendor IDs, mapped to the family that picks a VA-API driver. The virtual
# IDs are kept separate: those cards expose a render node but have no decode.
DRM_VENDORS = {
    "0x8086": "intel",
    "0x1002": "amd",
    "0x10de": "nvidia",
    "0x1af4": "virtio",
    "0x1234": "bochs",
    "0x15ad": "vmware",
    "0x80ee": "virtualbox",
    "0x1b36": "qxl",
}
VIRTUAL_VENDORS = frozenset(("virtio", "bochs", "vmware", "virtualbox", "qxl"))

# Where the distros put their VA-API drivers (Arch, Debian, Fedora).
_VA_DRIVER_DIRS = (
    "/usr/lib/dri",
    "/usr/lib64/dri",
    "/usr/lib/x86_64-linux-gnu/dri",
    "/usr/lib/aarch64-linux-gnu/dri",
)
_VA_DRIVER_SUFFIX = "_drv_video.so"

# GPU flags for a working card. Kept conservative: these two are safe on the
# Mesa drivers and directly address the two things the old workarounds were
# about -- using the card at all, and keeping raster work off the CPU under load.
_GPU_FLAGS = ("--ignore-gpu-blocklist", "--enable-gpu-rasterization")
# Software compositing without a hardware GPU process, with ANGLE's SwiftShader
# giving WebGL a software context (MediaPipe camera gestures need one). The
# --disable-gpu flags alone leave no WebGL context at all.
_SOFTWARE_FLAGS = (
    "--disable-gpu", "--disable-gpu-compositing",
    "--use-gl=angle", "--use-angle=swiftshader", "--enable-unsafe-swiftshader",
)

# Integrated Intel device-id ranges too weak for Chromium's GPU path: the
# Sandy Bridge through Comet Lake HD/UHD generations (0x0100, Haswell
# 0x0400, Broadwell 0x1600, Skylake 0x1900 -- the Table's HD 530 is 0x1912 --
# Kaby/Coffee 0x5900 and 0x3e00, Comet 0x9bc0). Chromium blocklists most of
# these, and forcing the blocklist off (as the GPU flags do, for the cards
# that do work) leaves them to die with GL_OUT_OF_MEMORY under a texture-
# heavy page. Ice Lake Iris (0x8a50+) and newer are not listed and keep the
# GPU path, as do discrete AMD/NVIDIA cards anywhere in the machine.
_INTEL_WEAK_RANGES = (
    (0x0100, 0x01FF), (0x0400, 0x049F), (0x0A00, 0x0FFF), (0x1600, 0x16FF),
    (0x1900, 0x19FF), (0x3100, 0x31FF), (0x3E00, 0x3EFF), (0x5900, 0x59FF),
    (0x9BC0, 0x9BFF),
)
_INTEL_VENDOR = "0x8086"
_DISCRETE_VENDORS = frozenset(("0x1002", "0x10de"))  # AMD, NVIDIA

# Chromium's mDNS ice-candidate hider. The remote screen's agent cannot parse a
# `.local` candidate, so the desktop viewer turns this one feature off.
_WEBRTC_MDNS_FEATURE = "WebRtcHideLocalIpsWithMdns"


def without_mdns_hiding(flags):
    """``flags`` with Chromium's mDNS host-address hider turned off.

    ``WebRtcHideLocalIpsWithMdns`` is merged into an existing
    ``--disable-features=`` switch instead of appended as a second switch:
    Chromium keeps only the last occurrence, so a second one would silently
    drop every feature the user had already disabled. Every other flag is left
    where it is, and a value that already names the feature is unchanged.
    """
    tokens = flags.split()
    target = None
    for index, token in enumerate(tokens):
        if not token.startswith("--disable-features="):
            continue
        # Chromium reads the last switch, so merge into that one; an earlier
        # value is already ignored by Chromium itself.
        target = index
        if _WEBRTC_MDNS_FEATURE in token.split("=", 1)[1].split(","):
            return flags
    if target is None:
        tokens.append("--disable-features=" + _WEBRTC_MDNS_FEATURE)
    else:
        tokens[target] = tokens[target] + "," + _WEBRTC_MDNS_FEATURE
    return " ".join(tokens)


def _truthy(value):
    """A shell-style boolean: unset, empty, 0/false/no/off are false."""
    return bool(value) and str(value).strip().lower() not in ("0", "false", "no", "off")


def read_env_file(path):
    """``KEY=VALUE`` lines from a small env file, ignoring comments."""
    values = {}
    try:
        with open(path, "r", encoding="utf-8") as handle:
            lines = handle.readlines()
    except OSError:
        return values
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        values[key.strip()] = value.strip()
    return values


def drm_cards():
    """``(vendor, device)`` pairs, lower-case hex, for the DRM cards present."""
    cards = []
    for path in glob.glob("/sys/class/drm/card[0-9]*/device"):
        try:
            with open(os.path.join(path, "vendor"), "r", encoding="ascii") as handle:
                vendor = handle.read().strip().lower()
            with open(os.path.join(path, "device"), "r", encoding="ascii") as handle:
                device = handle.read().strip().lower()
        except OSError:
            continue
        cards.append((vendor, device))
    return cards


def has_intel_gpu():
    return any(vendor == INTEL_VENDOR for vendor, _device in drm_cards())


def has_render_node():
    return bool(glob.glob("/dev/dri/renderD*"))


def has_va_driver(name="iHD"):
    filename = "%s%s" % (name, _VA_DRIVER_SUFFIX)
    return any(os.path.exists(os.path.join(directory, filename))
               for directory in _VA_DRIVER_DIRS)


def _card_vendors(cards=None):
    """Vendor IDs, lower-case hex, from sysfs or an injection.

    An injected card may be a bare vendor string or the ``(vendor, device)``
    pair :func:`drm_cards` returns.
    """
    if cards is None:
        cards = drm_cards()
    vendors = []
    for card in cards:
        if isinstance(card, (tuple, list)):
            card = card[0] if card else ""
        value = str(card).strip().lower()
        if value:
            vendors.append(value)
    return vendors


def _render_nodes(render_nodes=None):
    """Render-node paths from ``/dev/dri`` or an injection.

    An injected value may be a list of paths, a number of nodes, or a boolean.
    """
    if render_nodes is None:
        return glob.glob("/dev/dri/renderD*")
    if isinstance(render_nodes, bool):
        return ["/dev/dri/renderD128"] if render_nodes else []
    if isinstance(render_nodes, int):
        return ["/dev/dri/renderD%d" % (128 + index)
                for index in range(render_nodes)]
    return [str(node) for node in render_nodes]


def _driver_names(drivers=None):
    """Installed VA-API driver names (``iHD`` for ``iHD_drv_video.so``)."""
    if drivers is None:
        names = set()
        for directory in _VA_DRIVER_DIRS:
            try:
                entries = os.listdir(directory)
            except OSError:
                continue
            for entry in entries:
                if entry.endswith(_VA_DRIVER_SUFFIX):
                    names.add(entry[:-len(_VA_DRIVER_SUFFIX)])
        return names
    if isinstance(drivers, dict):
        drivers = [name for name, present in drivers.items() if present]
    names = set()
    for name in drivers:
        value = str(name).strip()
        if value.endswith(_VA_DRIVER_SUFFIX):
            value = value[:-len(_VA_DRIVER_SUFFIX)]
        if value:
            names.add(value)
    return names


def _only_virtual(cards=None):
    """True when every recognised card is a virtual display GPU."""
    families = {DRM_VENDORS.get(vendor, "unknown")
                for vendor in _card_vendors(cards)}
    return bool(families) and families <= VIRTUAL_VENDORS


def _device_number(value):
    """An injected or sysfs device id as an int, or None when unparsable."""
    try:
        return int(str(value).strip().lower(), 16)
    except (TypeError, ValueError):
        return None


def _weak_intel_only(cards=None):
    """True when the only real GPU is a weak integrated Intel (see ranges).

    A discrete AMD/NVIDIA card anywhere keeps the GPU path: Chromium can
    pick it, and it is not the weak card. An Intel card whose device id is
    outside the weak ranges (Iris/Iris Xe and newer) also keeps it.
    """
    if cards is None:
        cards = drm_cards()
    vendors = [str(card[0]).strip().lower() if isinstance(card, (tuple, list)) and card
               else str(card).strip().lower() for card in cards]
    if any(vendor in _DISCRETE_VENDORS for vendor in vendors):
        return False
    intel = [card for card in cards
             if (str(card[0]).strip().lower() if isinstance(card, (tuple, list)) and card
                 else str(card).strip().lower()) == _INTEL_VENDOR]
    if not intel:
        return False
    for card in intel:
        device = _device_number(card[1]) if isinstance(card, (tuple, list)) and len(card) > 1 else None
        if device is None:
            return False  # unknown generation: do not guess it weak
        if not any(low <= device <= high for low, high in _INTEL_WEAK_RANGES):
            return False
    return True


def choose_vaapi_driver(cards=None, render_nodes=None, drivers=None):
    """The VA-API driver for the hardware present, or ``None``.

    Decode is a render-node operation, so a machine without one gets no driver.
    Intel prefers ``iHD`` (Gen9+) and falls back to ``i965``; AMD uses Mesa's
    ``radeonsi``; NVIDIA only has VA-API through libva-nvidia-driver. A virtual
    GPU -- and nouveau, which has no VA-API -- leaves the variable unset.
    """
    if not _render_nodes(render_nodes):
        return None
    families = {DRM_VENDORS.get(vendor, "unknown")
                for vendor in _card_vendors(cards)}
    installed = _driver_names(drivers)
    if "intel" in families:
        for name in ("iHD", "i965"):
            if name in installed:
                return name
    if "amd" in families and "radeonsi" in installed:
        return "radeonsi"
    if "nvidia" in families and "nvidia" in installed:
        return "nvidia"
    return None


def prepare_env(environ=None, config_dir=None, cards=None,
                render_nodes=None, drivers=None, remote_ice=False):
    """Apply the graphics environment; return the keys this call set.

    ``environ`` defaults to ``os.environ``. The shell calls this before
    creating the ``QApplication``: Qt WebEngine reads both variables when it
    initialises. Nothing in the real environment is overwritten.

    ``cards``, ``render_nodes`` and ``drivers`` are test seams: they replace
    the sysfs, ``/dev/dri`` and driver-directory lookups so the decisions can
    be exercised without the hardware.

    ``remote_ice`` adds the remote screen's ``--disable-features`` entry (see
    :func:`without_mdns_hiding`). It is off by default: only the manager's Qt
    view needs the host addresses, so Browse keeps Chromium's mDNS hiding.
    """
    environ = os.environ if environ is None else environ
    config_dir = config_dir or core.config_dir()

    values = {
        key: value
        for key, value in read_env_file(os.path.join(config_dir, "webkit.env")).items()
        if not key.startswith("WEBKIT_")
    }
    values.update(read_env_file(os.path.join(config_dir, "qt.env")))
    real = set(environ)
    applied = {}
    for key, value in values.items():
        if key not in real:
            environ[key] = value
            applied[key] = value

    if IS_WINDOWS:
        # VA-API, /dev/dri and the DRM sysfs are Linux only. Chromium on
        # Windows picks D3D/ANGLE itself; treating the absent render node as a
        # reason to add --disable-gpu would turn the GPU off on every Windows
        # box. A qt.env value above still wins.
        if remote_ice:
            flags = without_mdns_hiding(
                environ.get("QTWEBENGINE_CHROMIUM_FLAGS", ""))
            environ["QTWEBENGINE_CHROMIUM_FLAGS"] = flags
            applied["QTWEBENGINE_CHROMIUM_FLAGS"] = flags
        return applied

    if "LIBVA_DRIVER_NAME" not in environ:
        driver = choose_vaapi_driver(
            cards=cards, render_nodes=render_nodes, drivers=drivers)
        if driver:
            environ["LIBVA_DRIVER_NAME"] = driver
            applied["LIBVA_DRIVER_NAME"] = driver

    flags = environ.get("QTWEBENGINE_CHROMIUM_FLAGS", "")
    if "--disable-gpu" in flags:
        # An explicit choice, from the environment or qt.env: leave the GPU
        # flags alone. The remote screen's ICE feature is not a rendering
        # choice, so it is still added when asked for.
        if remote_ice:
            flags = without_mdns_hiding(flags)
            environ["QTWEBENGINE_CHROMIUM_FLAGS"] = flags
            applied["QTWEBENGINE_CHROMIUM_FLAGS"] = flags
        return applied
    gpu_mode = environ.get("JAWNOS_GPU")
    if gpu_mode is not None and str(gpu_mode).strip().lower() != "auto":
        software = not _truthy(gpu_mode)
    else:
        software = (not _render_nodes(render_nodes) or _only_virtual(cards)
                    or _weak_intel_only(cards))
    additions = _SOFTWARE_FLAGS if software else _GPU_FLAGS
    flags = (flags + " " + " ".join(additions)).strip()
    if remote_ice:
        flags = without_mdns_hiding(flags)
    environ["QTWEBENGINE_CHROMIUM_FLAGS"] = flags
    applied["QTWEBENGINE_CHROMIUM_FLAGS"] = flags
    return applied
