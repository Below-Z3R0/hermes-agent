"""Bot Desktop desktop backends: ``bot_desktop.desktop`` = ``xfce`` (default) | ``umbriel`` (headless Wayland).

The umbriel backend swaps the launcher script (launcher-umbriel.sh), the binary probe and the env the screen
publishes (its own WAYLAND_DISPLAY / XDG_RUNTIME_DIR beside Xwayland's DISPLAY). Everything downstream — RFB
socket, lease, viewer, thumbnail — keeps the xfce contract.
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


def test_desktop_backend_defaults_to_xfce(hermes_home):
    assert runtime.desktop_backend() == "xfce"
    assert runtime._launcher_script() == runtime._LAUNCHER
    assert runtime._required_for("xfce") is runtime.REQUIRED_BINARIES


def test_desktop_backend_umbriel_selects_its_launcher(hermes_home):
    _configure(hermes_home, "bot_desktop:\n  desktop: umbriel\n")
    assert runtime.desktop_backend() == "umbriel"
    assert runtime._launcher_script() == runtime._LAUNCHER_UMBRIEL
    assert runtime._required_for("umbriel") is runtime.UMBRIEL_BINARIES


def test_an_unknown_desktop_name_falls_back_to_xfce(hermes_home):
    _configure(hermes_home, "bot_desktop:\n  desktop: sway\n")
    assert runtime.desktop_backend() == "xfce"


@pytest.fixture
def wayland_screen(tmp_path, monkeypatch):
    """A running umbriel screen's published env: Xwayland's DISPLAY plus WAYLAND_DISPLAY / XDG_RUNTIME_DIR."""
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
