"""The bundled MCP server's start_download tool, and what it lands on.

mcp/ is not part of the package and its `mcp` dependency is only installed in
the Docker image, so the two names server.py imports are stood in for here.
"""

from __future__ import annotations

import asyncio
import importlib.util
import json
import sys
from pathlib import Path
from types import ModuleType, SimpleNamespace

import httpx
import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from mornye.webapi import ApiDeps, build_v1_router

SERVER = Path(__file__).resolve().parents[1] / "mcp" / "server.py"
LINK = "https://open.spotify.com/album/x"


class _FastMCP:
    def __init__(self, *_args, **_kwargs) -> None:
        self.tools: list[str] = []

    def tool(self, **_kwargs):
        def register(function):
            self.tools.append(function.__name__)
            return function

        return register


@pytest.fixture
def server(monkeypatch):
    fastmcp = ModuleType("mcp.server.fastmcp")
    fastmcp.FastMCP = _FastMCP
    types = ModuleType("mcp.types")
    types.ToolAnnotations = SimpleNamespace
    for name, module in {
        "mcp": ModuleType("mcp"),
        "mcp.server": ModuleType("mcp.server"),
        "mcp.server.fastmcp": fastmcp,
        "mcp.types": types,
    }.items():
        monkeypatch.setitem(sys.modules, name, module)
    spec = importlib.util.spec_from_file_location("mornye_mcp_server", SERVER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _answer(monkeypatch, server, status: int, body: dict) -> list[httpx.Request]:
    sent: list[httpx.Request] = []

    def handler(request: httpx.Request) -> httpx.Response:
        sent.append(request)
        return httpx.Response(status, json=body)

    client = httpx.AsyncClient
    monkeypatch.setattr(
        server.httpx,
        "AsyncClient",
        lambda **kwargs: client(transport=httpx.MockTransport(handler), **kwargs),
    )
    return sent


def test_start_download_queues_the_link_and_returns_the_job(server, monkeypatch):
    sent = _answer(monkeypatch, server, 202, {"id": "job-1", "status": "queued"})

    answer = json.loads(asyncio.run(server.start_download(f" {LINK} ")))

    assert "start_download" in server.mcp.tools
    assert answer == {"id": "job-1", "status": "queued"}
    assert (sent[0].method, sent[0].url.path) == ("POST", "/api/v1/downloads")
    # Nothing the caller did not choose: the saved Settings apply.
    assert json.loads(sent[0].content) == {"url": LINK}


def test_start_download_forwards_quality_and_services(server, monkeypatch):
    sent = _answer(monkeypatch, server, 202, {"id": "job-1"})

    asyncio.run(server.start_download(LINK, "HI_RES_LOSSLESS", ["qobuz"]))

    assert json.loads(sent[0].content) == {
        "url": LINK,
        "quality": "HI_RES_LOSSLESS",
        "services": ["qobuz"],
    }


def test_start_download_refuses_a_title(server, monkeypatch):
    sent = _answer(monkeypatch, server, 202, {})

    answer = json.loads(asyncio.run(server.start_download("Everlong Foo Fighters")))

    assert "error" in answer
    assert sent == []


def test_start_download_reports_a_refusal(server, monkeypatch):
    _answer(monkeypatch, server, 429, {"error": "Too many downloads already queued."})

    answer = json.loads(asyncio.run(server.start_download(LINK)))

    assert answer["status_code"] == 429


# ── The route behind it, in single-user mode ──────────────────────────────


def _submitted(body: dict) -> dict:
    seen: dict = {}

    class Adapter:
        async def submit_download(self, payload: dict) -> dict:
            seen.update(payload)
            return {"id": "job-1", "status": "QUEUED"}

    api = SimpleNamespace(
        download_dir="/srv/music",
        load_settings=lambda: {
            "quality": "HI_RES_LOSSLESS",
            "services": ["tidal", "qobuz"],
            "preferred_service": "qobuz",
        },
    )
    app = FastAPI()
    app.include_router(
        build_v1_router(ApiDeps(api_for=lambda _request: api, adapter=Adapter()))
    )
    response = TestClient(app).post("/api/v1/downloads", json={"url": LINK, **body})
    assert response.status_code == 202
    return seen


def test_a_bare_link_follows_the_saved_settings():
    seen = _submitted({})

    assert seen["output_dir"] == "/srv/music"
    assert seen["quality"] == "HI_RES_LOSSLESS"
    assert seen["services"] == ["qobuz", "tidal"]


def test_what_the_request_names_wins():
    seen = _submitted(
        {"quality": "LOSSLESS", "services": ["deezer"], "output_dir": "/elsewhere"}
    )

    assert seen["output_dir"] == "/elsewhere"
    assert seen["quality"] == "LOSSLESS"
    assert seen["services"] == ["deezer"]
