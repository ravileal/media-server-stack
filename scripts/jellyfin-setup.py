#!/usr/bin/env python3
"""jellyfin-setup.py — configuracao automatica do Jellyfin (flavor STACK=jellyfin).

Faz o que o wizard faria, via API, sem tela:
  1. espera a API subir
  2. se o wizard esta pendente: configura locale, cria o admin, completa
  3. garante a biblioteca 'Animes' (TV Shows) apontando pra /animes
  4. imprime o acesso (login admin / senha — marque "Remember me" no 1o acesso
     pra abrir direto nas proximas visitas)

Idempotente: tudo ja feito -> nada a fazer.

Env: JELLYFIN_URL (default http://127.0.0.1:32560 — nginx default server),
     JELLYFIN_PASSWORD (default admin123 — troque se expor fora da LAN).
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request
from typing import Any, cast

BASE = os.environ.get("JELLYFIN_URL", "http://127.0.0.1:32560").rstrip("/")
PASSWORD = os.environ.get("JELLYFIN_PASSWORD", "admin123")
PASSWORDLESS = os.environ.get("JELLYFIN_USER", "semsenha")
SCAN_MIN = int(os.environ.get("JELLYFIN_SCAN_MIN", "5"))
EMBY = ('MediaBrowser Client="jellyfin-setup", Device="setup", '
        'DeviceId="jellyfin-setup", Version="1.0"')

PASS = 0
FAIL = 0


def ok(msg: str) -> None:
    global PASS
    PASS += 1
    print(f"  PASS: {msg}")


def bad(msg: str) -> None:
    global FAIL
    FAIL += 1
    print(f"  FAIL: {msg}")


def api(method: str, path: str, body: Any = None,
        token: str = "", timeout: int = 20) -> tuple[int, Any]:
    data = json.dumps(body).encode() if body is not None else None
    h = {"Content-Type": "application/json", "X-Emby-Authorization": EMBY}
    if token:
        h["X-Emby-Authorization"] = EMBY + f', Token="{token}"'
    req = urllib.request.Request(f"{BASE}{path}", data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:200]
    except Exception as e:  # noqa: BLE001
        return 0, str(e)


def wait_api(max_s: int = 120) -> bool:
    for _ in range(max_s // 3):
        s, _ = api("GET", "/System/Info/Public", timeout=5)
        if s == 200:
            return True
        time.sleep(3)
    return False


print("== Setup automatico do Jellyfin ==")
if not wait_api():
    bad("API do Jellyfin nao respondeu (confira se o container subiu)")
    sys.exit(1)

# 1) wizard pendente?
s, _ = api("GET", "/Startup/User")
if s == 200:
    print("  wizard pendente — configurando via API...")
    s, _ = api("POST", "/Startup/Configuration",
               {"UICulture": "pt-BR", "MetadataCountryCode": "BR",
                "PreferredMetadataLanguage": "pt"})
    s2, j2 = api("POST", "/Startup/User", {"Name": "admin", "Password": PASSWORD})
    if s2 not in (200, 204):
        bad(f"criar admin: HTTP {s2} {j2}")
        sys.exit(1)
    s3, _ = api("POST", "/Startup/Complete")
    print(f"  wizard completado (locale pt-BR, admin criado)")
else:
    print("  wizard ja completado (admin existe)")

# 2) login (com retry — o user pode levar segundos pra ficar disponivel)
tok = ""
for _ in range(10):
    s, j = api("POST", "/Users/AuthenticateByName",
               {"Username": "admin", "Pw": PASSWORD})
    if s in (200, 201) and isinstance(j, dict) and j.get("AccessToken"):
        tok = j["AccessToken"]
        break
    time.sleep(3)
if not tok:
    bad("login admin falhou — senha diferente da configurada? "
        f"(JELLYFIN_PASSWORD={PASSWORD})")
    sys.exit(1)
ok("admin autenticado")

# 3) biblioteca 'Animes' (TV Shows -> /animes)
s, libs = api("GET", "/Library/VirtualFolders", token=tok)
if isinstance(libs, list) and any(l.get("Name") == "Animes" for l in libs):
    ok("biblioteca 'Animes' ja existe")
else:
    s, j = api("POST",
               "/Library/VirtualFolders?name=Animes&collectionType=tvshows"
               "&refreshLibrary=true&paths=/animes",
               {"LibraryOptions": {}}, token=tok)
    if s in (200, 204):
        ok(f"biblioteca 'Animes' criada (TV Shows, /animes)")
    else:
        bad(f"criar biblioteca: HTTP {s} {j}")

# 3b) scan da biblioteca a cada SCAN_MIN (Jellyfin nao watcheia o filesystem;
#     o default de 12h demora demais p/ episodio novo do Sonarr)
s, tasks = api("GET", "/ScheduledTasks", token=tok)
scan_id = ""
if isinstance(tasks, list):
    for t in tasks:
        if t.get("Key") == "ScanLibrary" or "scan" in t.get("Name", "").lower():
            scan_id = t.get("Id", "")
            break
if scan_id:
    s, j = api("POST", f"/ScheduledTasks/{scan_id}/Triggers",
               [{"Type": "IntervalTrigger",
                 "IntervalTicks": SCAN_MIN * 60 * 10_000_000}], token=tok)
    if s in (200, 204):
        ok(f"scan da biblioteca a cada {SCAN_MIN} min")
    else:
        bad(f"scan interval: HTTP {s} {j}")
else:
    bad("task de scan nao encontrada")

# 4) usuario SEM senha (o admin tem senha obrigatoria; este entra com 1 clique
#    no tile da tela de login — IsHidden=false mostra o tile, EnableAutoLogin
#    deixa o login do user sem atrito)
s, users = api("GET", "/Users", token=tok)
suid = None
if isinstance(users, list):
    for u in users:
        if u.get("Name") == PASSWORDLESS:
            suid = u.get("Id")
            break
if not suid:
    s, j = api("POST", "/Users/New", {"Name": PASSWORDLESS}, token=tok)
    if s in (200, 201) and isinstance(j, dict) and j.get("HasPassword") is False:
        ok(f"usuario sem senha '{PASSWORDLESS}' criado")
        suid = j.get("Id")
    else:
        bad(f"criar usuario sem senha: HTTP {s} {j}")
else:
    ok(f"usuario sem senha '{PASSWORDLESS}' ja existe")
if suid:
    s, u = api("GET", f"/Users/{suid}", token=tok)
    pol = dict(cast(dict, (u or {})).get("Policy") or {})
    pol["IsHidden"] = False
    pol["EnableAutoLogin"] = True
    s, j = api("POST", f"/Users/{suid}/Policy", pol, token=tok)
    if s in (200, 204):
        ok(f"'{PASSWORDLESS}' visivel na tela de login (tile de 1 clique)")
    else:
        bad(f"policy do '{PASSWORDLESS}': HTTP {s} {j}")

print("")
print(f"== Jellyfin: {PASS} passaram, {FAIL} falharam ==")
if FAIL == 0:
    print(f"Acesso: http://localhost:32560 — 1 clique no tile '{PASSWORDLESS}'")
    print(f"  (SEM senha; se nao aparecer, o browser pode estar com cache — hard refresh)")
    print(f"  admin p/ configurar: admin / {PASSWORD}")
sys.exit(0 if FAIL == 0 else 1)
