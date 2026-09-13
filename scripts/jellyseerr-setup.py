#!/usr/bin/env python3
"""jellyseerr-setup.py — configuracao automatica do Jellyseerr (flavor STACK=jellyfin).

Faz o que o wizard de 1o acesso faria, via API, sem tela:
  1. espera a API subir
  2. setup pendente: autentica no Jellyfin (hostname/porta internos do compose,
     serverType=JELLYFIN) — o Jellyseerr grava as settings do servidor, cria a
     API key dele no Jellyfin e cria o dono/admin (1o login)
  3. adiciona o Sonarr como servidor de series: valida a conexao
     (POST /settings/sonarr/test) e usa os perfis/root folders REAIS que o
     Jellyseerr ve na API do Sonarr
  4. imprime o acesso e a API key do Jellyseerr (integracao externa)

Idempotente: setup completo + Sonarr ja configurado -> nada a fazer.

Env: JELLYSEERR_URL (default http://127.0.0.1:32560 — nginx do stack),
     JELLYSEERR_HOST (default jellyseerr.localhost — Host header da rota),
     JELLYFIN_PASSWORD (default admin123 — senha do admin do Jellyfin),
     JELLYFIN_ADMIN_USER (default admin),
     JELLYFIN_HOSTNAME / JELLYFIN_PORT (default jellyfin / 8096 — como o
     Jellyseerr fala com o Jellyfin dentro da rede do compose),
     SONARR_BASE (default http://127.0.0.1:32560 — API do Sonarr),
     SONARR_HOSTNAME / SONARR_PORT (default sonarr / 8989),
     SONARR_PROFILE (default 'CR padrão' se existir, senao o 1o perfil).
"""
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from http.cookiejar import CookieJar
from typing import Any

BASE = os.environ.get("JELLYSEERR_URL", "http://127.0.0.1:32560").rstrip("/")
HOST = os.environ.get("JELLYSEERR_HOST", "jellyseerr.localhost")
JELLYFIN_PASSWORD = os.environ.get("JELLYFIN_PASSWORD", "admin123")
JELLYFIN_ADMIN_USER = os.environ.get("JELLYFIN_ADMIN_USER", "admin")
JELLYFIN_HOSTNAME = os.environ.get("JELLYFIN_HOSTNAME", "jellyfin")
JELLYFIN_PORT = int(os.environ.get("JELLYFIN_PORT", "8096"))
SONARR_BASE = os.environ.get("SONARR_BASE", "http://127.0.0.1:32560").rstrip("/")
SONARR_HOSTNAME = os.environ.get("SONARR_HOSTNAME", "sonarr")
SONARR_PORT = int(os.environ.get("SONARR_PORT", "8989"))
SONARR_PROFILE = os.environ.get("SONARR_PROFILE", "CR padrão")
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONFIG_XML = os.path.join(ROOT, "sonarr", "config", "config.xml")

# MediaServerType do Jellyseerr (server/constants/server.ts): PLEX=1, JELLYFIN=2
SERVER_TYPE_JELLYFIN = 2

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
    """API do Jellyseerr (rota pelo nginx: Host header jellyseerr.localhost)."""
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

# 2) autentica no Jellyfin.
#    Tenta primeiro SO usuario/senha (instancia ja configurada; mandar
#    hostname da 500 'already configured'). Se o Jellyseerr responder que
#    falta hostname, e setup pendente: manda hostname/porta + serverType
#    (grava as settings do servidor, cria a API key dele no Jellyfin e o
#    dono/admin).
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
# o 2.x devolve o user direto ({id, permissions, jellyfinUsername...}); alguns
# builds embrulham em {user: {...}} — aceita os dois
authed = isinstance(j, dict) and (j.get("id") is not None or j.get("user"))
if s in (200, 201) and authed:
    if initialized:
        ok("login ok (sessao de admin)")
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
    print(f"  (aviso) sem API key em /settings/main: HTTP {s} {main}")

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
    # 4a) valida a conexao e pega perfis/root folders REAIS (como o wizard faz)
    base_body = {"hostname": SONARR_HOSTNAME, "port": SONARR_PORT,
                 "apiKey": key, "useSsl": False, "baseUrl": ""}
    s, t = api("POST", "/settings/sonarr/test", base_body, timeout=60)
    if s != 200 or not isinstance(t, dict):
        bad(f"testar conexao com o Sonarr: HTTP {s} {t}")
        sys.exit(1)
    ok(f"conexao com o Sonarr ok ({len(t.get('profiles', []))} perfis, "
       f"{len(t.get('rootFolders', []))} pastas)")

    profs = t.get("profiles", [])
    roots = t.get("rootFolders", [])
    prof = next((p for p in profs if p.get("name") == SONARR_PROFILE), None) or \
        (profs[0] if profs else None)
    root = roots[0] if roots else None
    if not prof or not root:
        bad("Sonarr sem perfil/root folder — adicione pelo wizard no Jellyseerr")
        sys.exit(1)

    # 4b) adiciona o servidor (is4k=False; series/anime 'standard' + pasta
    #     flat — o stack usa numeracao SxxExx e o script de licenca BR troca o
    #     perfil por serie no onSeriesAdd do Sonarr)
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
        ok(f"Sonarr adicionado (perfil '{prof['name']}', pasta {root['path']})")
    else:
        bad(f"adicionar Sonarr: HTTP {s} {j}")

# 5) finaliza o wizard (equivale ao botao 'Continue' da UI) — sem isso a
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
    print("Acesso: http://localhost:32560 (Host: jellyseerr.localhost) — "
          "login com o admin do Jellyfin")
    if api_key:
        print(f"API key (integracao externa): {api_key}")
    print(f"Obs: perfil default do Sonarr na requisicao = '{SONARR_PROFILE}'; o "
          "script de licenca BR corrige por serie no add.")
sys.exit(0 if FAIL == 0 else 1)
