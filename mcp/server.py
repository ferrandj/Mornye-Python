#!/usr/bin/env python3
"""mornye-mcp — serveur MCP au-dessus de l'API REST de Mornye-Python (/api/v1).

Outils volontairement limités à la lecture et à l'analyse :
recherche, métadonnées, résolution de liens, état des jobs, historique,
statistiques, santé des extensions, scan qualité et doublons de la
bibliothèque. Il n'y a PAS d'outil pour lancer un téléchargement
(POST /api/v1/downloads n'est pas exposé) : les téléchargements se lancent
depuis l'interface web de Mornye, par l'utilisateur.

Configuration par variables d'environnement :
  MORNYE_API_URL    base de l'instance Mornye (défaut http://127.0.0.1:8000,
                    le mode embarqué dans le même conteneur)
  MORNYE_WEB_TOKEN  jeton --web-token de l'instance, si activé (optionnel)
"""

import json
import os

import httpx
from mcp.server.fastmcp import FastMCP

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
        resp = await client.post(
            f"{BASE}{path}", params=_params(), json=payload
        )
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


# ── Téléchargements : lecture seule (état, historique, stats) ────────────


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
    mcp.run(transport="streamable-http")
