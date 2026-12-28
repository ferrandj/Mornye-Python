#!/usr/bin/env python3
"""mornye-mcp — serveur MCP au-dessus de l'API REST de Mornye-Python (/api/v1).

Lecture et analyse : recherche, métadonnées, résolution de liens, état des
jobs, historique, statistiques, santé des extensions, scan qualité et
doublons de la bibliothèque. Un seul outil agit sur l'instance :
start_download, qui met un lien en téléchargement (POST /api/v1/downloads).

Configuration par variables d'environnement :
  MORNYE_API_URL    base de l'instance Mornye (défaut http://127.0.0.1:8000,
                    le mode embarqué dans le même conteneur)
  MORNYE_WEB_TOKEN  jeton --web-token de l'instance, si activé (optionnel)
  MCP_API_KEY       si défini, le serveur MCP exige cette clé en en-tête
                    « Authorization: Bearer <clé> » sur chaque requête
                    (optionnel ; sans clé, le serveur reste ouvert, à ne
                    utiliser que sur un réseau de confiance)
"""

import json
import os
from typing import Literal

import httpx
from mcp.server.fastmcp import FastMCP
from mcp.types import ToolAnnotations

BASE = os.environ.get("MORNYE_API_URL", "http://127.0.0.1:8000").rstrip("/")
TOKEN = os.environ.get("MORNYE_WEB_TOKEN", "")
TIMEOUT = float(os.environ.get("MORNYE_MCP_TIMEOUT_S", "120"))

mcp = FastMCP("mornye-mcp", host="0.0.0.0", port=3000)


def _params(extra: dict | None = None) -> dict:
    params = dict(extra or {})
    if TOKEN:
        params["token"] = TOKEN
    return params


async def _get(path: str, params: dict | None = None) -> str:
    async with httpx.AsyncClient(timeout=TIMEOUT) as client:
        resp = await client.get(f"{BASE}{path}", params=_params(params))
    return _render(resp)


async def _post(path: str, payload: dict) -> str:
    async with httpx.AsyncClient(timeout=TIMEOUT) as client:
        resp = await client.post(f"{BASE}{path}", params=_params(), json=payload)
    return _render(resp)


def _render(resp: httpx.Response) -> str:
    try:
        data = resp.json()
    except ValueError:
        data = {"status_code": resp.status_code, "text": resp.text[:2000]}
    if resp.status_code >= 400 and isinstance(data, dict):
        data.setdefault("status_code", resp.status_code)
    return json.dumps(data, ensure_ascii=False, indent=2)


# ── Instance ─────────────────────────────────────────────────────────────


@mcp.tool()
async def mornye_info() -> str:
    """Version de l'instance Mornye, mode multi-utilisateur et état d'authentification."""
    return await _get("/api/v1/info")


@mcp.tool()
async def vpn_status() -> str:
    """État du client VPN intégré (Gluetun) : activé ou non, tunnel en
    marche ou non, fournisseur, adresse IP publique de sortie, pays et
    ville de sortie. Permet de vérifier que le trafic de Mornye passe
    bien par le VPN (Proton VPN par défaut) avant un téléchargement."""
    return await _get("/api/v1/vpn/status")


# ── Métadonnées (ne télécharge rien) ─────────────────────────────────────


@mcp.tool()
async def resolve_url(url: str, include_featuring: bool = True) -> str:
    """Résout un lien (Spotify, TIDAL, Qobuz, Deezer, Amazon…) en liste de pistes et métadonnées. Ne télécharge rien."""
    return await _post(
        "/api/v1/resolve", {"url": url, "include_featuring": include_featuring}
    )


@mcp.tool()
async def search_tracks(query: str, limit: int = 20) -> str:
    """Recherche de pistes dans le catalogue (métadonnées uniquement)."""
    return await _get("/api/v1/search", {"q": query, "limit": limit})


@mcp.tool()
async def resolve_csv(content: str, name: str = "wishlist.csv") -> str:
    """Résout le contenu d'un CSV de titres/artistes en liens. Ne télécharge rien."""
    return await _post("/api/v1/csv/resolve", {"content": content, "name": name})


# ── Téléchargements ──────────────────────────────────────────────────────


@mcp.tool(
    annotations=ToolAnnotations(
        readOnlyHint=False, destructiveHint=False, idempotentHint=False
    )
)
async def start_download(
    url: str,
    quality: (
        Literal["HI_RES_LOSSLESS", "HI_RES", "LOSSLESS", "HIGH", "LOW", "DOLBY_ATMOS"]
        | None
    ) = None,
    services: list[str] | None = None,
) -> str:
    """Lance le téléchargement d'un lien (piste, album ou playlist) sur l'instance.

    À n'appeler que si l'utilisateur demande de télécharger. Il faut un lien :
    pour un titre, passer d'abord par search_tracks ; un album ou une playlist
    entière se télécharge en entier (resolve_url en donne le contenu).

    Sans quality ni services, les réglages enregistrés dans Mornye
    s'appliquent. Les fichiers vont dans le dossier de téléchargement de
    l'instance. Répond tout de suite avec un job, sans attendre la fin :
    suivre son id avec get_download_job (done, failed…). Ne pas relancer un
    lien dont le job est encore en cours."""
    url = url.strip()
    if not url.lower().startswith(("https://", "http://", "spotify:")):
        return json.dumps(
            {
                "error": "Il faut un lien, pas un titre.",
                "detail": "Trouver le lien avec search_tracks, puis réessayer.",
            },
            ensure_ascii=False,
            indent=2,
        )
    payload: dict = {"url": url}
    if quality:
        payload["quality"] = quality
    if services:
        payload["services"] = services
    return await _post("/api/v1/downloads", payload)


@mcp.tool()
async def list_download_jobs() -> str:
    """Liste les jobs de téléchargement de l'instance (en cours et récents)."""
    return await _get("/api/v1/downloads")


@mcp.tool()
async def get_download_job(job_id: str) -> str:
    """Détail d'un job de téléchargement par son identifiant."""
    return await _get(f"/api/v1/downloads/{job_id}")


@mcp.tool()
async def download_history(limit: int = 100) -> str:
    """Historique de ce qui a réellement été téléchargé par l'instance."""
    return await _get("/api/v1/history", {"limit": limit})


@mcp.tool()
async def download_stats(year: int = 0, days: int = 0, top: int = 10) -> str:
    """Statistiques du journal de téléchargements (totaux, classements, activité). year ou days = 0 pour toute la période."""
    params: dict = {"top": top}
    if year:
        params["year"] = year
    if days:
        params["days"] = days
    return await _get("/api/v1/stats", params)


# ── Extensions ───────────────────────────────────────────────────────────


@mcp.tool()
async def list_extensions() -> str:
    """Extensions installées sur l'instance et leur fiabilité observée."""
    return await _get("/api/v1/extensions")


# ── Bibliothèque (analyses en lecture seule) ─────────────────────────────


@mcp.tool()
async def scan_library_quality(
    path: str = "/musics",
    target_quality: str = "LOSSLESS",
    recursive: bool = True,
    verify_hires: bool = False,
) -> str:
    """Liste les fichiers sous la qualité cible (lecture seule, ne modifie rien). verify_hires décode ~30 s par fichier : lent sur une grosse bibliothèque."""
    return await _post(
        "/api/v1/library/scan",
        {
            "path": path,
            "target_quality": target_quality,
            "recursive": recursive,
            "verify_hires": verify_hires,
        },
    )


@mcp.tool()
async def find_library_duplicates(
    path: str = "/musics", recursive: bool = True, match: str = "both"
) -> str:
    """Regroupe les copies d'un même enregistrement (lecture seule, ne supprime rien). match : isrc, tags ou both."""
    return await _post(
        "/api/v1/library/duplicates",
        {"path": path, "recursive": recursive, "match": match, "export_db": False},
    )


if __name__ == "__main__":
    _api_key = os.environ.get("MCP_API_KEY", "").strip()
    if _api_key:
        # Optional shared-secret gate (fork addition): when MCP_API_KEY is
        # set, every HTTP request must present it as a Bearer token.
        # Pure ASGI middleware so SSE/streaming responses pass through
        # untouched.
        import hmac

        import uvicorn
        from starlette.responses import JSONResponse

        class _ApiKeyMiddleware:
            def __init__(self, app):
                self.app = app

            async def __call__(self, scope, receive, send):
                if scope["type"] == "http":
                    headers = dict(scope.get("headers") or [])
                    auth = headers.get(b"authorization", b"").decode("latin-1")
                    presented = auth[7:] if auth.startswith("Bearer ") else ""
                    if not hmac.compare_digest(presented, _api_key):
                        response = JSONResponse(
                            {
                                "error": "unauthorized",
                                "message": "A valid MCP_API_KEY Bearer token is required",
                            },
                            status_code=401,
                            headers={"WWW-Authenticate": "Bearer"},
                        )
                        await response(scope, receive, send)
                        return
                await self.app(scope, receive, send)

        _app = mcp.streamable_http_app()
        _app.add_middleware(_ApiKeyMiddleware)
        uvicorn.run(_app, host="0.0.0.0", port=3000)
    else:
        mcp.run(transport="streamable-http")
