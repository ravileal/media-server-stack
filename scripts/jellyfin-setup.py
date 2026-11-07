#!/usr/bin/env python3
"""jellyfin-setup.py — configuracao automatica do Jellyfin (flavor STACK=jellyfin).

Faz o que o wizard faria, via API, sem tela:
  1. espera a API subir
  2. se o wizard esta pendente: configura locale, creates o admin, completa
  3. garante a biblioteca 'Animes' (TV Shows) apontando pra /animes
  4. imprime o acesso (login admin / password — marque "Remember me" no 1o acesso
     pra abrir direto nas proximas visitas)

Idempotente: tudo ja feito -> nada a fazer.

Env: JELLYFIN_URL (default http://127.0.0.1:32560 — nginx default server),
     JELLYFIN_PASSWORD (default admin123 — troque se expor fora da LAN),
     SONARR_BASE (default http://127.0.0.1:32560 — p/ a notification onDownload
     do refresh do Jellyfin; aponte pra outra port em tests, ex: 32561),
     HUB=1 (o refresh/delete vira command do hub: nao instala o script no
     container do Sonarr nem creates a notification direta),
     JELLYFIN_AUDIO_LANG (default jpn), JELLYFIN_SUBTITLE_LANG (default por),
     JELLYFIN_SUBTITLE_MODE (default Always — subtitle sempre visivel).
"""
import json
import os
import pathlib
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
from typing import Any, cast

BASE = os.environ.get("JELLYFIN_URL", "http://127.0.0.1:32560").rstrip("/")
PASSWORD = os.environ.get("JELLYFIN_PASSWORD", "admin123")
PASSWORDLESS = os.environ.get("JELLYFIN_USER", "default")
SCAN_MIN = int(os.environ.get("JELLYFIN_SCAN_MIN") or "5")
AUDIO_LANG = os.environ.get("JELLYFIN_AUDIO_LANG", "jpn")
SUBTITLE_LANG = os.environ.get("JELLYFIN_SUBTITLE_LANG", "por")
SUBTITLE_MODE = os.environ.get("JELLYFIN_SUBTITLE_MODE", "Always")
SONARR_BASE = os.environ.get("SONARR_BASE", "http://127.0.0.1:32560").rstrip("/")
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONFIG_XML = os.path.join(ROOT, "sonarr", "config", "config.xml")
SONARR_NAME = "Jellyfin Refresh"
SCRIPT_SRC = os.path.join(ROOT, "scripts", "jellyfin-refresh.sh")
SCRIPT_DST = os.path.join(ROOT, "sonarr", "config", "scripts", "jellyfin-refresh.sh")
HUB_ON = os.environ.get("HUB", "0") == "1"
# O setup exporta COMPOSE_FILE (lista de arquivos separada por `:`), que o compose le'
# nativamente; o COMPOSE_F NAO e' exportado. Usar o COMPOSE_F aqui caia no default
# `-f docker-compose.yml`, que nao tem o service `hub` — o `up` falhava e a recriacao do hub
# nao acontecia (e o erro era engolido, porque o return code nao era checado).
COMPOSE_F = os.environ.get("COMPOSE_F", "")
COMPOSE_FILE = os.environ.get("COMPOSE_FILE", "")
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
    h = {"Content-Type": "application/json", "Authorization": EMBY}
    if token:
        h["Authorization"] = EMBY + f', Token="{token}"'
    req = urllib.request.Request(f"{BASE}{path}", data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:200]
    except Exception as e:  # noqa: BLE001
        return 0, str(e)


def sonarr_api(method: str, path: str, body: Any = None) -> tuple[int, Any]:
    """API do Sonarr (Host header sonarr.localhost + ApiKey do config.xml)."""
    m = re.search(r"<ApiKey>([^<]+)</ApiKey>", open(CONFIG_XML).read())
    if not m:
        return 0, f"sem ApiKey em {CONFIG_XML} (sonarr subiu?)"
    key = m.group(1)
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        f"{SONARR_BASE}/api/v3{path}", data=data, method=method,
        headers={"X-Api-Key": key, "Host": "sonarr.localhost",
                 "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else None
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
# A fonte e' o StartupWizardCompleted de /System/Info/Public, mas ela SO' vale quando o campo
# esta' na resposta: boot FRIO medido (container recem-criado) devolve
#   t+4s  GET /System/Info/Public -> 200 SEM o StartupWizardCompleted   &&  /Startup/User -> 503
#   t+8s  GET /System/Info/Public -> 200 StartupWizardCompleted:false  &&  /Startup/User -> 200
# O probe antigo (GET /Startup/User != 200 => "ja completado") lia o 503 como "wizard feito",
# gastava os 60s de retry de login contra um admin que ainda nao existia e terminava em
# "FAIL: login admin falhou — password diferente da configurada?" num deploy correto (medido no
# e2e-anime RUN 1; o setup se recuperava na 2a tentativa e mascarava a causa).
# Duas armadilhas medidas no 12.1 (lscr.io/linuxserver/jellyfin:latest, nov/2026):
#   - o MESMO campo sai como `startupWizardCompleted` (camel) enquanto o server sobe e vira
#     `StartupWizardCompleted` (Pascal) depois de pronto -> comparar a chave exata lia "ausente"
#     e caia no chute do /Startup/User;
#   - /Startup/User responde 401 tanto no boot (DB subindo) quanto DEPOIS do wizard feito, e
#     /Users/Public devolve [] mesmo com admin criado -> nem 401 nem a lista de users decidem.
# Regra: so' o campo do Public decide (comparando sem casing); /Startup/User 200 = pendente;
# 401/403/5xx = ainda nao da' pra saber, espera.
def _public_flag(j: Any, name: str) -> Any:
    """Valor de um campo do /System/Info/Public sem depender do casing da chave."""
    if isinstance(j, dict):
        for k, v in j.items():
            if k.lower() == name.lower():
                return v
    return None


def wizard_completo(max_s: int = 120) -> bool:
    limite = time.monotonic() + max_s
    while True:
        s, j = api("GET", "/System/Info/Public")
        if s == 200:
            v = _public_flag(j, "startupwizardcompleted")
            if isinstance(v, bool):
                return v
        if api("GET", "/Startup/User")[0] == 200:
            return False   # wizard exposto sem auth -> pendente
        if time.monotonic() >= limite:
            # nao deu pra decidir (servidor lento): segue o caminho do wizard, que falha com
            # mensagem explicita em vez de mentir "ja completado"
            return False
        time.sleep(3)


def esperar_startup_user(max_s: int = 60) -> bool:
    """O POST /Startup/User so' vale depois que o endpoint responde 200 (DB pronto)."""
    for _ in range(max_s // 3):
        if api("GET", "/Startup/User")[0] == 200:
            return True
        time.sleep(3)
    return False


if not wizard_completo():
    print("  wizard pendente — configurando via API...")
    if not esperar_startup_user():
        bad("POST /Startup/User nunca ficou disponivel (60s) — o wizard nao pode ser feito")
        sys.exit(1)
    s, _ = api("POST", "/Startup/Configuration",
               {"UICulture": "pt-BR", "MetadataCountryCode": "BR",
                "PreferredMetadataLanguage": "pt"})
    s2, j2 = api("POST", "/Startup/User", {"Name": "admin", "Password": PASSWORD})
    if s2 not in (200, 204):
        bad(f"create admin: HTTP {s2} {j2}")
        sys.exit(1)
    s3, _ = api("POST", "/Startup/Complete")
    print("  wizard completado (locale pt-BR, admin criado)")
else:
    print("  wizard ja completado (admin existe)")

# 2) login (com retry — o user pode levar seconds pra ficar disponivel)
tok = ""
for _ in range(20):  # ate 60s
    s, j = api("POST", "/Users/AuthenticateByName",
               {"Username": "admin", "Pw": PASSWORD})
    if s in (200, 201) and isinstance(j, dict) and j.get("AccessToken"):
        tok = j["AccessToken"]
        break
    time.sleep(3)
if not tok:
    bad("login admin falhou — password diferente da configurada? "
        f"(JELLYFIN_PASSWORD={PASSWORD})")
    sys.exit(1)
ok("admin autenticado")

# 3) biblioteca 'Animes' (TV Shows -> /animes)
s, libs = api("GET", "/Library/VirtualFolders", token=tok)
if isinstance(libs, list) and any(lib.get("Name") == "Animes" for lib in libs):
    ok("biblioteca 'Animes' ja existe")
else:
    s, j = api("POST",
               "/Library/VirtualFolders?name=Animes&collectionType=tvshows"
               "&refreshLibrary=true&paths=/animes",
               {"LibraryOptions": {}}, token=tok)
    if s in (200, 204):
        ok("biblioteca 'Animes' criada (TV Shows, /animes)")
    else:
        bad(f"create biblioteca: HTTP {s} {j}")

# 3b) scan da biblioteca a cada SCAN_MIN (Jellyfin nao watcheia o filesystem;
#     o default de 12h demora demais p/ episode new do Sonarr)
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

# 3c) refresh na hora: notification CustomScript onDownload/Upgrade no Sonarr
#     -> scripts/jellyfin-refresh.sh -> POST /Library/Refresh no Jellyfin.
#     O scan de SCAN_MIN (3b) vira so network de seguranca.

# API key (idempotente: procura por AppName antes de create; o POST nao
# devolve a key no body — 204 — entao lista depois)
def _jellyfin_key(token: str) -> str:
    s, keys = api("GET", "/Auth/Keys", token=token)
    if isinstance(keys, dict):
        it = next((k for k in keys.get("Items", [])
                   if k.get("AppName") == "sonarr-refresh"), None)
        if it and it.get("AccessToken"):
            return it["AccessToken"]
    api("POST", "/Auth/Keys?app=sonarr-refresh", token=token)
    s, keys = api("GET", "/Auth/Keys", token=token)
    if isinstance(keys, dict):
        it = next((k for k in keys.get("Items", [])
                   if k.get("AppName") == "sonarr-refresh"), None)
        if it:
            return it.get("AccessToken", "")
    return ""


jf_key = _jellyfin_key(tok)
if jf_key:
    ok("API key 'sonarr-refresh' ok no Jellyfin")
else:
    bad(f"API key do Jellyfin nao criada (GET /Auth/Keys -> HTTP {s})")

if HUB_ON:
    # 3c) HUB=1: o refresh/delete do Jellyfin vira command do hub (o mesmo
    #     command jellyfin-refresh assina media.imported, series.removed e
    #     file.removed — topologia em scripts/routes.json, aplicada pelo hub). Nao
    #     instala o script no container do Sonarr nem creates a notification: a
    #     acao nao pode rodar duas vezes. A API key 'sonarr-refresh' (acima)
    #     segue sendo criada — e ela que o operador usa como JELLYFIN_API_KEY
    #     no ambiente do hub/executor.
    #
    # A key e' publicada no .env AQUI: o hub a repassa ao executor por --executor-env e sem
    # ela a entrega do jellyfin-refresh falha com "JELLYFIN_API_KEY nao definido" (o evento ja'
    # foi consumido). O hub e' recriado depois pra pegar o valor — o .env e' lido no start.
    if jf_key:
        env = pathlib.Path(".env")
        if env.exists():
            linhas = [f"JELLYFIN_API_KEY={jf_key}\n" if linha.startswith("JELLYFIN_API_KEY=") else linha
                      for linha in env.read_text().splitlines(True)]
            if not any(linha.startswith("JELLYFIN_API_KEY=") for linha in linhas):
                linhas.append(f"JELLYFIN_API_KEY={jf_key}\n")
            env.write_text("".join(linhas))
            ok("JELLYFIN_API_KEY gravada no .env (o hub a repassa ao executor)")
            _args = ["docker", "compose"]
            if not COMPOSE_FILE and COMPOSE_F:
                _args += COMPOSE_F.split()
            # O wizard roda no HOST, entao o JELLYFIN_URL dele e' o endereco do nginx
            # (127.0.0.1:<porta>). O executor roda na rede do compose, onde esse endereco e' o
            # proprio localhost dele — foi assim que o jellyfin-refresh falhou com HTTP 000.
            # Tira a variavel do ambiente do subprocesso: o compose volta ao default
            # (`http://jellyfin:8096`, alias do servico na rede).
            _env = {k: v for k, v in os.environ.items() if k != "JELLYFIN_URL"}
            _r = subprocess.run([*_args, "up", "-d", "--force-recreate", "hub"],
                                capture_output=True, text=True, timeout=300, env=_env)
            if _r.returncode == 0:
                ok("hub recriado para pegar a JELLYFIN_API_KEY")
            else:
                bad("nao recriei o hub: "
                    + (((_r.stderr or _r.stdout) or "").strip()[:160] or "sem saida"))
        else:
            bad("sem .env para gravar a JELLYFIN_API_KEY")
    else:
        bad("sem a API key do Jellyfin — o command jellyfin-refresh vai falhar")
    ok("jellyfin-refresh: path direto disabled (HUB=1 — vira command do hub)")
else:
    if os.path.exists(SCRIPT_SRC):
        content = open(SCRIPT_SRC, encoding="utf-8").read() \
            .replace("__JELLYFIN_API_KEY__", jf_key)
        os.makedirs(os.path.dirname(SCRIPT_DST), exist_ok=True)
        if not os.path.exists(SCRIPT_DST) or \
                open(SCRIPT_DST, encoding="utf-8").read() != content:
            tmp = SCRIPT_DST + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                f.write(content)
            os.chmod(tmp, 0o755)
            os.replace(tmp, SCRIPT_DST)
            ok(f"script installed em {SCRIPT_DST}")
        else:
            ok("script jellyfin-refresh.sh ja installed")
    else:
        bad(f"template missing: {SCRIPT_SRC}")

    # notification CustomScript (creates se faltar; REPARA se existir sem algum
    # event — instalacoes feitas antes da sincronizacao de remocao precisam
    # de PUT pra ligar onSeriesDelete/onEpisodeFileDelete)
    EVENTS = ("onDownload", "onUpgrade", "onSeriesDelete", "onEpisodeFileDelete")
    EVT_LABEL = "refresh no import; delete sincronizado (series/ep)"
    s, notifs = sonarr_api("GET", "/notification")
    notif = None
    if isinstance(notifs, list):
        notif = next((n for n in notifs if n.get("name") == SONARR_NAME), None)
    if notif:
        missing = [f for f in EVENTS if not notif.get(f)]
        if missing:
            body = dict(notif)
            for f in missing:
                body[f] = True
            s, j = sonarr_api("PUT", f"/notification/{notif['id']}", body)
            if s in (200, 202):
                ok(f"notification '{SONARR_NAME}' reparada (ligados: {', '.join(missing)})")
            else:
                bad(f"reparar notification: HTTP {s} {j}")
        else:
            ok(f"notification '{SONARR_NAME}' ja existe com todos os events")
    else:
        body = {"name": SONARR_NAME, "implementation": "CustomScript",
                "configContract": "CustomScriptSettings",
                "onGrab": False, "onDownload": True, "onUpgrade": True,
                "onSeriesDelete": True, "onEpisodeFileDelete": True,
                "onRename": False, "onSeriesAdd": False,
                "fields": [{"name": "path", "value": "/config/scripts/jellyfin-refresh.sh"},
                           {"name": "arguments", "value": ""}]}
        s, j = sonarr_api("POST", "/notification", body)
        if s == 201:
            ok(f"notification '{SONARR_NAME}' criada ({EVT_LABEL})")
        else:
            bad(f"create notification: HTTP {s} {j}")

# 4) user SEM password (o admin tem password obrigatoria; este entra com 1 clique
#    no tile da tela de login — IsHidden=false mostra o tile, EnableAutoLogin
#    deixa o login do user sem atrito). No 12.x HasPassword vem True mesmo sem
#    senha; o criterio e' o EFEITO: autenticar com senha vazia e receber token.
s, users = api("GET", "/Users", token=tok)
suid = None
if isinstance(users, list):
    for u in users:
        if u.get("Name") == PASSWORDLESS:
            suid = u.get("Id")
            break
created = False
if not suid:
    s, j = api("POST", "/Users/New", {"Name": PASSWORDLESS}, token=tok)
    if s in (200, 201) and isinstance(j, dict):
        suid = j.get("Id")
        created = True
    else:
        bad(f"create user sem password: HTTP {s} {j}")
if suid:
    s, j = api("POST", "/Users/AuthenticateByName",
               {"Username": PASSWORDLESS, "Pw": ""})
    if s in (200, 201) and isinstance(j, dict) and j.get("AccessToken"):
        if created:
            ok(f"user sem password '{PASSWORDLESS}' criado (login sem senha OK)")
        else:
            ok(f"user sem password '{PASSWORDLESS}' ja existe (login sem senha OK)")
    else:
        bad(f"create user sem password: HTTP {s} {j}")
        suid = None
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


# 4b) playback default (anime): audio em japones + subtitle pt-BR sempre visivel.
#     PlayDefaultAudioTrack=False e obrigatorio — com True o Jellyfin toca o
#     track default do file e IGNORA a preferencia de audio (release dual
#     audio costuma ter default em ingles).
def _set_playback(uid: str, label: str) -> None:
    s, u = api("GET", f"/Users/{uid}", token=tok)
    cfg = dict(cast(dict, (u or {}).get("Configuration") or {}))
    want = {"AudioLanguagePreference": AUDIO_LANG,
            "PlayDefaultAudioTrack": False,
            "SubtitleLanguagePreference": SUBTITLE_LANG,
            "SubtitleMode": SUBTITLE_MODE}
    if all(cfg.get(k) == v for k, v in want.items()):
        ok(f"playback {label}: audio {AUDIO_LANG} + subtitle {SUBTITLE_LANG} "
           f"({SUBTITLE_MODE}) ja ok")
        return
    cfg.update(want)
    s, j = api("POST", f"/Users/{uid}/Configuration", cfg, token=tok)
    if s == 204:
        ok(f"playback {label}: audio {AUDIO_LANG}, subtitle {SUBTITLE_LANG} "
           f"({SUBTITLE_MODE})")
    else:
        bad(f"playback {label}: HTTP {s} {j}")


s, users = api("GET", "/Users", token=tok)
for u in (users or []):
    if u.get("Name") in ("admin", PASSWORDLESS):
        _set_playback(u["Id"], f"do user '{u.get('Name')}'")

print("")
print(f"== Jellyfin: {PASS} passaram, {FAIL} falharam ==")
if FAIL == 0:
    print(f"Acesso: http://localhost:32560 — 1 clique no tile '{PASSWORDLESS}'")
    print("  (SEM password; se nao aparecer, o browser pode estar com cache — hard refresh)")
    print(f"  admin p/ configurar: admin / {PASSWORD}")
sys.exit(0 if FAIL == 0 else 1)
