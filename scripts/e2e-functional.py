#!/usr/bin/env python3
"""e2e-functional.py — RUN 3 do E2E: validacoes funcionais pos-setup.

Rodar de dentro do stack e2e (cd <stack> && python3 scripts/e2e-functional.py)
com o compose no ar (RUN 1/2 ja feitos). Nada aqui toca stack vivo: tudo via
names/portas e2e-*.

Valida:
  1. health do Sonarr limpo (RSS/auto-search/tv-sonarr resolvidos)
  2. auth da UI: forms + SPA abre sem login
  3. script de license (mock do AniList no proprio nginx e2e -> flip DSNP
     deterministico, sem depender da API real)
  4. regression da corrida do monitor: add monitor=future -> politica assenta
     (espera o conjunto estabilizar, ~50-90s), nenhum ep ja' exibido monitorado,
     queue 0 (nenhum pack antigo)
  5. Plex: com E2E_PLEX_CLAIM setado, claima, valida scan HTTP 200 via
     plex-library.py (o path claimado completo) e confere no servidor que
     plex-prefs.py aplicou ButlerTaskBackupDatabase=0 (backup off)

Env: SONARR_BASE, PLEX_PORT, PLEX_CONTAINER, E2E_PLEX_CLAIM (opcional).
Exit != 0 se qualquer check falhar.
"""
import json
import os
import re
import subprocess
import sys
from typing import Any
import time
import urllib.error
import urllib.parse
import urllib.request

SONARR = os.environ.get("SONARR_BASE", "http://127.0.0.1:32561").rstrip("/")
PLEX_PORT = os.environ.get("PLEX_PORT", "32401")
PRE = os.environ.get("NAME_PREFIX", "")
PLEX_CT = os.environ.get("PLEX_CONTAINER", "e2e-plex")
CLAIM = os.environ.get("E2E_PLEX_CLAIM", "")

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


def api(method: str, path: str, body: Any = None, timeout: int = 90,
        host: str = "sonarr.localhost") -> tuple[int, Any]:
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(f"{SONARR}/api/v3{path}", data=data, method=method,
                                 headers={"X-Api-Key": _key, "Host": host,
                                          "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:200]
    except Exception as e:  # noqa: BLE001
        return 0, str(e)


def dkr(*args: str, timeout: int = 90) -> str:
    return subprocess.run(["docker", *args], capture_output=True, text=True,
                          timeout=timeout).stdout.strip()


def wait_cmds_idle(timeout: int = 150) -> bool:
    for _ in range(timeout // 10):
        s, cmds = api("GET", "/command")
        if isinstance(cmds, list) and not [c for c in cmds
                                           if c.get("status") in ("started", "queued")]:
            return True
        time.sleep(10)
    return False


# ---------------------------------------------------------------- config.xml
m = re.search(r"<ApiKey>([^<]+)</ApiKey>", open("sonarr/config/config.xml").read())
assert m, "sem ApiKey em sonarr/config/config.xml"
_key = m.group(1)

print("== RUN 3 funcional ==")

# ---------------------------------------------------------------- 1. health
s, hl = api("GET", "/health")
if isinstance(hl, list):
    real = [h for h in hl if h["type"] != "Ok" and "update is available" not in h["message"].lower()]
    if real:
        bad(f"health com avisos: {[h['message'][:80] for h in real]}")
    else:
        ok("health do Sonarr limpo (RSS/auto-search/tv-sonarr OK)")
else:
    bad(f"health: resposta {s}")

# ---------------------------------------------------------------- 2. auth/UI
s, h = api("GET", "/config/host")
if isinstance(h, dict) and h.get("authenticationMethod") == "forms":
    ok("auth da UI: forms (LAN sem login)")
else:
    bad(f"auth da UI: method={h.get('authenticationMethod') if isinstance(h, dict) else s}")
# o PUT de /config/host aceita (202) e reinicia o Sonarr; aguarda a SPA subir
spa_ok = False
spa_erro = ""
for tentativa in range(20):
    try:
        resp = urllib.request.urlopen(urllib.request.Request(f"{SONARR}/",
                                                             headers={"Host": "sonarr.localhost"}),
                                      timeout=30)
        status = resp.status
        html = resp.read().decode("utf-8", "replace")
        if "window.Sonarr" in html:
            ok("UI do Sonarr abre direto (SPA, sem gate/login)")
            spa_ok = True
            break
        spa_erro = f"HTTP {status}, {SONARR}/, Host sonarr.localhost, {len(html)}b) inicio={html[:160]!r}"
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", "replace")
        spa_erro = f"HTTP {e.code}, {SONARR}/, Host sonarr.localhost, {len(body)}b) inicio={body[:160]!r}"
    except Exception as e:  # noqa: BLE001
        spa_erro = f"excecao: {e}"
    if tentativa < 19:
        time.sleep(3)
if not spa_ok:
    if spa_erro.startswith("HTTP"):
        bad(f"UI do Sonarr nao e a SPA ({spa_erro}")
    else:
        bad(f"UI do Sonarr: {spa_erro}")

# ---------------------------------------------------------------- 3+4. mock + license + corrida
# 3a. mock do AniList no proprio nginx do test (location fixa -> Disney+/Star+)
conf = "nginx/nginx.conf"
src = open(conf).read()
if "/anilist-mock" not in src:
    mock_json = ('{"data":{"Media":{"title":{"romaji":"Bleach","english":"Bleach"},'
                 '"streamingEpisodes":[],"externalLinks":[{"site":"Star+"},'
                 '{"site":"Crunchyroll"}]}}}')
    anchor = "    }\n\n    # SONARR (UI usa SignalR"
    assert anchor in src, "anchor do default server no nginx.conf"
    block = (f"        location = /anilist-mock {{\n"
             f"            default_type application/json;\n"
             f"            return 200 '{mock_json}';\n"
             f"        }}\n    }}\n\n    # SONARR (UI usa SignalR")
    open(conf, "w").write(src.replace(anchor, block, 1))
    subprocess.run(["docker", "restart", f"{PRE}nginx"], check=True, timeout=120)
    time.sleep(5)
# o script dentro do sonarr aponta pro mock
tem_script = subprocess.run(
    ["docker", "exec", f"{PRE}sonarr", "sh", "-c",
     "test -f /config/scripts/sonarr-license-br.sh"],
    capture_output=True).returncode == 0
if tem_script:
    dkr("exec", f"{PRE}sonarr", "sh", "-c",
    "sed -i 's|https://graphql.anilist.co/|http://" + PRE + "nginx/anilist-mock|' "
    "/config/scripts/sonarr-license-br.sh")
else:
    print("  (skip) script de licenca nao esta no container — mock do AniList pulado")

# limpa series/queue existentes
for ser in (api("GET", "/series")[1] or []):
    api("DELETE", f"/series/{ser['id']}?deleteFiles=false")
q = (api("GET", "/queue?pageSize=50")[1] or {})
for item in q.get("records", []):
    api("DELETE", f"/queue/{item['id']}?removeFromClient=true&blocklist=true")
time.sleep(2)

# add Bleach: monitor=future + search nativo (profile inicial CR default; script -> DSNP)
profiles = {p["name"]: p["id"] for p in api("GET", "/qualityprofile")[1]}
rev = {v: k for k, v in profiles.items()}
_, lookup = api("GET", f"/series/lookup?term={urllib.parse.quote('Bleach')}")
# lookup nao-lista = a API respondeu erro (401 por chave/porta errada, 5xx, timeout). Antes isso
# virava StopIteration e derrubava o RUN 3 com traceback, sem dizer o motivo.
if not isinstance(lookup, list):
    bad(f"lookup de serie falhou (API respondeu: {str(lookup)[:120]})")
    sys.exit(1)
# O lookup vai no TVDB pelo Skyhook (servico do Sonarr, na rede): e' dependencia EXTERNA e
# responde parcial enquanto o cache esta' frio ou sob rate limit. Ja' aconteceu de voltar 5
# resultados sem o 'Bleach' no meio e o RUN 3 falhar sozinho, com a busca funcionando segundos
# depois. Entao tenta algumas vezes antes de acusar.
cand, tentativas = None, 0
for tentativa in range(3):
    tentativas = tentativa + 1
    cand = next((x for x in lookup if x["title"].lower() == "bleach"), None)
    if cand:
        break
    time.sleep(5)
    _, lookup = api("GET", f"/series/lookup?term={urllib.parse.quote('Bleach')}")
    if not isinstance(lookup, list):
        break
if cand is None:
    bad(f"lookup nao trouxe 'Bleach' ({len(lookup) if isinstance(lookup, list) else '?'} "
        f"resultados em {tentativas} tentativa(s) — TVDB/Skyhook fora?)")
    sys.exit(1)
if tentativas > 1:
    ok(f"lookup do 'Bleach' so' veio na tentativa {tentativas} (TVDB/Skyhook instavel)")
body = {k: v for k, v in cand.items() if k not in ("id", "images", "seasons")}
body.update({"qualityProfileId": profiles["CR default"], "rootFolderPath": "/animes",
             "seasonFolder": False, "monitored": True, "seriesType": "anime",
             "addOptions": {"monitor": "future", "searchForMissingEpisodes": True}})
s, created = api("POST", "/series", body)
if s != 201:
    bad(f"add Bleach: HTTP {s}")
    sys.exit(1)
SID = created["id"]
print("  (series Bleach id=%s adicionada com monitor=future)" % SID)

# aguarda o onSeriesAdd (profile via mock ~40s) + politica de monitor (~90s)
time.sleep(50)
s, ser = api("GET", f"/series/{SID}")
if isinstance(ser, dict):
    got = rev.get(ser.get("qualityProfileId"))
    if got == "DSNP":
        ok("script de license aplicou DSNP (mock AniList: Star+/Disney -> DSNP)")
    elif not tem_script:
        print("  (skip) profile apos onSeriesAdd: sem o script de licenca instalado "
              "(HUB=0 sem hub) — o caminho direto nao existe neste repo")
    else:
        bad(f"profile apos onSeriesAdd: {got} (esperado DSNP)")
else:
    bad(f"GET series: {s}")

# regression da corrida: politica future precisa desmonitorar o passado e a queue ficar 0.
#
# Duas licoes medidas num clone local (Bleach, 423 eps):
#  1. o Sonarr desmonitora season a season — 416 -> 380 -> 227 -> 22 -> 0 ao longo de ~50 s.
#     Esperar "poucos eps monitorados" aceitava um meio da descida: era corrida, nao estado.
#     Agora o laco espera o conjunto ESTABILIZAR (duas leituras iguais).
#  2. a expectativa tem de sair dos DADOS, nao de um numero fixo. monitor=future monitora o
#     que ainda nao foi ao ar; depois de 2026-10-26 (S17E50) o Bleach nao tem mais ep futuro
#     e "1 a 6 eps da S17 monitorados" virou impossivel por calendario — falhava com o
#     produto intacto. O invariante que nao expira: nenhum ep JA' exibido fica monitorado, e
#     todo ep futuro (quando existe) fica. A contagem de futuros e' medida, nao presumida.
def _now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def _snap():
    eps = api("GET", f"/episode?seriesId={SID}", timeout=120)[1] or []
    mon = [e for e in eps if e.get("monitored")]
    past = [e for e in eps if e.get("airDateUtc") and e["airDateUtc"] <= _now()]
    fut = [e for e in eps if e.get("airDateUtc") and e["airDateUtc"] > _now()]
    return len(eps), mon, past, fut


prev, settled = None, False
eps_total, mon, past, fut = 0, [], [], []
for _ in range(12):  # janela de ~180 s
    eps_total, mon, past, fut = _snap()
    key = (eps_total, len(mon), len(past), len(fut))
    if key == prev:
        settled = True
        break
    prev = key
    time.sleep(15)

mon_past = [e for e in mon if e.get("airDateUtc") and e["airDateUtc"] <= _now()]
fut_ids = {e["id"] for e in fut}
mon_fut = {e["id"] for e in mon if e["id"] in fut_ids}
if not settled:
    bad("politica de monitor nao estabilizou em 180 s "
        f"({len(mon)} eps monitorados de {eps_total})")
elif mon_past:
    bad(f"monitor=future nao aplicou: {len(mon_past)} ep(s) ja' exibido(s) ainda monitorado(s) "
        f"(ex: S{mon_past[0].get('seasonNumber')}E{mon_past[0].get('episodeNumber')})")
elif fut and mon_fut != fut_ids:
    bad(f"monitor=future nao cobriu os eps futuros: {len(mon_fut)}/{len(fut_ids)} monitorados")
elif fut:
    ok(f"monitor=future aplicou: {len(fut)} ep(s) futuro(s) monitorado(s), "
       f"0 ep(s) ja' exibido(s) monitorado(s) de {eps_total}")
else:
    ok(f"monitor=future aplicou: nenhum ep futuro no TVDB hoje (ultimo ja' exibido), "
       f"0 ep(s) ja' exibido(s) monitorado(s) de {eps_total} — nada a monitorar")
s, q = api("GET", "/queue?pageSize=20")
nq = q.get("totalRecords") if isinstance(q, dict) else -1
if nq == 0:
    ok("queue 0 — nenhum pack antigo gravado (regression da corrida)")
else:
    bad(f"queue com {nq} itens (pack antigo foi gravado!)")

# ---------------------------------------------------------------- 5. plex
if CLAIM:
    # claima via env (init-plex-claim do linuxserver) e roda o plex-library
    env = ".env"
    e = open(env).read()
    e = re.sub(r"^PLEX_CLAIM=.*$", f"PLEX_CLAIM={CLAIM}", e, flags=re.M) or e
    if "PLEX_CLAIM=" not in e:
        e += f"\nPLEX_CLAIM={CLAIM}\n"
    open(env, "w").write(e)
    subprocess.run(["docker", "compose", "up", "-d", "plex"], check=True, timeout=300)
    claimed = False
    for _ in range(40):  # ate ~2min (claim code expira ~4min; gere perto do run)
        time.sleep(3)
        try:
            idn = urllib.request.urlopen(f"http://127.0.0.1:{PLEX_PORT}/identity",
                                         timeout=5).read().decode()
            if 'claimed="1"' in idn:
                claimed = True
                break
        except Exception:  # noqa: BLE001
            pass
    if claimed:
        ok("Plex claimado (claimed=1)")
        r = subprocess.run(["python3", "scripts/plex-library.py"], capture_output=True,
                           text=True, timeout=600, env={**os.environ,
                                                        "PLEX_CONTAINER": PLEX_CT,
                                                        "PLEX_PORT": PLEX_PORT})
        if "HTTP 200" in r.stdout:
            ok("plex-library com token real: scan HTTP 200")
        else:
            bad(f"plex-library sem scan 200: {r.stdout[-200:]} {r.stderr[-200:]}")

        # prefs de operacao pelo mesmo caminho do setup: o backup agendado do
        # banco fica off (travou o pool de conexoes do SQLite em prod, 25/09).
        # Confere no ESTADO do servidor (GET /:/prefs), nao no stdout do script.
        r = subprocess.run(["python3", "scripts/plex-prefs.py"], capture_output=True,
                           text=True, timeout=120,
                           env={**os.environ, "PLEX_PORT": PLEX_PORT})
        prefs_xml = ("config/Library/Application Support/Plex Media Server"
                     "/Preferences.xml")
        tok = ""
        if os.path.exists(prefs_xml):
            m = re.search(r'PlexOnlineToken="([^"]+)"', open(prefs_xml).read())
            tok = m.group(1) if m else ""
        body = ""
        try:
            body = urllib.request.urlopen(
                f"http://127.0.0.1:{PLEX_PORT}/:/prefs?X-Plex-Token={tok}",
                timeout=15).read().decode("utf-8", "ignore")
        except Exception as e:  # noqa: BLE001 — sem corpo: o check abaixo falha
            bad(f"prefs do Plex inacessiveis: {e}")
        if r.returncode == 0 and re.search(
                r'<Setting id="ButlerTaskBackupDatabase"[^>]*value="0"', body):
            ok("plex-prefs: ButlerTaskBackupDatabase=0 no servidor")
        else:
            bad(f"plex-prefs nao aplicou backup off: rc={r.returncode} "
                f"{r.stdout[-160:]} {r.stderr[-160:]}")
    else:
        bad("Plex nao claimou (codigo expirado? gere E2E_PLEX_CLAIM perto do run)")
else:
    print("  (Plex claimado: skip — passe E2E_PLEX_CLAIM p/ cobrir o path claimado)")

# ---------------------------------------------------------------- cleanup
for ser in (api("GET", "/series")[1] or []):
    api("DELETE", f"/series/{ser['id']}?deleteFiles=false")
q = (api("GET", "/queue?pageSize=50")[1] or {})
for item in q.get("records", []):
    api("DELETE", f"/queue/{item['id']}?removeFromClient=true&blocklist=false")

print("")
print(f"== RUN 3: {PASS} passaram, {FAIL} falharam ==")
sys.exit(0 if FAIL == 0 else 1)
