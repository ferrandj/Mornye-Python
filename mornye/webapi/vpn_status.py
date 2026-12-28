"""webapi/vpn_status.py — fork addition (ferrandj/mornye-python).

Status of the optional built-in VPN client (Gluetun — see VPN.md and
docker-entrypoint.sh). When the VPN is enabled, the entrypoint runs
Gluetun's control server on 127.0.0.1:8001 inside the container; this
module asks it where the container's traffic currently exits, so the
web GUI (badge in mornye/frontend/vpn-badge.js) and the MCP server
(`vpn_status` tool) can show whether the VPN is actually in use.

Read-only, standard library only, and defensive: any failure to reach
the control server is reported as data, never raised.
"""

from __future__ import annotations

import json
import os
import urllib.request
from typing import Any

_CONTROL_BASE = "http://127.0.0.1:8001/v1"
_TRUTHY = {"1", "true", "yes", "on"}


def vpn_enabled() -> bool:
    return os.environ.get("MORNYE_VPN_ENABLED", "0").strip().lower() in _TRUTHY


def _get_json(path: str, timeout: float = 3.0) -> dict[str, Any] | None:
    try:
        with urllib.request.urlopen(_CONTROL_BASE + path, timeout=timeout) as resp:
            data = json.load(resp)
    except Exception:
        return None
    return data if isinstance(data, dict) else None


def get_vpn_status() -> dict[str, Any]:
    """Where does this container's traffic exit right now?

    Keys are stable whether the VPN is off, on, or broken: `enabled`,
    `running`, `provider`, `public_ip`, `country`, `city`,
    `organization`, `error`.
    """
    enabled = vpn_enabled()
    status: dict[str, Any] = {
        "enabled": enabled,
        "running": False,
        "provider": (
            os.environ.get("MORNYE_VPN_PROVIDER", "protonvpn") if enabled else None
        ),
        "public_ip": None,
        "country": None,
        "city": None,
        "organization": None,
        "error": None,
    }
    if not enabled:
        return status
    ip_info = _get_json("/publicip/ip")
    if ip_info and ip_info.get("public_ip"):
        status.update(
            running=True,
            public_ip=ip_info.get("public_ip"),
            country=ip_info.get("country"),
            city=ip_info.get("city"),
            organization=ip_info.get("organization"),
        )
        return status
    vpn = _get_json("/vpn/status")
    if vpn is not None:
        status["running"] = str(vpn.get("status", "")).lower() == "running"
        if not status["running"]:
            status["error"] = "Gluetun answers but the tunnel is not running."
    else:
        status["error"] = "Gluetun control server unreachable (127.0.0.1:8001)."
    return status
