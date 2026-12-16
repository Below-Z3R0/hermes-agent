#!/usr/bin/env bash
# Hermes Bot Desktop — per-profile screen on headless Umbriel + wayvnc (Wayland), served over RFB.
#
# Wayland sibling of launcher.sh (bot_desktop.desktop: umbriel). Same contract as the Xfce
# version: HERMES_BD_PROFILE / _SOCKET (RFB Unix socket, 0600) / _ENV_FILE (DISPLAY,
# WAYLAND_DISPLAY, XDG_RUNTIME_DIR, DBUS_SESSION_BUS_ADDRESS, XDG_*) / _CONFIG_HOME /
# _GEOMETRY / _IDLE_CMD. HERMES_BD_DISPLAY_NUM and HERMES_BD_XAUTH are unused.
#
# Starts umbriel with WLR_BACKENDS=headless (no default output), adds a virtual output of the
# requested size (umbriel output-create), waits for Xwayland's DISPLAY and serves RFB with
# wayvnc on $HERMES_BD_SOCKET. Whatever runs on the desktop comes from umbriel's autostart.
set -euo pipefail

: "${HERMES_BD_PROFILE:?}"
: "${HERMES_BD_SOCKET:?}"
: "${HERMES_BD_ENV_FILE:?}"
: "${HERMES_BD_CONFIG_HOME:?}"
GEOM="${HERMES_BD_GEOMETRY:-1440x900}"
MODE="${GEOM}@60"

export XDG_CONFIG_HOME="$HERMES_BD_CONFIG_HOME"
export XDG_CACHE_HOME="${HERMES_BD_CACHE_HOME:-$HERMES_BD_CONFIG_HOME/.cache}"
export XDG_DATA_HOME="${HERMES_BD_DATA_HOME:-$HERMES_BD_CONFIG_HOME/.local-share}"
export XDG_STATE_HOME="${HERMES_BD_STATE_HOME:-$HERMES_BD_CONFIG_HOME/.local-state}"
export XDG_RUNTIME_DIR="${HERMES_BD_RUNTIME_DIR:-$HERMES_BD_CONFIG_HOME/.runtime}"
export LANG="${LANG:-C.UTF-8}"
export XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=umbriel XDG_SESSION_DESKTOP=umbriel
# Nothing from the human's seat leaks into the bot's.
unset SESSION_MANAGER DBUS_SESSION_BUS_ADDRESS DISPLAY XAUTHORITY WAYLAND_DISPLAY WAYLAND_SOCKET UMBRIEL_SOCKET

rm -f "$HERMES_BD_SOCKET"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$(dirname "$HERMES_BD_SOCKET")"
install -d -m 700 "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
rm -f "$XDG_RUNTIME_DIR"/wayland-* "$XDG_RUNTIME_DIR"/umbriel-*.sock

# Seed the screen's umbriel config once: autostart the desktop shell (noctalia, when installed) so the
# bot's screen looks like the real desktop. A config the user edited afterwards is left alone.
CFG_DIR="$XDG_CONFIG_HOME/umbriel"
mkdir -p "$CFG_DIR"
if [[ ! -e "$CFG_DIR/config.toml" ]]; then
  cat > "$CFG_DIR/config.toml" <<'EOF'
[general]
autostart = ["noctalia -d"]
show_cheatsheet = false
EOF
fi
# Without the marker noctalia opens its welcome wizard over the whole screen.
mkdir -p "$XDG_STATE_HOME/noctalia"
touch "$XDG_STATE_HOME/noctalia/.setup-complete"

# ---- idle self-stop (same block as launcher.sh; see there for the rationale) ----
WATCH_PID=
if [[ -n "${HERMES_BD_IDLE_CMD:-}" ]]; then
  touch "$(dirname "$HERMES_BD_ENV_FILE")/activity"
  (
    set +e
    sleeper=
    trap 'kill $sleeper 2>/dev/null; exit 0' TERM
    out="$(dirname "$HERMES_BD_ENV_FILE")/idle-watch.out"
    delay="${HERMES_BD_IDLE_FIRST_DELAY:-300}"
    while :; do
      [[ "$delay" =~ ^[0-9]+$ ]] || delay=300
      sleep "$delay" & sleeper=$!
      wait "$sleeper" || (( $? > 128 )) || { echo "idle self-stop: sleep failed; off for this screen" >&2; exit 0; }
      sleeper=
      kill -0 "$$" 2>/dev/null || exit 0
      eval "set -- $HERMES_BD_IDLE_CMD"
      HERMES_HOME="$HERMES_BD_HOME" "$@" "$$" >"$out" &
      if wait "$!"; then delay=$(<"$out"); else delay=300; fi
      [[ -n "$delay" ]] || exit 0
    done
  ) &
  WATCH_PID=$!
fi
trap 'kill "$WATCH_PID" 2>/dev/null || true' EXIT

# ---- session: private bus -> headless umbriel -> output -> Xwayland -> wayvnc ----
dbus-run-session -- bash -c '
  set -euo pipefail
  umask 077

  export WLR_BACKENDS=headless WLR_HEADLESS_OUTPUTS=0
  umbriel -c "$1" > "$XDG_RUNTIME_DIR/umbriel.log" 2>&1 &
  UMB=$!
  trap "kill $UMB 2>/dev/null || true" EXIT

  # The IPC socket name is umbriel-<WAYLAND_DISPLAY>.sock: wait for it, then derive WAYLAND_DISPLAY.
  WL=
  for _ in $(seq 1 100); do
    for s in "$XDG_RUNTIME_DIR"/umbriel-*.sock; do
      [[ -S "$s" ]] || continue
      WL=${s##*/}
      WL=${WL#umbriel-}
      WL=${WL%.sock}
      break
    done
    [[ -n "$WL" ]] && break
    kill -0 "$UMB" 2>/dev/null || { echo "umbriel exited during startup" >&2; head -40 "$XDG_RUNTIME_DIR/umbriel.log" >&2; exit 1; }
    sleep 0.1
  done
  [[ -n "$WL" ]] || { echo "umbriel did not create its IPC socket" >&2; exit 1; }
  export WAYLAND_DISPLAY="$WL"
  for _ in $(seq 1 100); do
    [[ -S "$XDG_RUNTIME_DIR/$WL" ]] && break
    sleep 0.1
  done

  umbriel output-create screen "$2" >/dev/null

  XD=
  for _ in $(seq 1 100); do
    XD=$(sed -n "s/.*Xwayland listening on DISPLAY=\(:[0-9]*\).*/\1/p" "$XDG_RUNTIME_DIR/umbriel.log" | head -1)
    [[ -n "$XD" ]] && break
    kill -0 "$UMB" 2>/dev/null || break
    sleep 0.1
  done
  if [[ -n "$XD" ]]; then
    export DISPLAY="$XD"
    for _ in $(seq 1 100); do
      [[ -S "/tmp/.X11-unix/X${XD#:}" ]] && break  # no-tmp: ok — X11 display socket, fixed by the protocol
      sleep 0.1
    done
  fi

  printf "DISPLAY=%s\nWAYLAND_DISPLAY=%s\nXDG_RUNTIME_DIR=%s\nDBUS_SESSION_BUS_ADDRESS=%s\nXDG_CONFIG_HOME=%s\nXDG_CACHE_HOME=%s\nXDG_DATA_HOME=%s\nXDG_STATE_HOME=%s\nXDG_CURRENT_DESKTOP=umbriel\nXDG_SESSION_TYPE=wayland\n" \
    "${DISPLAY:-}" "$WAYLAND_DISPLAY" "$XDG_RUNTIME_DIR" "$DBUS_SESSION_BUS_ADDRESS" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" \
    > "$HERMES_BD_ENV_FILE.tmp" && mv -f "$HERMES_BD_ENV_FILE.tmp" "$HERMES_BD_ENV_FILE"

  wayvnc -o screen "unix:$HERMES_BD_SOCKET" &
  WV=$!
  wait "$WV"
' _ "$CFG_DIR/config.toml" "$MODE"
