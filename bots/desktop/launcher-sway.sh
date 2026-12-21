#!/usr/bin/env bash
# Hermes Bot Desktop — per-profile screen on headless sway (wlroots) + wayvnc (RFB).
#
# Wayland sibling of launcher.sh (bot_desktop.desktop: sway). Same contract as the Xfce
# version: HERMES_BD_PROFILE / _SOCKET (RFB Unix socket, 0600) / _ENV_FILE (DISPLAY,
# WAYLAND_DISPLAY, XDG_RUNTIME_DIR, DBUS_SESSION_BUS_ADDRESS, XDG_*) / _CONFIG_HOME /
# _GEOMETRY / _IDLE_CMD. HERMES_BD_DISPLAY_NUM and HERMES_BD_XAUTH are unused.
#
# Starts sway with WLR_BACKENDS=headless (no default output), creates HEADLESS-1 with
# `swaymsg create_output`, resizes it to geometry, reads Xwayland's DISPLAY from a shell sway
# spawned and serves RFB with wayvnc -o HEADLESS-1 on $HERMES_BD_SOCKET.
set -euo pipefail

: "${HERMES_BD_PROFILE:?}"
: "${HERMES_BD_SOCKET:?}"
: "${HERMES_BD_ENV_FILE:?}"
: "${HERMES_BD_CONFIG_HOME:?}"
GEOM="${HERMES_BD_GEOMETRY:-1440x900}"

export XDG_CONFIG_HOME="$HERMES_BD_CONFIG_HOME"
export XDG_CACHE_HOME="${HERMES_BD_CACHE_HOME:-$HERMES_BD_CONFIG_HOME/.cache}"
export XDG_DATA_HOME="${HERMES_BD_DATA_HOME:-$HERMES_BD_CONFIG_HOME/.local-share}"
export XDG_STATE_HOME="${HERMES_BD_STATE_HOME:-$HERMES_BD_CONFIG_HOME/.local-state}"
export XDG_RUNTIME_DIR="${HERMES_BD_RUNTIME_DIR:-$HERMES_BD_CONFIG_HOME/.runtime}"
export LANG="${LANG:-C.UTF-8}"
export XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=sway XDG_SESSION_DESKTOP=sway
# Nothing from the human's seat leaks into the bot's.
unset SESSION_MANAGER DBUS_SESSION_BUS_ADDRESS DISPLAY XAUTHORITY WAYLAND_DISPLAY WAYLAND_SOCKET SWAYSOCK UMBRIEL_SOCKET

rm -f "$HERMES_BD_SOCKET"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$(dirname "$HERMES_BD_SOCKET")"
install -d -m 700 "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
rm -f "$XDG_RUNTIME_DIR"/wayland-* "$XDG_RUNTIME_DIR"/sway-ipc.*.sock

# Minimal sway config: Xwayland for X11 apps; no default config is read (we pass -c).
CFG="$XDG_CONFIG_HOME/sway/config"
mkdir -p "$(dirname "$CFG")"
if [[ ! -e "$CFG" ]]; then
  cat > "$CFG" <<'EOF'
xwayland enable
EOF
fi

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

# ---- session: private bus -> headless sway -> HEADLESS-1 -> Xwayland -> wayvnc ----
# sway sets DISPLAY in the env of everything it spawns once Xwayland is up; this helper writes it to $1.
SPAWN="$XDG_RUNTIME_DIR/sway-display.sh"
cat > "$SPAWN" <<'EOF'
#!/bin/sh
printf '%s' "${DISPLAY:-}" > "$1"
EOF
chmod +x "$SPAWN"

dbus-run-session -- bash -c '
  set -euo pipefail
  umask 077

  export WLR_BACKENDS=headless WLR_HEADLESS_OUTPUTS=0
  sway -c "$1" > "$XDG_RUNTIME_DIR/sway.log" 2>&1 &
  SW=$!
  trap "kill $SW 2>/dev/null || true" EXIT

  SOCK=
  for _ in $(seq 1 100); do
    for s in "$XDG_RUNTIME_DIR"/sway-ipc.*.sock; do
      [[ -S "$s" ]] || continue
      SOCK=$s
      break
    done
    [[ -n "$SOCK" ]] && break
    kill -0 "$SW" 2>/dev/null || { echo "sway exited during startup" >&2; head -40 "$XDG_RUNTIME_DIR/sway.log" >&2; exit 1; }
    sleep 0.1
  done
  [[ -n "$SOCK" ]] || { echo "sway did not create its IPC socket" >&2; exit 1; }
  export SWAYSOCK="$SOCK"

  WL=
  for _ in $(seq 1 100); do
    for s in "$XDG_RUNTIME_DIR"/wayland-*; do
      [[ -S "$s" && "$s" != *.lock ]] || continue
      WL=${s##*/}
      break
    done
    [[ -n "$WL" ]] && break
    sleep 0.1
  done
  [[ -n "$WL" ]] || { echo "sway did not create its wayland socket" >&2; exit 1; }
  export WAYLAND_DISPLAY="$WL"

  swaymsg create_output >/dev/null
  swaymsg "output HEADLESS-1 resolution $2" >/dev/null

  # DISPLAY from Xwayland: a shell sway spawns inherits it once Xwayland is up (sway sets it then).
  XF="$XDG_RUNTIME_DIR/xdisplay"
  rm -f "$XF"
  swaymsg "exec $XDG_RUNTIME_DIR/sway-display.sh $XF" >/dev/null
  XD=
  for _ in $(seq 1 100); do
    XD=$(cat "$XF" 2>/dev/null || true)
    [[ -n "$XD" ]] && break
    sleep 0.1
  done
  if [[ -n "$XD" ]]; then
    export DISPLAY="$XD"
    for _ in $(seq 1 100); do
      [[ -S "/tmp/.X11-unix/X${XD#:}" ]] && break  # no-tmp: ok — X11 display socket, fixed by the protocol
      sleep 0.1
    done
  fi

  printf "DISPLAY=%s\nWAYLAND_DISPLAY=%s\nXDG_RUNTIME_DIR=%s\nDBUS_SESSION_BUS_ADDRESS=%s\nXDG_CONFIG_HOME=%s\nXDG_CACHE_HOME=%s\nXDG_DATA_HOME=%s\nXDG_STATE_HOME=%s\nSWAYSOCK=%s\nXDG_CURRENT_DESKTOP=sway\nXDG_SESSION_TYPE=wayland\n" \
    "${DISPLAY:-}" "$WAYLAND_DISPLAY" "$XDG_RUNTIME_DIR" "$DBUS_SESSION_BUS_ADDRESS" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$SWAYSOCK" \
    > "$HERMES_BD_ENV_FILE.tmp" && mv -f "$HERMES_BD_ENV_FILE.tmp" "$HERMES_BD_ENV_FILE"

  wayvnc -o HEADLESS-1 "unix:$HERMES_BD_SOCKET" &
  WV=$!
  wait "$WV"
' _ "$CFG" "$GEOM"
