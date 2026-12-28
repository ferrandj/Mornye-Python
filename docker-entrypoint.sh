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
# [VPN] — fork addition (ferrandj/mornye-python): optional built-in VPN.
#
# When MORNYE_VPN_ENABLED=1, the bundled Gluetun client (see Dockerfile)
# is started AS ROOT, before Mornye, and Mornye only starts once
# Gluetun's firewall is in place: all of the container's traffic — the
# app, its extensions, the MCP server — then leaves through the VPN, and
# if the VPN cannot start the container exits instead of running
# unprotected (fail-closed). Default provider is Proton VPN over
# WireGuard; what it needs from the environment:
#
#   WIREGUARD_PRIVATE_KEY   the PrivateKey of a Proton WireGuard config
#   WIREGUARD_ADDRESSES     its Address (e.g. 10.2.0.2/32)
#   MORNYE_VPN_COUNTRIES    optional SERVER_COUNTRIES filter for Gluetun
#   MORNYE_VPN_PROVIDER     Gluetun provider name (default protonvpn)
#
# The container must start as root (the default) and be given NET_ADMIN
# and /dev/net/tun — see VPN.md. With MORNYE_VPN_ENABLED unset or 0, none
# of this runs and the container behaves exactly as upstream.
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

vpn_control_up() {
  python3 - << 'PYEOF' 2>/dev/null
import urllib.request, urllib.error
try:
    urllib.request.urlopen("http://127.0.0.1:9999/v1/publicip/ip", timeout=2)
    up = True
except urllib.error.HTTPError:
    up = True  # any HTTP answer means the control server is listening
except Exception:
    up = False
raise SystemExit(0 if up else 1)
PYEOF
}

vpn_public_ip() {
  python3 - << 'PYEOF' 2>/dev/null
import json, urllib.request
try:
    with urllib.request.urlopen("http://127.0.0.1:9999/v1/publicip/ip", timeout=5) as r:
        print(json.load(r).get("public_ip") or "")
except Exception:
    print("")
PYEOF
}

start_gluetun() {
  if [ -z "${WIREGUARD_PRIVATE_KEY:-}" ] || [ -z "${WIREGUARD_ADDRESSES:-}" ]; then
    echo "mornye: MORNYE_VPN_ENABLED=1 but WIREGUARD_PRIVATE_KEY / WIREGUARD_ADDRESSES are not set." >&2
    echo "mornye: create a WireGuard configuration in your Proton account and pass both values (see VPN.md)." >&2
    return 1
  fi
  echo "mornye: starting the built-in VPN (Gluetun, provider ${MORNYE_VPN_PROVIDER:-protonvpn}, WireGuard)…"
  export VPN_SERVICE_PROVIDER="${MORNYE_VPN_PROVIDER:-protonvpn}"
  export VPN_TYPE=wireguard
  export HTTP_CONTROL_SERVER_ADDRESS="127.0.0.1:9999"
  # Gluetun v3.41.4 panics with a nil-pointer dereference in its pprof
  # setup when these rates are unset (they have no built-in default).
  # 0 disables profiling; the values only need to exist.
  export PPROF_ENABLED="${PPROF_ENABLED:-false}"
  export PPROF_BLOCK_PROFILE_RATE="${PPROF_BLOCK_PROFILE_RATE:-0}"
  export PPROF_MUTEX_PROFILE_RATE="${PPROF_MUTEX_PROFILE_RATE:-0}"
  export FIREWALL_INPUT_PORTS="8000,3000"
  if [ -n "${MORNYE_VPN_COUNTRIES:-}" ]; then
    export SERVER_COUNTRIES="$MORNYE_VPN_COUNTRIES"
  fi
  /usr/local/bin/gluetun > /tmp/gluetun.log 2>&1 &
  gluetun_pid=$!
  # Gluetun applies its blocking firewall before connecting, so once it
  # answers, no traffic can leak: safe to proceed. Fail closed otherwise.
  waited=0
  while [ "$waited" -lt 90 ]; do
    if ! kill -0 "$gluetun_pid" 2>/dev/null; then
      echo "mornye: Gluetun exited during startup; last log lines:" >&2
      tail -n 20 /tmp/gluetun.log >&2 || true
      return 1
    fi
    if vpn_control_up; then
      pub_ip="$(vpn_public_ip)"
      if [ -n "$pub_ip" ]; then
        echo "mornye: VPN is up — the container's public IP is now $pub_ip."
      else
        echo "mornye: VPN client is up (public IP not confirmed yet; egress stays blocked until the tunnel carries traffic)."
      fi
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  echo "mornye: Gluetun did not come up within 90s; last log lines:" >&2
  tail -n 20 /tmp/gluetun.log >&2 || true
  return 1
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
    if vpn_enabled && ! vpn_external; then
      start_gluetun || exit 1
      export MORNYE_VPN_STARTED=1
    fi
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

# [VPN] final pass: the root pass above starts Gluetun before dropping
# privileges. If that never happened (PUID=0 keeps a single root pass;
# a `user:` start can never set up a tunnel), start it here as root or
# refuse to run unprotected.
if vpn_enabled && ! vpn_external && [ -z "${MORNYE_VPN_STARTED:-}" ]; then
  if [ "$(id -u)" = "0" ]; then
    start_gluetun || exit 1
    export MORNYE_VPN_STARTED=1
  else
    echo "mornye: MORNYE_VPN_ENABLED=1 but the VPN was not started: the container" >&2
    echo "mornye: must start as root (no \`user:\` setting) so Gluetun can set up the tunnel." >&2
    exit 1
  fi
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
    # Fork addition (ferrandj/mornye-python): start the bundled mornye-mcp
    # server next to the web app, in the same container. This point of the
    # script is already running as the unprivileged PUID:PGID user (the
    # root pass above re-exec'd through setpriv), so the MCP server runs
    # unprivileged too. It talks to the web app over loopback.
    if [ -f /app/mcp/server.py ]; then
      MORNYE_API_URL="http://127.0.0.1:8000" python3 /app/mcp/server.py &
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