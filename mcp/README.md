# mornye-mcp (embarqué dans ce fork)

Serveur MCP livré **dans la même image** que Mornye-Python : le
`docker-entrypoint.sh` du fork le démarre à côté du mode `--web`, dans le
même conteneur. Il parle à l'API REST `/api/v1` de Mornye en loopback
(`http://127.0.0.1:8000`) et écoute sur le port **3000** (chemin `/mcp`).

## Outils (13)

| Outil | Endpoint Mornye | Effet |
| --- | --- | --- |
| `mornye_info` | `GET /api/v1/info` | version, mode, authentification |
| `vpn_status` | `GET /api/v1/vpn/status` | VPN intégré : activé ?, tunnel ?, IP et pays de sortie |
| `resolve_url` | `POST /api/v1/resolve` | lien → pistes et métadonnées, ne télécharge rien |
| `search_tracks` | `GET /api/v1/search` | recherche catalogue |
| `resolve_csv` | `POST /api/v1/csv/resolve` | CSV de titres → liens, ne télécharge rien |
| `start_download` | `POST /api/v1/downloads` | **lance le téléchargement** d'un lien, répond avec un job à suivre |
| `list_download_jobs` | `GET /api/v1/downloads` | jobs de l'instance |
| `get_download_job` | `GET /api/v1/downloads/{id}` | détail d'un job |
| `download_history` | `GET /api/v1/history` | ce qui a été téléchargé |
| `download_stats` | `GET /api/v1/stats` | totaux, classements, activité |
| `list_extensions` | `GET /api/v1/extensions` | extensions installées et fiabilité |
| `scan_library_quality` | `POST /api/v1/library/scan` | fichiers sous la qualité cible (lecture seule) |
| `find_library_duplicates` | `POST /api/v1/library/duplicates` | doublons d'enregistrement (lecture seule) |

`start_download` est le seul outil qui agit sur l'instance ; tous les autres
sont en lecture seule (pause, reprise et annulation ne sont pas exposées).
Il prend `url` (piste, album ou playlist) et, en option, `quality` et
`services`. Sans eux, les réglages enregistrés dans Mornye s'appliquent. Les
fichiers vont toujours dans le dossier de téléchargement de l'instance : le
client MCP ne peut pas en choisir un autre.

Le port 3000 n'a **pas d'authentification** : qui peut l'atteindre peut lancer
des téléchargements. Le garder sur `127.0.0.1` ou derrière un proxy
authentifié, jamais ouvert directement sur Internet.

## Configuration

| Variable | Défaut | Rôle |
| --- | --- | --- |
| `MORNYE_API_URL` | `http://127.0.0.1:8000` | base de l'instance Mornye |
| `MORNYE_WEB_TOKEN` | _(vide)_ | jeton `--web-token` de l'instance, si activé |
| `MORNYE_MCP_TIMEOUT_S` | `120` | délai max d'un appel à l'API |

Dépendances dans `requirements.txt` (mcp épinglé <2, API FastMCP v1),
installées par le Dockerfile du fork en plus de celles de Mornye.
