# Built-in VPN (fork addition)

This fork can route **all** of the container's traffic — the Mornye app,
its extensions and the bundled MCP server — through a VPN, using a
[Gluetun](https://github.com/qdm12/gluetun) client (pinned version, see
the `Dockerfile`) that is started by `docker-entrypoint.sh` before
Mornye. It is **off by default**; with it off, the image behaves exactly
like upstream.

Fail-closed by design: Gluetun applies its blocking firewall before it
connects, and the entrypoint refuses to start Mornye if the VPN client
cannot come up. If the tunnel drops, Gluetun's firewall keeps blocking
egress — the container never falls back to the direct connection.

## Enabling it (Proton VPN, WireGuard)

1. In your Proton account (`account.proton.me` → *Downloads* →
   *WireGuard configuration*), create a configuration and note the two
   values from its `[Interface]` section: `PrivateKey` and `Address`.
   (Gluetun picks the actual server itself from Proton's server list;
   the optional country filter below replaces the per-server choice.)
2. Give the container the privileges a tunnel needs, plus the settings:

```yaml
services:
  mornye:
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun:/dev/net/tun
    environment:
      MORNYE_VPN_ENABLED: "1"
      WIREGUARD_PRIVATE_KEY: ${WIREGUARD_PRIVATE_KEY}   # keep this in a secret/env file
      WIREGUARD_ADDRESSES: ${WIREGUARD_ADDRESSES}       # e.g. 10.2.0.2/32
      # MORNYE_VPN_COUNTRIES: Switzerland              # optional
      # MORNYE_VPN_PROVIDER: protonvpn                 # default; any Gluetun provider works
```

3. Start the container as root (the default — do **not** use a `user:`
   setting; the entrypoint needs one root pass to set the tunnel up,
   then drops to PUID:PGID as usual).

On startup the container log shows either
`mornye: VPN is up — the container's public IP is now <ip>.` or an error
with the last Gluetun log lines. Gluetun's own log is kept at
`/tmp/gluetun.log` inside the container, and its control server listens
on `127.0.0.1:9999` (container-local only).

## Seeing the VPN state

- **Web GUI**: a badge at the bottom-right of the window shows the state
  at all times — grey « VPN désactivé », green « VPN actif · provider ·
  exit IP · country », red « VPN en erreur » — refreshed every 30 s
  (`mornye/frontend/vpn-badge.js`).
- **API**: `GET /api/v1/vpn/status` returns the same state as JSON
  (`enabled`, `running`, `provider`, `public_ip`, `country`, `city`,
  `organization`, `error`).
- **MCP**: the bundled MCP server exposes it as the `vpn_status` tool.

Notes:

- WireGuard only in this integration (`VPN_TYPE` is forced); the
  provider defaults to Proton VPN but any Gluetun WireGuard provider
  works through `MORNYE_VPN_PROVIDER` and its usual Gluetun variables.
- The web UI (8000) and the MCP server (3000) stay reachable through the
  published ports: the entrypoint passes them to Gluetun as
  `FIREWALL_INPUT_PORTS`.
- `NET_ADMIN` + `/dev/net/tun` are a real privilege increase for this
  container. That is the price of an in-container tunnel; if you would
  rather not pay it, run Gluetun as a separate container and share its
  network namespace instead (`network_mode: service:gluetun`) — the
  built-in client is a convenience, not a requirement.
