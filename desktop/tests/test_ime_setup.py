# tests-for: desktop/jawnos_desktop/ime_setup.py
"""Linux ibus/XIM env defaults and session autostart decision: pure, no display.

Mirrors test_native_coordinator.py: add desktop/ to sys.path and import the
package; every side effect (which/pgrep/spawn) is injected, so no ibus, X11 or
subprocess is ever touched.

    python3 -m pytest desktop/tests/test_ime_setup.py -q
"""

import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import ime_setup as ime  # noqa: E402

LINUX = "linux"


def _env(**over):
    env = {"DISPLAY": ":0.0"}
    env.update(over)
    return env


def _which_found(name):
    return "/usr/bin/" + name


def _which_missing(name):
    return None


def _not_running():
    return False


def _running():
    return True


# --- apply_ime_env ---------------------------------------------------------

def test_env_defaults_set_on_graphical_linux():
    env = _env()
    ime.apply_ime_env(env, platform=LINUX)
    assert env["XMODIFIERS"] == "@im=ibus"
    assert env["GTK_IM_MODULE"] == "ibus"
    assert env["QT_IM_MODULE"] == "ibus"


def test_env_respects_existing_values():
    env = _env(XMODIFIERS="@im=fcitx", GTK_IM_MODULE="fcitx", QT_IM_MODULE="fcitx")
    ime.apply_ime_env(env, platform=LINUX)
    assert env["XMODIFIERS"] == "@im=fcitx"
    assert env["GTK_IM_MODULE"] == "fcitx"
    assert env["QT_IM_MODULE"] == "fcitx"


def test_env_skipped_without_graphical_session():
    env = {}  # no DISPLAY / WAYLAND_DISPLAY
    ime.apply_ime_env(env, platform=LINUX)
    assert "XMODIFIERS" not in env
    assert "GTK_IM_MODULE" not in env


def test_env_skipped_off_linux():
    env = _env()
    ime.apply_ime_env(env, platform="win32")
    assert "XMODIFIERS" not in env
    assert "GTK_IM_MODULE" not in env
    assert "QT_IM_MODULE" not in env


def test_no_ibus_disables_env_defaults():
    env = _env(JAWNOS_NO_IBUS="1")
    ime.apply_ime_env(env, platform=LINUX)
    assert "XMODIFIERS" not in env
    assert "GTK_IM_MODULE" not in env
    assert "QT_IM_MODULE" not in env


# --- ibus_autostart_argv decision ------------------------------------------

def test_autostart_argv_when_installed_not_running_graphical():
    argv = ime.ibus_autostart_argv(
        _env(), which=_which_found, is_running=_not_running, platform=LINUX
    )
    assert argv == ["ibus-daemon", "-drxR"]


def test_autostart_none_when_already_running():
    assert ime.ibus_autostart_argv(
        _env(), which=_which_found, is_running=_running, platform=LINUX
    ) is None


def test_autostart_none_when_binary_missing():
    assert ime.ibus_autostart_argv(
        _env(), which=_which_missing, is_running=_not_running, platform=LINUX
    ) is None


def test_autostart_none_without_display():
    assert ime.ibus_autostart_argv(
        {}, which=_which_found, is_running=_not_running, platform=LINUX
    ) is None


def test_autostart_none_off_linux():
    assert ime.ibus_autostart_argv(
        _env(), which=_which_found, is_running=_not_running, platform="darwin"
    ) is None


def test_autostart_opt_out_env_autostart_zero():
    env = _env(JAWNOS_IME_AUTOSTART="0")
    assert ime.ibus_autostart_argv(
        env, which=_which_found, is_running=_not_running, platform=LINUX
    ) is None


def test_autostart_no_ibus_full_opt_out():
    env = _env(JAWNOS_NO_IBUS="true")
    assert ime.ibus_autostart_argv(
        env, which=_which_found, is_running=_not_running, platform=LINUX
    ) is None


# --- ensure_linux_ime side-effect orchestration ----------------------------

def test_ensure_sets_env_and_spawns_detached_ibus():
    env = _env()
    calls = []

    def fake_spawn(argv, child_env):
        calls.append((list(argv), dict(child_env)))

    argv = ime.ensure_linux_ime(
        env, spawn=fake_spawn, which=_which_found,
        is_running=_not_running, platform=LINUX,
    )
    assert argv == ["ibus-daemon", "-drxR"]
    assert len(calls) == 1
    assert calls[0][0] == argv
    assert calls[0][1]["XMODIFIERS"] == "@im=ibus"
    assert env["GTK_IM_MODULE"] == "ibus"


def test_ensure_no_spawn_when_running_but_env_still_set():
    env = _env()
    calls = []
    argv = ime.ensure_linux_ime(
        env, spawn=lambda a, e: calls.append(a), which=_which_found,
        is_running=_running, platform=LINUX,
    )
    assert argv is None
    assert calls == []
    assert env["XMODIFIERS"] == "@im=ibus"


def test_ensure_no_spawn_when_binary_missing():
    env = _env()
    calls = []
    argv = ime.ensure_linux_ime(
        env, spawn=lambda a, e: calls.append(a), which=_which_missing,
        is_running=_not_running, platform=LINUX,
    )
    assert argv is None
    assert calls == []


def test_ensure_swallows_spawn_error():
    env = _env()

    def boom(argv, child_env):
        raise RuntimeError("spawn failed")

    result = ime.ensure_linux_ime(
        env, spawn=boom, which=_which_found,
        is_running=_not_running, platform=LINUX,
    )
    assert result is None
