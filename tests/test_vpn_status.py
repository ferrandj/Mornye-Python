"""Fork addition (ferrandj/mornye-python): the built-in VPN status.

Covers mornye/webapi/vpn_status.py only: disabled by default, and the
Gluetun control-server answers mapped onto the stable status shape.
No network: urllib.request.urlopen is stubbed.
"""

from __future__ import annotations

import io
import json

import pytest

from mornye.webapi import vpn_status


class _Resp(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


def _stub_urlopen(monkeypatch, mapping):
    def fake(url, timeout=None):
        for suffix, payload in mapping.items():
            if url.endswith(suffix):
                if payload is None:
                    raise OSError("unreachable")
                return _Resp(json.dumps(payload).encode())
        raise OSError("unexpected url: " + url)

    monkeypatch.setattr(vpn_status.urllib.request, "urlopen", fake)


def test_disabled_by_default(monkeypatch):
    monkeypatch.delenv("MORNYE_VPN_ENABLED", raising=False)
    status = vpn_status.get_vpn_status()
    assert status["enabled"] is False
    assert status["running"] is False
    assert status["provider"] is None
    assert status["public_ip"] is None


def test_running_with_public_ip(monkeypatch):
    monkeypatch.setenv("MORNYE_VPN_ENABLED", "1")
    _stub_urlopen(
        monkeypatch,
        {
            "/publicip/ip": {
                "public_ip": "185.244.31.10",
                "country": "Switzerland",
                "city": "Zurich",
                "organization": "Proton AG",
            }
        },
    )
    status = vpn_status.get_vpn_status()
    assert status["enabled"] is True
    assert status["running"] is True
    assert status["provider"] == "protonvpn"
    assert status["public_ip"] == "185.244.31.10"
    assert status["country"] == "Switzerland"
    assert status["error"] is None


def test_enabled_but_control_server_down(monkeypatch):
    monkeypatch.setenv("MORNYE_VPN_ENABLED", "1")
    _stub_urlopen(monkeypatch, {"/publicip/ip": None, "/vpn/status": None})
    status = vpn_status.get_vpn_status()
    assert status["enabled"] is True
    assert status["running"] is False
    assert status["error"] and "unreachable" in status["error"]


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-q"]))
