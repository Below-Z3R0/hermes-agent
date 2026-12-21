"""Bot Desktop desktop backends: ``bot_desktop.desktop`` = ``auto`` (default) | ``xfce`` | ``umbriel`` | ``sway``.

``auto`` resolves the screen's backend from the session's compositor env (Hyprland / niri / sway /
umbriel), then from the installed Wayland candidates, and falls back to the Xvnc + Xfce stack (the
one the install flow knows) when there is no Wayland option. Each Wayland backend swaps the launcher
script, the binary probe and the env the screen publishes (its own WAYLAND_DISPLAY / XDG_RUNTIME_DIR
beside Xwayland's DISPLAY); the RFB contract, lease, viewer and thumbnail stay the same.
"""
from __future__ import annotations

import os

import pytest

from bots.desktop import runtime


@pytest.fixture
def hermes_home(tmp_path, monkeypatch):
    home = tmp_path / ".hermes"
    home.mkdir()
    monkeypatch.setenv("HERMES_HOME", str(home))
    return home


def _configure(hermes_home, body: str) -> None:
    (hermes_home / "config.yaml").write_text(body, encoding="utf-8")


def _only_installed(monkeypatch, *names: str) -> None:
    """Pretend the host has exactly *names* on PATH (keeps the candidate probe off the real host)."""
    monkeypatch.setattr(runtime.shutil, "which", lambda binary: f"/usr/bin/{binary}" if binary in names else None)


# ---- detection from the session env -------------------------------------------------------------------------

def test_detect_compositor_reads_the_session_env():
    assert runtime.detect_compositor({"XDG_CURRENT_DESKTOP": "umbriel"}) == "umbriel"
    assert runtime.detect_compositor({"SWAYSOCK": "/run/user/1000/sway-ipc.1.sock"}) == "sway"
    assert runtime.detect_compositor({"NIRI_SOCKET": "/run/user/1000/niri.sock"}) == "niri"
    assert runtime.detect_compositor({"HYPRLAND_INSTANCE_SIGNATURE": "abc"}) == "hyprland"
    assert runtime.detect_compositor({"XDG_SESSION_DESKTOP": "niri"}) == "niri"


def test_detect_compositor_is_none_without_a_wayland_session():
    assert runtime.detect_compositor({}) is None
    assert runtime.detect_compositor({"XDG_CURRENT_DESKTOP": "KDE", "DISPLAY": ":0"}) is None


# ---- backend resolution ---------------------------------------------------------------------------------------

def test_auto_uses_the_sessions_compositor_when_a_backend_exists(hermes_home, monkeypatch):
    _configure(hermes_home, "bot_desktop:\n  desktop: auto\n")
    monkeypatch.setattr(runtime, "detect_compositor", lambda: "umbriel")
    assert runtime.desktop_backend() == "umbriel"
    assert runtime._launcher_script() == runtime._LAUNCHER_UMBRIEL
    assert runtime._required_for("umbriel") is runtime.UMBRIEL_BINARIES


def test_auto_sway_selects_the_sway_launcher(hermes_home, monkeypatch):
    _configure(hermes_home, "bot_desktop:\n  desktop: auto\n")
    monkeypatch.setattr(runtime, "detect_compositor", lambda: "sway")
    assert runtime.desktop_backend() == "sway"
    assert runtime._launcher_script() == runtime._LAUNCHER_SWAY
    assert runtime._required_for("sway") is runtime.SWAY_BINARIES


def test_auto_falls_to_an_installed_wayland_candidate(hermes_home, monkeypatch):
    _configure(hermes_home, "bot_desktop:\n  desktop: auto\n")
    monkeypatch.setattr(runtime, "detect_compositor", lambda: None)
    _only_installed(monkeypatch, *runtime.SWAY_BINARIES)
    assert runtime.desktop_backend() == "sway"


def test_a_detected_compositor_without_a_backend_falls_through(hermes_home, monkeypatch):
    # niri / Hyprland are recognised but have no headless backend here yet: the candidate chain decides.
    _configure(hermes_home, "bot_desktop:\n  desktop: auto\n")
    monkeypatch.setattr(runtime, "detect_compositor", lambda: "niri")
    _only_installed(monkeypatch, *runtime.UMBRIEL_BINARIES)
    assert runtime.desktop_backend() == "umbriel"


def test_auto_without_any_wayland_option_keeps_the_xfce_stack(hermes_home, monkeypatch):
    _configure(hermes_home, "bot_desktop:\n  desktop: auto\n")
    monkeypatch.setattr(runtime, "detect_compositor", lambda: None)
    _only_installed(monkeypatch)
    assert runtime.desktop_backend() == "xfce"
    assert runtime._launcher_script() == runtime._LAUNCHER
    assert runtime._required_for("xfce") is runtime.REQUIRED_BINARIES


def test_an_explicit_backend_wins_over_detection(hermes_home, monkeypatch):
    _configure(hermes_home, "bot_desktop:\n  desktop: xfce\n")
    monkeypatch.setattr(runtime, "detect_compositor", lambda: "umbriel")
    assert runtime.desktop_backend() == "xfce"


def test_an_unknown_backend_name_logs_and_uses_auto(hermes_home, monkeypatch, caplog):
    _configure(hermes_home, "bot_desktop:\n  desktop: kde\n")
    monkeypatch.setattr(runtime, "detect_compositor", lambda: "umbriel")
    with caplog.at_level("WARNING"):
        assert runtime.desktop_backend() == "umbriel"
    assert "not a known backend" in caplog.text


# ---- published env --------------------------------------------------------------------------------------------

@pytest.fixture
def wayland_screen(tmp_path, monkeypatch):
    """A running Wayland screen's published env: Xwayland's DISPLAY plus WAYLAND_DISPLAY / XDG_RUNTIME_DIR."""
    home = tmp_path / ".hermes"
    sd = home / "bot-desktop"
    sd.mkdir(parents=True)
    monkeypatch.setenv("HERMES_HOME", str(home))
    monkeypatch.setattr(runtime, "state_dir", lambda: sd)
    (sd / "launcher.pid").write_text(f"{os.getpid()} {runtime._create_time(os.getpid())}", encoding="utf-8")
    values = {"DISPLAY": ":24", "WAYLAND_DISPLAY": "wayland-0", "XDG_RUNTIME_DIR": str(sd / "xdg" / ".runtime"),
              "DBUS_SESSION_BUS_ADDRESS": f"unix:path={sd}/bus"}
    (sd / "env").write_text("".join(f"{k}={v}\n" for k, v in values.items()), encoding="utf-8")
    return values


def test_a_wayland_screen_keeps_its_own_wayland_display_for_children(wayland_screen):
    env = runtime.desktop_env({"DISPLAY": ":0", "WAYLAND_DISPLAY": "wayland-9", "PATH": "/usr/bin"})
    assert env["WAYLAND_DISPLAY"] == "wayland-0"
    assert env["XDG_RUNTIME_DIR"] == wayland_screen["XDG_RUNTIME_DIR"]
    assert env["DISPLAY"] == ":24"
    assert env["PATH"] == "/usr/bin"
