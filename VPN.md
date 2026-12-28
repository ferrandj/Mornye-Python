# VPN via a companion Gluetun container (fork addition)

Mornye can route **all** of its traffic — the app, its extensions and
the bundled MCP server — through a VPN. The VPN client is **not**
bundled in this image: [Gluetun](https://github.com/qdm12/gluetun)
runs in its **own container** (its official image, built for exactly
that), and Mornye shares Gluetun's network namespace, so everything
Mornye sends or receives passes through the tunnel.

Fail-closed, twice over:

- Gluetun applies its blocking firewall before it connects, and keeps
  blocking egress if the tunnel drops — no fallback to the direct
  connection inside the shared namespace.
- Mornye's entrypoint supervises the tunnel (web mode): Mornye only
  starts once Gluetun's control server reports a public IP, and a
  watchdog checks the tunnel every 15 s and **stops Mornye** if it
  stays down (3 consecutive failures). Asking for a VPN without the
  companion container (`MORNYE_VPN_ENABLED=1` without
  `MORNYE_VPN_EXTERNAL=1`) makes the container exit with an
  explanation instead of running unprotected.

## Setup (Proton VPN, WireGuard)

1. In your Proton account (`account.proton.me` → *Downloads* →
   *WireGuard configuration*), create a configuration and note the two
   values from its `[Interface]` section: `PrivateKey` and `Address`.
   Gluetun picks the actual server itself from Proton's server list;
   `SERVER_COUNTRIES` on the Gluetun service can narrow the choice.
2. Run the two services together — the published ports move to the
   Gluetun service (Docker publishes them on the namespace owner):

```yaml
services:
  gluetun:
    image: qmcgaw/gluetun:v3.41.4
    restart: unless-stopped
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun:/dev/net/tun
    environment:
      VPN_SERVICE_PROVIDER: protonvpn
      VPN_TYPE: wireguard
      WIREGUARD_PRIVATE_KEY: ${WIREGUARD_PRIVATE_KEY}   # secret/env file
      WIREGUARD_ADDRESSES: ${WIREGUARD_ADDRESSES}       # e.g. 10.2.0.2/32
      HTTP_CONTROL_SERVER_ADDRESS: 127.0.0.1:8001
      # SERVER_COUNTRIES: France                        # optional
    ports:
      - "127.0.0.1:10461:8000"   # Mornye web UI
      - "127.0.0.1:10462:3000"   # Mornye MCP

  mornye:
    image: ghcr.io/ferrandj/mornye-python:latest
    network_mode: service:gluetun
    depends_on:
      - gluetun
    environment:
      MORNYE_VPN_ENABLED: "1"
      MORNYE_VPN_EXTERNAL: "1"
      # …plus Mornye's own settings (MORNYE_WEB_TOKEN, directories…)
```

Notes:

- The control server address must stay `127.0.0.1:8001` (Gluetun's own default;
  port 9999 is Gluetun's internal healthcheck server and would collide): Mornye's
  status endpoint and watchdog query it there, over the shared
  loopback.
- `depends_on` only orders the starts; the entrypoint's wait absorbs
  the difference (up to ~3 minutes) and Mornye serves nothing before
  the tunnel is confirmed.
- If the Gluetun container is recreated, recreate Mornye too — a
  shared network namespace dies with its owner (a plain stack
  redeploy does this for you).

## Seeing the VPN state

- **Web GUI**: a badge at the bottom-right of the window shows the state
  at all times — grey « VPN désactivé », green « VPN actif · provider ·
  exit IP · country », red « VPN en erreur » — refreshed every 30 s
  (`mornye/frontend/vpn-badge.js`).
- **API**: `GET /api/v1/vpn/status` returns the same state as JSON
  (`enabled`, `running`, `provider`, `public_ip`, `country`, `city`,
  `organization`, `error`).
- **MCP**: the bundled MCP server exposes it as the `vpn_status` tool.
