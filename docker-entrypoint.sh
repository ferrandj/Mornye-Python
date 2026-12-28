#!/usr/bin/env sh
set -e

# ==============================================================================
# [IDENTITY AND LOCATIONS]
#
# The image starts as root, and this block is the only thing that ever runs
# as root: it makes the data directories belong to the target user, then
# drops to that user for good — nothing below it, and nothing Mornye itself
# does, runs as root. Who the target user is:
#
#   1. Nothing set: UID/GID 1000, the image's own `mornye` user.
#   2. PUID/PGID (GUID is accepted as an alias of PGID): that UID/GID, the
#      usual convention of self-hosting images. The volumes are fixed for
#      you, so a named volume or a freshly created bind mount just works.
#   3. `user: "1234:1234"` (compose) / `--user 1234:1234` (docker run): any
#      UID/GID, no root involved at any point. The mounted directories must
#      already be writable by that UID, and PUID/PGID cannot apply — a
#      process that is not root cannot become another user.
#
# PUID=0 is the only way to keep running as root, and it is not recommended:
# the container installs and executes third-party extensions.
#
# Where things go is independent of $HOME, so none of the three needs a home
# directory that exists or is writable:
#
#   MORNYE_DATA_DIR      database, extensions, sessions, settings
#                           (default /home/mornye/.mornye)
#   MORNYE_CACHE_DIR     regenerable cache (default $MORNYE_DATA_DIR/.cache)
#   MORNYE_DOWNLOAD_DIR  where --web saves music (default ~/Music/Mornye)
# ==============================================================================
: "${MORNYE_DATA_DIR:=${HOME:-/home/mornye}/.mornye}"
export MORNYE_DATA_DIR

# ==============================================================================
# [VPN] — fork addition (ferrandj/mornye-python): VPN via a companion
# Gluetun container ("sidecar"). This image no longer bundles a VPN
# client: Gluetun runs in its OWN container (its official image) and
# Mornye shares its network namespace (compose: network_mode:
# service:gluetun), so all of Mornye's traffic — the app, its
# extensions, the MCP server — leaves through the tunnel.
#
# With MORNYE_VPN_ENABLED=1 and MORNYE_VPN_EXTERNAL=1, the web mode of
# this entrypoint is fail-closed about that tunnel:
#   - Mornye only starts once Gluetun's control server (127.0.0.1:9999,
#     reached over the shared namespace) reports a public IP;
#   - a watchdog then checks the tunnel every 15s and kills Mornye if
#     it stays down (3 consecutive failures).
# The VPN status stays visible through /api/v1/vpn/status, the web UI
# badge and the MCP vpn_status tool. See VPN.md for the compose setup.
# With MORNYE_VPN_ENABLED unset or 0, none of this runs and the
# container behaves exactly as upstream.
# ==============================================================================
vpn_enabled() {
  case "${MORNYE_VPN_ENABLED:-0}" in
    1 | true | TRUE | yes | YES) return 0 ;;
    *) return 1 ;;
  esac
}

# MORNYE_VPN_EXTERNAL=1: the tunnel is provided by a separate Gluetun
# container sharing this network namespace (network_mode: service:gluetun).
# The bundled client must NOT start; the status endpoint still reports the
# VPN through the shared control server.
vpn_external() {
  case "${MORNYE_VPN_EXTERNAL:-0}" in
    1 | true | TRUE | yes | YES) return 0 ;;
    *) return 1 ;;
  esac
}

vpn_tunnel_up() {
  # True only when Gluetun's control server reports a real public IP,
  # i.e. the tunnel is established — not merely that Gluetun answers.
  python3 - << 'PYEOF' 2>/dev/null
import json, urllib.request
try:
    with urllib.request.urlopen("http://127.0.0.1:9999/v1/publicip/ip", timeout=3) as r:
        ip = json.load(r).get("public_ip") or ""
except Exception:
    ip = ""
raise SystemExit(0 if ip else 1)
PYEOF
}

vpn_wait_for_tunnel() {
  # Up to ~3 minutes: the companion Gluetun container may still be
  # connecting when Mornye starts (depends_on only orders the starts).
  tries=0
  while [ "$tries" -lt 60 ]; do
    if vpn_tunnel_up; then
      echo "mornye: VPN tunnel is up (companion Gluetun container)."
      return 0
    fi
    tries=$((tries + 1))
    if [ $((tries % 10)) -eq 0 ]; then
      echo "mornye: waiting for the VPN tunnel… (${tries}/60)"
    fi
    sleep 3
  done
  echo "mornye: the VPN tunnel did not come up within ~3 minutes — refusing to start unprotected." >&2
  echo "mornye: check the Gluetun container's logs (WireGuard keys, server selection)." >&2
  return 1
}

vpn_watchdog() {
  # $1 = PID of the Mornye launcher. Kills it when the tunnel is lost:
  # 3 consecutive failed checks, one every 15s (~45s of outage).
  app_pid="$1"
  failures=0
  while kill -0 "$app_pid" 2>/dev/null; do
    sleep 15
    if vpn_tunnel_up; then
      failures=0
    else
      failures=$((failures + 1))
      echo "mornye: VPN tunnel check failed (${failures}/3)." >&2
      if [ "$failures" -ge 3 ]; then
        echo "mornye: VPN tunnel is down — stopping Mornye rather than running unprotected." >&2
        kill "$app_pid" 2>/dev/null || true
        sleep 5
        kill -9 "$app_pid" 2>/dev/null || true
        return 0
      fi
    fi
  done
}

# GUID is a common misspelling of PGID; honour it rather than silently fall
# back to 1000 (issue #306).
: "${PGID:=${GUID:-}}"

if [ "$(id -u)" = "0" ]; then
  run_uid="${PUID:-1000}"
  run_gid="${PGID:-1000}"
  case "$run_uid:$run_gid" in
    *[!0-9:]* | :* | *:)
      echo "mornye: PUID/PGID must be numeric, got PUID=$run_uid PGID=$run_gid." >&2
      exit 1
      ;;
  esac
  if [ "$run_uid" != "0" ]; then
    # The data directory is small and entirely ours: hand over all of it, but
    # only when the top level says it has not been done already.
    for dir in "$MORNYE_DATA_DIR" "${MORNYE_CACHE_DIR:-}" "${MORNYE_EXT_DIR:-}"; do
      [ -n "$dir" ] || continue
      mkdir -p "$dir" 2>/dev/null || true
      if [ "$(stat -c '%u:%g' "$dir" 2>/dev/null)" != "$run_uid:$run_gid" ]; then
        chown -R "$run_uid:$run_gid" "$dir" 2>/dev/null \
          || echo "mornye: could not chown $dir to $run_uid:$run_gid" >&2
      fi
    done
    # The download directory may be a whole music library, on storage where
    # root is not even allowed to chown (NFS, mergerfs): top level only,
    # never recursive, and a failure is not an error.
    for dir in "${MORNYE_DOWNLOAD_DIR:-}" /app/downloads; do
      [ -n "$dir" ] || continue
      mkdir -p "$dir" 2>/dev/null || true
      chown "$run_uid:$run_gid" "$dir" 2>/dev/null || true
    done
    exec setpriv --reuid "$run_uid" --regid "$run_gid" --clear-groups "$0" "$@"
  fi
elif [ -n "${PUID:-}${PGID:-}" ] \
  && [ "${PUID:-$(id -u)}:${PGID:-$(id -g)}" != "$(id -u):$(id -g)" ]; then
  # Started with `user:` / `--user`: already unprivileged, so PUID/PGID
  # cannot be applied. Say so, instead of failing later on a volume that
  # belongs to someone else.
  echo "mornye: PUID/PGID ask for ${PUID:-$(id -u)}:${PGID:-$(id -g)}, but the container" >&2
  echo "mornye: was started as $(id -u):$(id -g) (a \`user:\` / --user setting), which wins." >&2
  echo "mornye: Remove \`user:\` to let PUID/PGID apply, or set it to the same IDs." >&2
fi

# [VPN] The tunnel lives in the companion Gluetun container; this image
# carries no VPN client of its own anymore. Asking for a VPN without the
# external arrangement is a configuration error — fail closed rather
# than run unprotected.
if vpn_enabled && ! vpn_external; then
  echo "mornye: MORNYE_VPN_ENABLED=1 without MORNYE_VPN_EXTERNAL=1: this image no longer" >&2
  echo "mornye: bundles a VPN client. Run Gluetun as a companion container sharing this" >&2
  echo "mornye: network namespace (network_mode: service:gluetun) — see VPN.md." >&2
  exit 1
fi

# An arbitrary UID has no home of its own, and /home/mornye belongs to UID
# 1000 (or sits on a read-only root filesystem). Mornye's own data no longer
# depends on $HOME (pinned above), but Chromium, fontconfig and Node still
# expect one they can write to.
if [ ! -w "${HOME:-/nonexistent}" ]; then
  export HOME="${TMPDIR:-/tmp}/mornye-home"
  mkdir -p "$HOME" 2>/dev/null || true
fi

mkdir -p "$MORNYE_DATA_DIR" 2>/dev/null || true
if [ ! -w "$MORNYE_DATA_DIR" ]; then
  echo "mornye: $MORNYE_DATA_DIR is not writable by UID $(id -u):$(id -g)." >&2
  echo "mornye: chown the mounted directory on the host, or remove \`user:\` and" >&2
  echo "mornye: set PUID/PGID instead so it is fixed for you." >&2
fi

# ==============================================================================
# [WEB MODE]: if --web is among the arguments, skip Xvfb/Fluxbox/VNC here and
# map the app's own port instead (default 8000), not 6080/5900 (those are for
# the old VNC-based GUI).
#
# "Skip", not "never needs": uvicorn itself wants no display, but a download it
# serves can still have to solve a Turnstile challenge, and core/solver.py
# launches a real (non-headless) Chromium to do it. That browser needs an X
# server, so the solver brings one up on demand — which is cheaper than an
# Xvfb in every container that never goes near a challenge.
#
# Note the image sets DISPLAY=:99 for every mode (see the Dockerfile), so the
# solver has to check whether anything is actually listening there rather than
# trust the variable. It does; if you change either side, keep that true.
#
# Example:
# docker run --rm -it \
#   -p 8000:8000 \
#   -e MORNYE_REGISTRIES=https://example.com/my-registry.json \
#   -v "$(pwd)/downloads:/app/downloads" \
#   -v "$(pwd)/.mornye_docker:/home/mornye/.mornye" \
#   mornye --web --host 0.0.0.0 --port 8000
#
# Note: --host 0.0.0.0 is required here (not the CLI default 127.0.0.1),
# since otherwise the server only accepts connections from inside the
# container itself. That also means it's reachable by anything that can
# reach the mapped port — there is no authentication. Only publish the
# port on a network you trust, or put it behind your own auth/reverse proxy.
# ==============================================================================
for arg in "$@"; do
  if [ "$arg" = "--web" ]; then
    # [VPN] External tunnel: Mornye starts only once the companion
    # Gluetun container's tunnel is confirmed up, and a watchdog keeps
    # watch over it for the app's whole lifetime.
    if vpn_external; then
      vpn_wait_for_tunnel || exit 1
    fi
    # Fork addition (ferrandj/mornye-python): start the bundled mornye-mcp
    # server next to the web app, in the same container. This point of the
    # script is already running as the unprivileged PUID:PGID user (the
    # root pass above re-exec'd through setpriv), so the MCP server runs
    # unprivileged too. It talks to the web app over loopback.
    if [ -f /app/mcp/server.py ]; then
      MORNYE_API_URL="http://127.0.0.1:8000" python3 /app/mcp/server.py &
    fi
    if vpn_external; then
      python /app/launcher.py "$@" &
      app_pid=$!
      vpn_watchdog "$app_pid" &
      wait "$app_pid"
      exit $?
    fi
    exec python /app/launcher.py "$@"
  fi
done

rm -f /tmp/.X99-lock /tmp/.X11-unix/X99 2>/dev/null || true
# 1. Start Xvfb virtual screen (MANDATORY: required by Chromium to prevent crashing)
Xvfb :99 -screen 0 1280x900x24 -ac +extension GLX +render -noreset &
sleep 1

# ==============================================================================
# [VNC/WEB SCREEN]:
# To view Chromium's screen live in your browser or via VNC:
# 3. Run Docker with the port flag mapped: -p 6080:6080
# 4. Open your browser at: http://localhost:6080/vnc.html
#
# Example Command:
# docker run --rm -it \
#   -p 6080:6080 \
#   -v "$(pwd)/downloads:/app/downloads" \
#   -v "$(pwd)/.mornye_docker:/home/mornye/.mornye" \
#   --shm-size=1g \
#   mornye "https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT" \
#   /app/downloads -s amazon -v
# ==============================================================================

# 2. Start Fluxbox window manager to keep Chromium windows organized
fluxbox -display :99 >/dev/null 2>&1 &

# 3. Start VNC server on port 5900.
# Password is read from an environment variable (required for security).
# Example: X11VNC_PASSWORD=your_secure_password docker run ...
VNC_PASSWORD="${X11VNC_PASSWORD:-}"
if [ -n "$VNC_PASSWORD" ]; then
  x11vnc -display :99 -forever -passwd "$VNC_PASSWORD" -shared -bg -quiet
  # 4. Start noVNC bridge to view the screen from a web browser on port 6080
  websockify --web=/usr/share/novnc --daemon 6080 localhost:5900 >/dev/null 2>&1
else
  echo "VNC/noVNC services disabled: X11VNC_PASSWORD not set."
  echo "Set X11VNC_PASSWORD environment variable to enable screen viewing."
fi

export TS_DEBUG_VISIBLE=1

if [ "$#" -eq 0 ]; then
  echo "Mornye Docker image: pass a URL and output directory as arguments,"
  echo "or run the web GUI with: mornye --web --host 0.0.0.0 --port 8000"
  echo "Example (CLI download):"
  echo "  docker run --rm -it \\"
  echo "    -p 6080:6080 \\"
  echo "    -v \"\$(pwd)/downloads:/app/downloads\" \\"
  echo "    -v \"\$(pwd)/.mornye_docker:/home/mornye/.mornye\" \\"
  echo "    --shm-size=1g \\"
  echo "    mornye \"https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPWqT\" \\"
  echo "    /app/downloads -s amazon -v"
  echo
  exec mornye --help
fi

exec python /app/launcher.py "$@"