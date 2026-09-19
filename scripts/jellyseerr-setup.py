#!/usr/bin/env python3
"""jellyseerr-setup.py — configuracao automatica do Jellyseerr (Seerr).

Faz o que o wizard de 1o acesso faria, via API, sem tela. O media server e o
JELLYSEERR_SERVER (default jellyfin):
  1. espera a API subir
  2. autentica e configura o media server:
     - jellyfin: login por user/password (hostname/port internos do compose,
       serverType=JELLYFIN) — o Jellyseerr grava as settings do servidor, creates a
       API key dele no Jellyfin e creates o dono/admin (1o login)
     - plex: login com o token do plex.tv do dono (PLEX_TOKEN ou lido do
       Preferences.xml do Plex do stack) — valida a conta, testa o servidor
       (grava machineId/name) e salva as bibliotecas sincronizadas
  3. adiciona o Sonarr como servidor de series: valida a conexao
     (POST /settings/sonarr/test) e usa os profiles/root folders REAIS que o
     Jellyseerr ve na API do Sonarr
  4. foco em anime (default ON): filtro global de Discover (originalLanguage
     = ja + discoverRegion = JP), sliders de FILME/trending desligados (sem
     Radarr no stack nao teria como atender, e o Trending do TMDB nao aceita
     filtro de idioma) e um slider "Anime" (genero Animation) no topo
  5. auto-approve dos pedidos (default ON): defaultPermissions = 160
     (REQUEST|AUTO_APPROVE) e AUTO_APPROVE nos usuarios comuns ja existentes
  6. (plex) Plex Watchlist Sync: liga watchlistSyncMovies/Tv nos usuarios com
     conta Plex vinculada — item new no Watchlist do Plex vira pedido sozinho
  7. imprime o acesso e a API key do Jellyseerr (integracao externa)

Idempotente: setup completo + Sonarr configurado + foco em anime -> nada a fazer.

Env: JELLYSEERR_URL (default http://127.0.0.1:32560 — nginx do stack),
     JELLYSEERR_HOST (default jellyseerr.localhost — Host header da route),
     JELLYFIN_PASSWORD (default admin123 — password do admin do Jellyfin),
     JELLYFIN_ADMIN_USER (default admin),
     JELLYFIN_HOSTNAME / JELLYFIN_PORT (default jellyfin / 8096 — como o
     Jellyseerr fala com o Jellyfin dentro da network do compose),
     SONARR_BASE (default http://127.0.0.1:32560 — API do Sonarr),
     SONARR_HOSTNAME / SONARR_PORT (default sonarr / 8989),
     SONARR_PROFILE (default 'CR default' se existir, senao o 1o profile),
     JELLYSEERR_ANIME_FOCUS (default 1; 0 desliga),
     JELLYSEERR_ORIGINAL_LANG / JELLYSEERR_DISCOVER_REGION (default ja / JP),
     JELLYSEERR_DEFAULT_PERMISSIONS (default 160; 0 = nao mexe),
     JELLYSEERR_SERVER (jellyfin|plex, default jellyfin),
     PLEX_TOKEN (token do plex.tv; default: le PlexOnlineToken de PLEX_CONFIG),
     PLEX_CONFIG (default <stack>/plex/config/.../Preferences.xml),
     PLEX_HOSTNAME / PLEX_PORT (default plex / 32400 — como o Jellyseerr fala
     com o Plex dentro da network do compose),
     PLEX_LIBRARIES (names separados por virgula; default = todas),
     JELLYSEERR_WATCHLIST_SYNC (default 1 no plex, 0 no jellyfin).
"""
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from http.cookiejar import CookieJar
from typing import Any

BASE = os.environ.get("JELLYSEERR_URL", "http://127.0.0.1:32560").rstrip("/")
HOST = os.environ.get("JELLYSEERR_HOST", "jellyseerr.localhost")
JELLYFIN_PASSWORD = os.environ.get("JELLYFIN_PASSWORD", "admin123")
JELLYFIN_ADMIN_USER = os.environ.get("JELLYFIN_ADMIN_USER", "admin")
JELLYFIN_HOSTNAME = os.environ.get("JELLYFIN_HOSTNAME", "jellyfin")
JELLYFIN_PORT = int(os.environ.get("JELLYFIN_PORT") or "8096")
SONARR_BASE = os.environ.get("SONARR_BASE", "http://127.0.0.1:32560").rstrip("/")
SONARR_HOSTNAME = os.environ.get("SONARR_HOSTNAME", "sonarr")
SONARR_PORT = int(os.environ.get("SONARR_PORT") or "8989")
SONARR_PROFILE = os.environ.get("SONARR_PROFILE", "CR default")
# foco em anime: filtro global do Discover + sliders (ver step 5)
ANIME_FOCUS = os.environ.get("JELLYSEERR_ANIME_FOCUS", "1").lower() not in ("0", "false", "no")
ORIG_LANG = os.environ.get("JELLYSEERR_ORIGINAL_LANG", "ja" if ANIME_FOCUS else "")
DISCOVER_REGION = os.environ.get("JELLYSEERR_DISCOVER_REGION", "JP" if ANIME_FOCUS else "")
# auto-approve: 160 = REQUEST(32)|AUTO_APPROVE(128); 0 desliga a etapa
PERMS = int(os.environ.get("JELLYSEERR_DEFAULT_PERMISSIONS") or "160")
PORT = urllib.parse.urlparse(BASE).port or 80
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONFIG_XML = os.path.join(ROOT, "sonarr", "config", "config.xml")

# media server (JELLYSEERR_SERVER): jellyfin (default) ou plex
SERVER = os.environ.get("JELLYSEERR_SERVER", "jellyfin").strip().lower()
PLEX_HOSTNAME = os.environ.get("PLEX_HOSTNAME", "plex")
PLEX_PORT = int(os.environ.get("PLEX_PORT") or "32400")
# onde o Plex guarda o Preferences.xml: o compose do template monta
# ./plex/config:/config, alguns deploys montam ./config:/config — vale o
# primeiro que existir (PLEX_CONFIG manda)
_PLEX_PREFS = os.path.join("Library", "Application Support", "Plex Media Server",
                           "Preferences.xml")
PLEX_CONFIGS = [c for c in (os.environ.get("PLEX_CONFIG", ""),
                            os.path.join(ROOT, "plex", "config", _PLEX_PREFS),
                            os.path.join(ROOT, "config", _PLEX_PREFS)) if c]
PLEX_LIBRARIES = [x.strip() for x in os.environ.get("PLEX_LIBRARIES", "").split(",")
                  if x.strip()]
WATCHLIST_SYNC = os.environ.get(
    "JELLYSEERR_WATCHLIST_SYNC", "1" if SERVER == "plex" else "0"
).strip().lower() not in ("0", "false", "no")

# MediaServerType do Jellyseerr (server/constants/server.ts): PLEX=1, JELLYFIN=2
SERVER_TYPE_JELLYFIN = 2


def plex_token() -> str:
    """Token do plex.tv do dono do servidor: PLEX_TOKEN ou o PlexOnlineToken do
    Preferences.xml do Plex do stack (nunca eh impresso)."""
    tok = os.environ.get("PLEX_TOKEN", "").strip()
    if tok:
        return tok
    for path in PLEX_CONFIGS:
        if os.path.exists(path):
            txt = open(path, encoding="utf-8", errors="replace").read()
            m = re.search(r'PlexOnlineToken="([^"]+)"', txt)
            if m:
                return m.group(1)
    return ""

PASS = 0
FAIL = 0

_opener = urllib.request.build_opener(
    urllib.request.HTTPCookieProcessor(CookieJar()))


def ok(msg: str) -> None:
    global PASS
    PASS += 1
    print(f"  PASS: {msg}")


def bad(msg: str) -> None:
    global FAIL
    FAIL += 1
    print(f"  FAIL: {msg}")


def api(method: str, path: str, body: Any = None,
        timeout: int = 30) -> tuple[int, Any]:
    """API do Jellyseerr (route pelo nginx: Host header jellyseerr.localhost)."""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        f"{BASE}/api/v1{path}", data=data, method=method,
        headers={"Content-Type": "application/json", "Host": HOST})
    try:
        with _opener.open(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except Exception:  # noqa: BLE001
            return e.code, raw.decode(errors="replace")[:200]
    except Exception as e:  # noqa: BLE001
        return 0, str(e)


def sonarr_key() -> str:
    """ApiKey do Sonarr (config.xml) ou '' se o sonarr ainda nao subiu."""
    if not os.path.exists(CONFIG_XML):
        return ""
    m = re.search(r"<ApiKey>([^<]+)</ApiKey>", open(CONFIG_XML).read())
    return m.group(1) if m else ""


def wait_api(max_s: int = 180) -> bool:
    for _ in range(max_s // 3):
        s, _ = api("GET", "/status", timeout=5)
        if s == 200:
            return True
        time.sleep(3)
    return False


print("== Setup automatico do Jellyseerr ==")
if not wait_api():
    bad("API do Jellyseerr nao respondeu (confira se o container subiu)")
    sys.exit(1)
ok("API no ar")

# 1) setup pendente? (public: initialized + mediaServerType)
s, public = api("GET", "/settings/public")
if not isinstance(public, dict):
    bad(f"GET /settings/public: HTTP {s} {public}")
    sys.exit(1)
initialized = bool(public.get("initialized"))

# 2) autentica e configura o media server (Plex ou Jellyfin).
if SERVER == "plex":
    # -- Plex: o token do plex.tv do dono autentica (grava o plexToken no admin);
    #    o POST /settings/plex testa a conexao (grava machineId + name) e o
    #    GET /settings/plex/library lista as bibliotecas do servidor.
    tok = plex_token()
    if not tok:
        bad("sem token do Plex (defina PLEX_TOKEN ou aponte PLEX_CONFIG; "
            "procurado em: " + "; ".join(PLEX_CONFIGS or ["(nenhum)"]))
        sys.exit(1)
    s, j = api("POST", "/auth/plex", {"authToken": tok})
    authed = isinstance(j, dict) and (j.get("id") is not None or j.get("user"))
    if s in (200, 201) and authed:
        ok("login com a conta Plex ok (admin vinculado ao plex.tv)")
    else:
        bad(f"autenticar com a conta Plex: HTTP {s} {j}")
        sys.exit(1)

    s, j = api("POST", "/settings/plex",
               {"ip": PLEX_HOSTNAME, "port": PLEX_PORT, "useSsl": False},
               timeout=60)
    if s in (200, 201) and isinstance(j, dict) and j.get("machineId"):
        ok(f"servidor Plex conectado ({PLEX_HOSTNAME}:{PLEX_PORT} — "
           f"'{j.get('name') or '?'}')")
    else:
        bad(f"conectar no servidor Plex ({PLEX_HOSTNAME}:{PLEX_PORT}): HTTP {s} {j}")
        sys.exit(1)

    # bibliotecas: a route so lista o que ja esta salvo — sincroniza com ?sync=1
    # e habilita com ?enable=<id>,<id> (e o que a UI do wizard faz)
    s, libs = api("GET", "/settings/plex/library?sync=1", timeout=120)
    if isinstance(libs, list) and libs:
        escolhidas = [x.get("id") for x in libs
                      if not PLEX_LIBRARIES or x.get("name") in PLEX_LIBRARIES]
        if not escolhidas:          # nenhum name de PLEX_LIBRARIES bateu -> todas
            escolhidas = [x.get("id") for x in libs]
        s, r = api("GET", "/settings/plex/library?enable=" + ",".join(escolhidas),
                   timeout=60)
        names = ", ".join(str(x.get("name")) for x in libs if x.get("id") in escolhidas)
        if s == 200 and isinstance(r, list):
            ok(f"bibliotecas sincronizadas ({len(escolhidas)}): {names or '-'}")
        else:
            bad(f"habilitar bibliotecas do Plex: HTTP {s} {r}")
    else:
        print(f"  (warning) sem bibliotecas em GET /settings/plex/library?sync=1: "
              f"HTTP {s} {libs}")
else:
    # -- Jellyfin (default). Tenta primeiro SO user/password (instancia ja
    #    configurada; mandar hostname da 500 'already configured'). Se o
    #    Jellyseerr responder que falta hostname, e setup pendente: manda
    #    hostname/port + serverType (grava as settings do servidor, creates a
    #    API key dele no Jellyfin e o dono/admin).
    creds: dict[str, Any] = {"username": JELLYFIN_ADMIN_USER,
                             "password": JELLYFIN_PASSWORD}
    setup_body = dict(creds)
    setup_body.update({"hostname": JELLYFIN_HOSTNAME, "port": JELLYFIN_PORT,
                       "useSsl": False, "urlBase": "",
                       "serverType": SERVER_TYPE_JELLYFIN,
                       "email": os.environ.get("JELLYSEERR_EMAIL",
                                               f"{JELLYFIN_ADMIN_USER}@lan.local")})
    s, j = api("POST", "/auth/jellyfin", creds)
    if s in (200, 201) and isinstance(j, dict):
        pass
    else:
        msg = json.dumps(j) if isinstance(j, (dict, list)) else str(j)
        if "hostname" in msg.lower() or s in (500,):
            s, j = api("POST", "/auth/jellyfin", setup_body)
            initialized = False
        else:
            bad(f"autenticar no Jellyfin: HTTP {s} {j}")
            sys.exit(1)
    # o 2.x devolve o user direto ({id, permissions, jellyfinUsername...});
    # alguns builds embrulham em {user: {...}} — aceita os dois
    authed = isinstance(j, dict) and (j.get("id") is not None or j.get("user"))
    if s in (200, 201) and authed:
        if initialized:
            ok("login ok (session de admin)")
        else:
            ok(f"Jellyseerr inicializado (Jellyfin {JELLYFIN_HOSTNAME}:{JELLYFIN_PORT}, "
               f"dono '{JELLYFIN_ADMIN_USER}')")
    else:
        bad(f"autenticar no Jellyfin: HTTP {s} {j}")
        sys.exit(1)

# 3) API key do Jellyseerr (integracao externa / API)
s, main = api("GET", "/settings/main")
api_key = (main or {}).get("apiKey", "") if isinstance(main, dict) else ""
if api_key:
    ok(f"API key do Jellyseerr: {api_key}")
else:
    print(f"  (warning) sem API key em /settings/main: HTTP {s} {main}")

# 4) Sonarr como servidor de series
key = sonarr_key()
if not key:
    bad(f"sem ApiKey do Sonarr em {CONFIG_XML} (sonarr subiu?)")
    sys.exit(1)

s, srvs = api("GET", "/settings/sonarr")
already = isinstance(srvs, list) and any(
    x.get("hostname") == SONARR_HOSTNAME and int(x.get("port") or 0) == SONARR_PORT
    for x in srvs)

if already:
    ok(f"Sonarr ja configurado ({SONARR_HOSTNAME}:{SONARR_PORT})")
else:
    # 4a) valida a conexao e pega profiles/root folders REAIS (como o wizard faz)
    base_body = {"hostname": SONARR_HOSTNAME, "port": SONARR_PORT,
                 "apiKey": key, "useSsl": False, "baseUrl": ""}
    s, t = api("POST", "/settings/sonarr/test", base_body, timeout=60)
    if s != 200 or not isinstance(t, dict):
        bad(f"testar conexao com o Sonarr: HTTP {s} {t}")
        sys.exit(1)
    ok(f"conexao com o Sonarr ok ({len(t.get('profiles', []))} profiles, "
       f"{len(t.get('rootFolders', []))} folders)")

    profs = t.get("profiles", [])
    roots = t.get("rootFolders", [])
    prof = next((p for p in profs if p.get("name") == SONARR_PROFILE), None) or \
        (profs[0] if profs else None)
    root = roots[0] if roots else None
    if not prof or not root:
        bad("Sonarr sem profile/root folder — adicione pelo wizard no Jellyseerr")
        sys.exit(1)

    # 4b) adiciona o servidor (is4k=False; series/anime 'standard' + folder
    #     flat — o stack usa numeracao SxxExx e o script de license BR troca o
    #     profile por series no onSeriesAdd do Sonarr)
    sonarr_body = {
        "name": "Sonarr", "hostname": SONARR_HOSTNAME, "port": SONARR_PORT,
        "apiKey": key, "useSsl": False, "baseUrl": "",
        "activeProfileId": prof["id"], "activeProfileName": prof["name"],
        "activeDirectory": root["path"],
        "activeAnimeProfileId": prof["id"],
        "activeAnimeProfileName": prof["name"],
        "activeAnimeDirectory": root["path"],
        "seriesType": "standard", "animeSeriesType": "standard",
        "enableSeasonFolders": False,
        "tags": [], "animeTags": [], "overrideRule": [], "tagRequests": False,
        "is4k": False, "isDefault": True, "syncEnabled": True,
        "preventSearch": False,
    }
    s, j = api("POST", "/settings/sonarr", sonarr_body)
    if s == 201:
        ok(f"Sonarr adicionado (profile '{prof['name']}', folder {root['path']})")
    else:
        bad(f"adicionar Sonarr: HTTP {s} {j}")

# 5) foco em anime (default ON — ver docstring). O originalLanguage e filtro
#    GLOBAL do TMDB em todas as routes do Discover; o Trending e a unica slider
#    que nao aceita esse filtro (desligada). Sem Radarr, as sliders de filme
#    nao teriam como ser atendidas.
if ANIME_FOCUS:
    s, m = api("GET", "/settings/main")
    if isinstance(m, dict):
        changed = False
        if ORIG_LANG and m.get("originalLanguage") != ORIG_LANG:
            m["originalLanguage"] = ORIG_LANG
            changed = True
        if DISCOVER_REGION and m.get("discoverRegion") != DISCOVER_REGION:
            m["discoverRegion"] = DISCOVER_REGION
            changed = True
        if changed:
            m.pop("apiKey", None)          # read-only na API
            s, r = api("POST", "/settings/main", m)
            if s in (200, 201):
                ok(f"Discover filtrado (idioma '{ORIG_LANG or '-'}', regiao '{DISCOVER_REGION or '-'}')")
            else:
                bad(f"apply filtro de Discover: HTTP {s} {r}")
        else:
            ok(f"filtro de Discover ja aplicado ({ORIG_LANG or '-'}/{DISCOVER_REGION or '-'})")

    # sliders (enum @server/constants/discover): 4=Trending 5=Popular Movies
    # 6=Movie Genres 7=Upcoming Movies 8=Studios; 9/10/11 = series; 12=Networks.
    # 16 = TMDB TV genre (data = id do genero; 16 = Animation).
    OFF_TYPES = {4, 5, 6, 7, 8}
    s, disc = api("GET", "/settings/discover")
    if isinstance(disc, list) and disc:
        changed = False
        for sl in disc:
            want = sl.get("type") not in OFF_TYPES
            if sl.get("enabled") != want:
                sl["enabled"] = want
                changed = True
        if not any((sl.get("title") or "").strip().lower() == "anime" for sl in disc):
            disc = [{"type": 16, "title": "Anime", "data": "16", "enabled": True}] + disc
            changed = True
        if changed:
            s, r = api("POST", "/settings/discover", disc)
            if s in (200, 201):
                ok("sliders do Discover em modo anime (Anime no topo; filmes/trending off)")
            else:
                bad(f"ajustar sliders do Discover: HTTP {s} {r}")
        else:
            ok("sliders do Discover ja em modo anime")

# 6) auto-approve: pedido de user comum cai aprovado direto no Sonarr (sem
#    queue de aprovacao no Jellyseerr). REQUEST=32, AUTO_APPROVE=128; a checagem
#    do MediaRequest.ts e OR (AUTO_APPROVE || AUTO_APPROVE_TV || MANAGE_REQUESTS)
#    — AUTO_APPROVE basta p/ series nao-4K.
if PERMS:
    s, m = api("GET", "/settings/main")
    if isinstance(m, dict) and m.get("defaultPermissions") != PERMS:
        m["defaultPermissions"] = PERMS
        m.pop("apiKey", None)              # read-only na API
        s, r = api("POST", "/settings/main", m)
        if s in (200, 201):
            ok(f"defaultPermissions = {PERMS} (novos usuarios: REQUEST|AUTO_APPROVE)")
        else:
            bad(f"apply defaultPermissions: HTTP {s} {r}")
    elif isinstance(m, dict):
        ok(f"defaultPermissions ja = {PERMS}")

    s, usuarios = api("GET", "/user?take=100")
    comuns = [u for u in ((usuarios or {}).get("results", [])
                          if isinstance(usuarios, dict) else [])
              if not ((u.get("permissions") or 0) & 2)]        # 2 = ADMIN
    faltando = [u for u in comuns if ((u.get("permissions") or 0) & PERMS) != PERMS]
    for u in faltando:
        new = (u.get("permissions") or 0) | PERMS
        s, r = api("PUT", f"/user/{u['id']}", {"permissions": new})
        if s in (200, 204):
            ok(f"auto-approve no user '{u.get('username') or u.get('jellyfinUsername')}' ({new})")
        else:
            bad(f"auto-approve no user {u['id']}: HTTP {s} {r}")
    if not faltando:
        if comuns:
            ok(f"auto-approve ja active nos {len(comuns)} user(s) comum(ns)")
        else:
            ok("sem user comum ainda — novos herdam defaultPermissions")

# 7) (plex) Plex Watchlist Sync: item new no Watchlist do Plex vira pedido.
#    O job 'plex-watchlist-sync' processa os usuarios com watchlistSyncMovies/
#    watchlistSyncTv ligados e conta Plex vinculada.
if SERVER == "plex" and WATCHLIST_SYNC:
    s, usuarios = api("GET", "/user?take=100")
    alvos = [u for u in ((usuarios or {}).get("results", [])
                         if isinstance(usuarios, dict) else [])
             if u.get("plexId") or u.get("plexUsername")]
    if not alvos:
        print("  (warning) nenhum user com conta Plex vinculada — watchlist sync nao enabled")
    for u in alvos:
        s, st = api("GET", f"/user/{u['id']}/settings/main")
        quem = u.get("plexUsername") or u.get("username") or u["id"]
        if not isinstance(st, dict):
            bad(f"ler settings do user {quem}: HTTP {s} {st}")
            continue
        if st.get("watchlistSyncMovies") and st.get("watchlistSyncTv"):
            ok(f"watchlist sync ja enabled ('{quem}')")
            continue
        st["watchlistSyncMovies"] = True
        st["watchlistSyncTv"] = True
        s, r = api("POST", f"/user/{u['id']}/settings/main", st)
        if s in (200, 201):
            ok(f"watchlist sync enabled ('{quem}')")
        else:
            bad(f"ligar watchlist sync em {quem}: HTTP {s} {r}")

# 8) finaliza o wizard (equivale ao botao 'Continue' da UI) — sem isso a
#    interface fica presa na tela /setup mesmo com tudo configurado
s, public2 = api("GET", "/settings/public")
if isinstance(public2, dict) and public2.get("initialized"):
    ok("wizard ja estava completo")
else:
    s, j = api("POST", "/settings/initialize")
    if s in (200, 201):
        ok("wizard finalizado (setup completo)")
    else:
        bad(f"finalizar setup (POST /settings/initialize): HTTP {s} {j}")
print("")
print(f"== Jellyseerr: {PASS} passaram, {FAIL} falharam ==")
if FAIL == 0:
    print(f"Acesso: http://localhost:{PORT} (Host: {HOST}) — login com o admin do "
          f"{'Plex' if SERVER == 'plex' else 'Jellyfin'}")
    if ANIME_FOCUS:
        print(f"Foco em anime: Discover filtrado ({ORIG_LANG or '-'}/"
              f"{DISCOVER_REGION or '-'}) + slider 'Anime' no topo")
    if PERMS:
        print(f"Pedidos: auto-approve active (permissions {PERMS} = REQUEST|AUTO_APPROVE)")
    if api_key:
        print(f"API key (integracao externa): {api_key}")
    print(f"Obs: profile default do Sonarr na requisicao = '{SONARR_PROFILE}'; o "
          "script de license BR corrige por series no add.")
sys.exit(0 if FAIL == 0 else 1)
