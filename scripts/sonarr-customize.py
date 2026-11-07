#!/usr/bin/env python3
"""sonarr-customize.py — configura o Sonarr inteiro (idempotente).

Garante o download client Transmission + indexer Nyaa (creates se faltar, testa
na createsção), custom formats, os 4 profiles (CR default/DSNP/AMZ/Generic) com
os scores da matriz em sonarr/profiles.json, remove profiles padrão não usados,
creates a notification CustomScript (onSeriesAdd) e instala o script de licença BR.
Com HUB=1 a notification `Hub: all events` e' uma Webhook NATIVA apontando para
http://hub:8095/ingest?origem=sonarr (o hub roteia por eventType; nenhum script mora no container do
Sonarr). O `?origem=` nao e' decorativo: com mais de um producer na topologia (sonarr + translator,
e transmission no flavor com ANIME=1) o `/ingest` recusa o POST ambíguo com 400 e o Sonarr marca a
notification como invalida — ela some da API e nenhum event do Sonarr nasce. E DESLIGA o path
direto: remove a notification `PT-BR Subs → Tradução`
(quem delivery a tradução passa a ser o hub, com o translator subscriber de
`media.imported`; a topologia mora em scripts/events.json e o hub applies no boot), as três
notifications diretas que viram command do hub (`Licença BR → Profile`,
`Prioritize Episodes (queue)`, `Import Progressive (pack)`) e a `Jellyfin Refresh`
(que vira o command jellyfin-refresh), sem install os scripts correspondentes no
container do Sonarr (a ação não pode rodar duas vezes). Também limpa os scripts
mortos do container (sonarr-license-br.sh, sonarr-prioritize-episodes.sh,
sonarr-progressive-import.sh, translator-notify.sh) e o log bus-notify.log.
Com HUB=0 as três continuam no path direto.
Sem o hub (HUB=0) o translator ainda usa o path direto: com PTBR_SUBS=1 instala
o notify do translator (onDownload/onUpgrade), que pede a tradução EN->PT-BR da
subtitle embutida no event de import.
Instala também o sonarr-prioritize-episodes.sh (onGrab), que reordena a queue do
Transmission por episódio — os primeiros eps de uma série new baixam primeiro
(PRIORIZA_EPS=0 desliga).
E o sonarr-progressive-import.sh (onGrab), que importa os eps de um season pack
conforme cada file termina, pra assistir o ep 1 sem esperar o pack inteiro
(IMPORT_PROGRESSIVO=0 desliga).

Uso (repo root):  python3 scripts/sonarr-customize.py
Env: SONARR_BASE (ambiente -> .env do stack -> default http://127.0.0.1:32560) — via nginx
     com Host header;
     aponte direto pro container (ex: http://localhost:8989) em tests.
"""
import json
import os
import re
import shutil
import time
import urllib.request
import uuid
from typing import Any
from urllib.error import HTTPError

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def _flag_do_env(nome: str) -> str:
    """Le' uma flag do .env do stack (mesma regra do setup.sh).

    O script pode ser rodado a mao (o setup imprime esse fallback quando o customize
    falha) e nesse caso o ambiente nao tem as flags — sem esta leitura, HUB=1 no .env
    virava HUB_ON=False e a secao 8b apagava a webhook -> /ingest do hub sem recriar.
    """
    try:
        with open(os.path.join(ROOT, ".env")) as fh:
            for linha in fh:
                if linha.startswith(nome + "="):
                    return linha.split("=", 1)[1].strip()
    except OSError:
        pass
    return ""


# SONARR_BASE: ambiente -> .env do stack -> default do prod. O default sozinho e' uma armadilha
# quando o script e' rodado a mao num stack que nao e' o de casa (o setup imprime esse fallback):
# sem a leitura do .env ele falava com o nginx do PROD e aplicava a config no Sonarr errado.
BASE = (os.environ.get("SONARR_BASE") or _flag_do_env("SONARR_BASE")
        or "http://127.0.0.1:32560").rstrip("/")
API = BASE + "/api/v3"
CONFIG_XML = os.path.join(ROOT, "sonarr", "config", "config.xml")
TARGETS = {"CR default", "DSNP", "AMZ", "Generic"}
SCRIPT_SRC = os.path.join(ROOT, "scripts", "sonarr-license-br.sh")
SCRIPT_DST = os.path.join(ROOT, "sonarr", "config", "scripts", "sonarr-license-br.sh")
PTBR_SRC = os.path.join(ROOT, "scripts", "translator-notify.sh")
PTBR_DST = os.path.join(ROOT, "sonarr", "config", "scripts", "translator-notify.sh")
PTBR_ON = (os.environ.get("PTBR_SUBS") or _flag_do_env("PTBR_SUBS")) == "1"
PRIORIZA_SRC = os.path.join(ROOT, "scripts", "sonarr-prioritize-episodes.sh")
PRIORIZA_DST = os.path.join(ROOT, "sonarr", "config", "scripts", "sonarr-prioritize-episodes.sh")
PRIORIZA_ON = (os.environ.get("PRIORIZA_EPS") or _flag_do_env("PRIORIZA_EPS") or "1") not in ("0", "false", "no")
IMP_SRC = os.path.join(ROOT, "scripts", "sonarr-progressive-import.sh")
IMP_DST = os.path.join(ROOT, "sonarr", "config", "scripts", "sonarr-progressive-import.sh")
IMP_ON = (os.environ.get("IMPORT_PROGRESSIVO") or _flag_do_env("IMPORT_PROGRESSIVO") or "1") not in ("0", "false", "no")
# O hook `sonarr-bus-notify.sh` foi APOSENTADO: o Sonarr manda o payload dele por uma
# notification Webhook nativa direto pro `POST /ingest?origem=sonarr` do hub, que roteia por
# `eventType` pela table de routes (scripts/events.json). Nenhum script mora no container.
# O `origem` e' obrigatorio: a topologia declara mais de um producer (sonarr + translator),
# e sem ele o hub responde 400 `ProdutorAmbiguo` em vez de adivinhar de quem e' o payload.
HUB_ON = (os.environ.get("HUB") or _flag_do_env("HUB")) == "1"
SCRIPTS_DST = os.path.join(ROOT, "sonarr", "config", "scripts")
# Scripts/logs que o hub aposenta quando HUB=1: sem eles nenhum hook antigo
# pode rodar a acao de new por fora do hub.
MORTOS = ("sonarr-license-br.sh", "sonarr-prioritize-episodes.sh",
          "sonarr-progressive-import.sh", "translator-notify.sh",
          "bus-notify.log")
_key: str = ""


def api(method: str, path: str, body: Any = None) -> tuple[int, Any]:
    """Retorna (status, json|None). Levanta error se a API nao responder."""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        f"{API}{path}", data=data, method=method,
        headers={"X-Api-Key": _key, "Host": "sonarr.localhost",
                 "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else None
    except HTTPError as e:
        raw = e.read().decode()[:200]
        return e.code, raw


def get(path: str) -> Any:
    s, j = api("GET", path)
    if s != 200:
        raise SystemExit(f"GET {path} -> HTTP {s}: {j}")
    return j


def post(path: str, body: Any) -> tuple[int, Any]:
    return api("POST", path, body)


def put(path: str, body: Any) -> tuple[int, Any]:
    return api("PUT", path, body)


CLIENT = {"enable": True, "priority": 1, "name": "Transmission",
          "implementation": "Transmission", "implementationName": "Transmission",
          "configContract": "TransmissionSettings",
          "fields": [{"name": "host", "value": os.environ.get("TRANSMISSION_HOST") or "transmission"},
                     {"name": "port", "value": 9091},
                     {"name": "useSsl", "value": False},
                     {"name": "urlBase", "value": "/transmission"},
                     {"name": "username", "value": "transmission"},
                     {"name": "password", "value": "transmission"},
                     {"name": "tvCategory", "value": "tv-sonarr"},
                     {"name": "addPaused", "value": False},
                     {"name": "recentTvPriority", "value": 0},
                     {"name": "olderTvPriority", "value": 0}]}

INDEXER = {"name": "Nyaa", "implementation": "Nyaa",
           "implementationName": "Nyaa", "configContract": "NyaaSettings",
           "enableRss": True, "enableAutomaticSearch": True,
           "enableInteractiveSearch": True,
           "fields": [{"name": "baseUrl", "value": "https://nyaa.si"},
                      {"name": "animeStandardFormatSearch", "value": True},
                      {"name": "additionalParameters", "value": "&c=1_2&f=0"},
                      {"name": "minimumSeeders", "value": 1},
                      {"name": "rejectBlocklistedTorrentHashesWhileGrabbing", "value": True},
                      {"name": "multiLanguages", "value": [0]},
                      {"name": "failDownloads", "value": [0]}]}


def _conn_error(s: int, j: Any) -> bool:
    """400 com excecao de conexao = service ainda subindo (ex: transmission atras da vpn)."""
    if s != 400:
        return False
    t = str(j).lower()
    return any(k in t for k in ("connection refused", "timed out", "timeout",
                                "unable to connect", "no connection could be made"))


def _msg(j: Any) -> str:
    """Extrai errorMessage do body de error do Sonarr p/ print limpo."""
    if isinstance(j, str):  # api() devolve string crua em HTTPError — tenta parsear
        try:
            j = json.loads(j)
        except (ValueError, TypeError):
            return j[:200]
    if isinstance(j, list) and j and isinstance(j[0], dict):
        return str(j[0].get("errorMessage", j))
    if isinstance(j, dict):
        return str(j.get("errorMessage", j))
    return str(j)[:200]


def _post_retry(path: str, body: dict, label: str) -> tuple[int, Any]:
    """POST com retry (~2min) p/ services que sobem devagar (vpn/transmission)."""
    for i in range(12):
        s, j = post(path, body)
        if s in (200, 201) or not _conn_error(s, j):
            return s, j
        print(f"    {label}: service ainda subindo ({_msg(j)}) — "
              f"tentativa {i + 1}/12")
        time.sleep(10)
    return s, j


def _ensure(kind: str, plural: str, name: str, payload: dict,
             flags: tuple[str, ...] = (), sync_fields: tuple[str, ...] = ()) -> None:
    """Creates se nao existir (por name); repara flags desabilitadas de instalacoes
    antigas (payload pre-enableRss) E sincroniza `sync_fields` divergentes (ex.: host/port
    do download client quando o nome do servico muda — um `bus:9090` velho deixava o
    client em erro para sempre, porque so' a existencia era checada).
    'should be unique' no POST = ja existe."""
    items = get(f"/{plural}")
    item = next((c for c in items if c.get("name") == name), None)
    if item:
        body = dict(item)
        mudou: list[str] = []
        if flags and any(not item.get(f) for f in flags):
            for f in flags:
                body[f] = True
            mudou += list(flags)
        if sync_fields:
            novos = {f["name"]: f.get("value") for f in payload.get("fields", [])
                     if f.get("name") in sync_fields}
            atuais = {f.get("name"): f.get("value") for f in item.get("fields", [])
                      if f.get("name") in sync_fields}
            dif = {k: v for k, v in novos.items() if k in atuais and atuais[k] != v}
            if dif:
                # merge: preserva os outros fields como estao, troca so' os divergentes
                body["fields"] = [dict(f, value=dif[f["name"]]) if f.get("name") in dif else f
                                  for f in item.get("fields", [])]
                mudou += [f"{k}={v}" for k, v in dif.items()]
        if mudou:
            s, j = api("PUT", f"/{plural}/{item['id']}", body)
            if s in (200, 202):
                print(f"  {kind} {name}: ja existe ({', '.join(mudou)})")
            else:
                print(f"  {kind} {name}: FALHOU sync ({', '.join(mudou)}) HTTP {s} {_msg(j)}")
        else:
            print(f"  {kind} {name}: ja existe")
        return
    s, j = _post_retry(f"/{plural}", payload, f"criando {kind} {name}")
    if s == 201:
        print(f"  {kind} {name}: criado (id={j['id'] if isinstance(j, dict) else '?'})")
        # /test valida unicidade de name — usa name temporario unico p/ testar
        # a CONEXAO de verdade (o name recem-criado ocuparia o proprio test)
        probe = dict(payload)
        probe["name"] = f"{name}-test-{uuid.uuid4().hex[:6]}"
        s2, j2 = _post_retry(f"/{plural}/test", probe, f"testando {kind} {name}")
        if s2 == 200 and (not isinstance(j2, dict) or j2.get("isValid", True)):
            print(f"  {kind} {name}: test de conexao OK")
        else:
            print(f"  {kind} {name}: test FALHOU (HTTP {s2}) {_msg(j2)}")
    elif s == 400 and "should be unique" in str(j).lower():
        print(f"  {kind} {name}: ja existe (criado em run anterior)")
    else:
        print(f"  {kind} {name}: FALHOU HTTP {s} {_msg(j)}")
        if _conn_error(s, j):
            print("    o service nao respondeu em ~2min — confira 'docker compose ps'")
            print("    (o transmission espera a vpn ficar healthy; a vpn registra na Cloudflare)")


EVENTS_CUSTOM = ("onGrab", "onDownload", "onImport", "onUpgrade", "onRename",
                  "onSeriesAdd", "onSeriesDelete", "onEpisodeFileDelete")


def _ensure_custom_script(name: str, path: str,
                          events: tuple[str, ...]) -> None:
    """Creates/updates uma notification CustomScript com os events pedidos.

    Idempotente (por name): creates se faltar e repara flags/path divergentes —
    instalacoes antigas (ex.: so onDownload/onUpgrade) precisam do PUT pra
    passar a publicar todos os events.
    """
    quer = {e: e in events for e in EVENTS_CUSTOM}
    quer["path"] = path
    item = next((n for n in get("/notification") if n.get("name") == name), None)
    if item is None:
        body = {"name": name, "implementation": "CustomScript",
                "configContract": "CustomScriptSettings", **quer,
                "fields": [{"name": "path", "value": path},
                           {"name": "arguments", "value": ""}]}
        s, j = post("/notification", body)
        print(f"  notification {name}: "
              f"{'criada' if s == 201 else f'FALHOU HTTP {s} {_msg(j)}'}")
        return
    atual = {e: bool(item.get(e)) for e in EVENTS_CUSTOM}
    atual["path"] = next((f.get("value") for f in (item.get("fields") or [])
                          if f.get("name") == "path"), None)
    if atual != quer:
        body = dict(item)
        body.update({e: e in events for e in EVENTS_CUSTOM})
        for f in body.get("fields", []):
            if f.get("name") == "path":
                f["value"] = path
        s, j = api("PUT", f"/notification/{item['id']}", body)
        print(f"  notification {name}: atualizada (HTTP {s})"
              + ("" if s in (200, 202) else f" {_msg(j)}"))
    else:
        print(f"  notification {name}: ja existe")


def _ensure_webhook(name: str, url: str, events: tuple[str, ...]) -> None:
    """Creates/updates uma notification Webhook NATIVA (configContract WebhookSettings).

    Substitui o CustomScript do hub: o Sonarr passa a mandar o payload dele direto pro
    `POST /ingest`, que roteia por `eventType`. Se existir uma notification com o mesmo
    name mas de outro kind (CustomScript, do modelo antigo), ela sai antes: o PUT nao
    troca a `implementation`.
    """
    item = next((n for n in get("/notification") if n.get("name") == name), None)
    if item is not None and item.get("implementation") != "Webhook":
        api("DELETE", f"/notification/{item['id']}")
        print(f"  notification {name}: {item.get('implementation')} antiga removida "
              "(vira Webhook nativa)")
        item = None
    quer = {e: e in events for e in EVENTS_CUSTOM}
    if item is None:
        body = {"name": name, "implementation": "Webhook",
                "configContract": "WebhookSettings", **quer,
                "fields": [{"name": "url", "value": url},
                           {"name": "method", "value": 1}]}
        s, j = post("/notification", body)
        print(f"  notification {name} (Webhook): "
              f"{'criada' if s == 201 else f'FALHOU HTTP {s} {_msg(j)}'}")
        return
    atual: dict[str, Any] = {e: bool(item.get(e)) for e in EVENTS_CUSTOM}
    atual["url"] = next((f.get("value") for f in (item.get("fields") or [])
                         if f.get("name") == "url"), None)
    if atual != quer:
        body = dict(item)
        body.update({e: e in events for e in EVENTS_CUSTOM})
        for f in body.get("fields", []):
            if f.get("name") == "url":
                f["value"] = url
        s, j = api("PUT", f"/notification/{item['id']}", body)
        print(f"  notification {name} (Webhook): atualizada (HTTP {s})"
              + ("" if s in (200, 202) else f" {_msg(j)}"))
    else:
        print(f"  notification {name} (Webhook): ja existe")


def _remove_notification(name: str, reason: str = "") -> None:
    """Remove uma notification direta pelo name (idempotente).

    Usada quando o hub assume a delivery (HUB=1): o path direto precisa sair
    pra acao nao rodar duas vezes. Loga o que removeu.
    """
    for n in get("/notification"):
        if n.get("name") == name:
            s, _ = api("DELETE", f"/notification/{n['id']}")
            extra = f" — {reason}" if reason else ""
            print(f"  notification direta '{name}': "
                  + (f"removida{extra}" if s == 200 else f"HTTP {s}"))
            return
    print(f"  notification direta '{name}': ja missing")


def _remove_file(name: str, reason: str = "") -> None:
    """Remove um script/log do container do Sonarr (idempotente).

    Usada quando o hub assume a delivery (HUB=1): o script do path direto
    nao pode sobrar no container, senao um hook antigo (ou um manual) chama a
    acao de new. Loga o que removeu.
    """
    path = os.path.join(SCRIPTS_DST, name)
    if os.path.exists(path):
        try:
            os.remove(path)
            extra = f" — {reason}" if reason else ""
            print(f"  script morto '{name}': removido{extra}")
        except OSError as exc:
            print(f"  script morto '{name}': FALHOU ({exc})")
    else:
        print(f"  script morto '{name}': ja missing")


def ensure_download_client() -> None:
    # sync_fields: um client antigo apontando para um nome de servico que mudou (ex.: `bus:9090`
    # antes do rename para `hub`/`vpn`) fica em erro permanente no Sonarr — a checagem de
    # existencia sozinha nunca o corrige.
    _ensure("Download client", "downloadclient", "Transmission", CLIENT,
            sync_fields=("host", "port", "urlBase"))


def ensure_indexer() -> None:
    _ensure("Indexer", "indexer", "Nyaa", INDEXER,
            flags=("enableRss", "enableAutomaticSearch", "enableInteractiveSearch"))


def ensure_ui_auth_off() -> None:
    """Acesso LAN sem login: forms + disabledForLocalAddresses (o Sonarr fresco
    bloqueia o 1o acesso com 'configure authentication'; method=none NAO resolve —
    o Sonarr normaliza required=enabled e mostra o gate). Quem vem de fora da
    LAN ainda e received pelo login forms (credencial de reserva gerada aqui).
    API (ApiKey) segue intacta. Enums numericos no PUT; GET devolve strings.

    O Sonarr (>= 4.0.20, fix do advisory CVE-2026-30975) passa a exigir login em
    requests com X-Forwarded-For (medido; trustedNetworks nao resolve), por isso
    a rota do Sonarr no nginx nao repassa XFF."""
    s, h = api("GET", "/config/host")
    ok = (h.get("authenticationMethod") == "forms"
          and h.get("authenticationRequired") == "disabledForLocalAddresses")
    if ok and h.get("username") and h.get("allowedHosts"):
        print("  Auth da UI: LAN sem login (forms + disabledForLocalAddresses)")
        return
    if not h.get("username"):
        h["username"] = "admin"
    if not h.get("password"):
        reserve = uuid.uuid4().hex[:10]
        h["password"] = h["passwordConfirmation"] = reserve
    if not (h.get("allowedHosts") or "").strip():
        # O Sonarr atual recusa o PUT de auth sem AllowedHosts. Sintaxe aceita
        # (AllowedHostsParser.IsValidHost): hostname/IP ou curinga '*.dominio' — um
        # '*' sozinho e' REJEITADO (HTTP 400, medido na imagem de 26/set/2026).
        # 'sonarr.localhost' entra explicito porque o proprio api() deste script manda
        # esse Host header, e sem ele o script quebra a si mesmo.
        _hosts = ["localhost", "127.0.0.1", "sonarr", "sonarr.localhost", "*.localhost", "*.local"]
        _lan = (os.environ.get("LAN_IP") or "").strip()
        if _lan and _lan not in _hosts:
            _hosts.append(_lan)
        h["allowedHosts"] = ",".join(_hosts)
    h["authenticationMethod"] = 2   # forms
    h["authenticationRequired"] = 1  # disabledForLocalAddresses
    s, j = api("PUT", "/config/host", h)
    new = f" (reserva: admin / {reserve})" if "reserve" in locals() else ""
    print(f"  Auth da UI: LAN sem login aplicado{new}" if s in (200, 202)
          else f"  Auth da UI: FALHOU HTTP {s} {j}")


def ensure_root_folder(path: str = "/animes") -> None:
    """Registra a root folder de media (sem ela o Add Series da UI failure com
    'Root Folder Path must not be empty')."""
    folders = get("/rootfolder")
    if any(r.get("path") == path for r in folders):
        print(f"  Root folder {path}: ja existe")
        return
    s, j = post("/rootfolder", {"path": path})
    print(f"  Root folder {path}: {'registrada' if s == 201 else f'FALHOU HTTP {s} {j}'}")


def main():
    global _key
    if not os.path.exists(CONFIG_XML):
        raise SystemExit(f"sem {CONFIG_XML} — rode o setup.sh / compose up primeiro")
    m = re.search(r"<ApiKey>([^<]+)</ApiKey>", open(CONFIG_XML).read())
    if not m:
        raise SystemExit(f"sem ApiKey em {CONFIG_XML}")
    _key = m.group(1)
    print(f"  Sonarr base: {BASE}")

    # 0) version do Sonarr (warning do bug v4 #8770 — re-grab de hash ja importado)
    try:
        st = get("/system/status")
        ver = str((st or {}).get("version", "?"))
        if ver.startswith("4."):
            print(f"  Sonarr v{ver} — bug conhecido #8770 (re-grab de release ja "
                  f"importado nao re-importa): resolvido no v5; workaround: "
                  f"restart do sonarr")
        else:
            print(f"  Sonarr v{ver}")
    except Exception:  # noqa: BLE001
        pass

    # 1) auth da UI off + root folder + download client + indexer (idempotente)
    ensure_ui_auth_off()
    ensure_root_folder()
    ensure_download_client()
    ensure_indexer()

    formats = json.load(open(os.path.join(ROOT, "sonarr", "custom-formats.json")))
    profiles = json.load(open(os.path.join(ROOT, "sonarr", "profiles.json")))

    # 2) custom formats (creates faltantes; REPARA regex se o template mudou —
    #    instalacoes antigas precisam do sync p/ keywords novas pegarem)
    existing = {f["name"]: f["id"] for f in get("/customformat")}
    by_name_cf = {f["name"]: f for f in get("/customformat")}
    for cf in formats:
        old = by_name_cf.get(cf["name"])
        if not old:
            body = {"name": cf["name"], "includeCustomFormatWhenRenaming": False,
                    "specifications": [{"name": cf["name"],
                                        "implementation": "ReleaseTitleSpecification",
                                        "negate": False, "required": False,
                                        "fields": [{"name": "value", "value": cf["regex"]}]}]}
            s, j = post("/customformat", body)
            if s == 201:
                existing[cf["name"]] = j["id"]
                print(f"  format {cf['name']}: criado (id={j['id']})")
            else:
                print(f"  format {cf['name']}: FALHOU HTTP {s} {j}")
            continue
        # ja existe: regex do template mudou? PUT so quando diferente
        specs = old.get("specifications") or []
        cur_re = (specs[0].get("fields") or [{}])[0].get("value", "") if specs else ""
        if cur_re != cf["regex"]:
            body = dict(old)
            body["id"] = old["id"]
            for sp in body.get("specifications", []):
                for fld in sp.get("fields", []):
                    if fld.get("name") == "value":
                        fld["value"] = cf["regex"]
            s, j = api("PUT", f"/customformat/{old['id']}", body)
            if s in (200, 202):
                print(f"  format {cf['name']}: regex sincronizada (HTTP {s})")
            else:
                print(f"  format {cf['name']}: sync FALHOU HTTP {s} {j}")
        else:
            print(f"  format {cf['name']}: ja existe")

    # 3) profiles: clone VERBATIM do template (items com ids — o cutoff referencia
    #    ids internos; remover quebra o POST com NullReference) + formatItems novos
    all_profiles = get("/qualityprofile")
    names = {p["name"] for p in all_profiles}
    template = next((p for p in all_profiles if p["name"] not in TARGETS), all_profiles[0])
    for prof in profiles:
        if prof["name"] in names:
            print(f"  profile {prof['name']}: ja existe")
            continue
        body = json.loads(json.dumps(template))
        body["id"] = 0
        body["name"] = prof["name"]
        # upgrades: sem upgradeAllowed o 1o grab e FINAL — release melhor que
        # posta depois (ex: DSNP apos CR, bug Bleach EP46) e rejeitado com
        # 'meets cutoff'. cutoff = grupo WEB 1080p (id 1000+ no template).
        body["upgradeAllowed"] = True
        body["cutoff"] = next((it["id"] for it in body.get("items", [])
                               if it.get("name") == "WEB 1080p"), 1002)
        # POST exige TODOS os CFs no formatItems (senao 400: 'All Custom
        # Formats and no extra ones need to be present') — matriz + 0 pros
        # CFs fora dela (ex: Judas num profile que nao pontua o grupo)
        body["formatItems"] = [{"format": existing[f], "score": prof["scores"].get(f, 0)}
                               for f in existing]
        s, j = post("/qualityprofile", body)
        if s == 201:
            names.add(prof["name"])
            print(f"  profile {prof['name']}: criado (id={j['id']})")
        else:
            print(f"  profile {prof['name']}: FALHOU HTTP {s} {j}")

    # 3b) repara instalacoes antigas: sync de scores + upgradeAllowed/cutoff.
    #     Scores: merge da matriz do profiles.json (so soma/altera os CFs da
    #     matriz, preserva qualquer CF extra que o user tenha adicionado na
    #     UI); upgradeAllowed/cutoff: profiles criados antes do fix nascem
    #     desligados. Idempotente: PUT so quando algo difere.
    all_profiles = get("/qualityprofile")
    by_name = {p["name"]: p for p in all_profiles}
    for prof in profiles:
        p = by_name.get(prof["name"])
        if not p:
            continue
        cutoff = next((it["id"] for it in p.get("items", [])
                       if it.get("name") == "WEB 1080p"), 1002)
        wanted = {f: sc for f, sc in prof["scores"].items() if f in existing}
        # GET devolve formatItems como format:object OU format:id+name no
        # mesmo nivel (espelho do ultimo PUT) — normaliza pelas duas formas
        cur = {}
        for it in p.get("formatItems", []):
            f = it.get("format")
            name = f.get("name") if isinstance(f, dict) else it.get("name")
            if name:
                cur[name] = it["score"]
        body = dict(p)
        # comparacao por MAPA name->score; PUT so soma/altera (nunca remove
        # item — API 400 se o PUT omitir um CF que o profile ja tem)
        if any(cur.get(f) != sc for f, sc in wanted.items()):
            cur.update(wanted)  # merge — preserva CFs fora da matriz
            body["formatItems"] = [{"format": existing[f], "score": sc}
                                   for f, sc in cur.items()]
            needs_put = True
        else:
            needs_put = False
        if not p.get("upgradeAllowed") or p.get("cutoff") != cutoff:
            body["upgradeAllowed"] = True
            body["cutoff"] = cutoff
            needs_put = True
        if needs_put:
            s, j = api("PUT", f"/qualityprofile/{p['id']}", body)
            print(f"  profile {prof['name']}: scores/cutoff sincronizados (HTTP {s})")
        else:
            print(f"  profile {prof['name']}: scores ok")

    # 4) release profile MultiSub — SYNC: creates se faltar, repara se existir
    #    (enabled/required/ignored do json; termos sao regex case-insensitive)
    rp_file = os.path.join(ROOT, "sonarr", "releaseprofile.json")
    if os.path.exists(rp_file):
        rp = json.load(open(rp_file))
        existing_rp = {x["name"]: x for x in get("/releaseprofile")}
        if rp["name"] in existing_rp:
            cur = existing_rp[rp["name"]]
            if (cur["enabled"] != rp["enabled"] or cur["required"] != rp["required"]
                    or cur["ignored"] != rp["ignored"]):
                body = {"name": rp["name"], "enabled": rp["enabled"],
                        "required": rp["required"], "ignored": rp["ignored"],
                        "preferred": cur.get("preferred", []),
                        "tags": cur.get("tags", []), "indexerId": cur.get("indexerId", 0)}
                s, j = put(f"/releaseprofile/{cur['id']}", body)
                print(f"  release profile {rp['name']}: sincronizado (enabled={rp['enabled']})"
                      + ("" if s in (200, 202) else f" FALHOU HTTP {s} {j}"))
            else:
                print(f"  release profile {rp['name']}: ok (enabled={cur['enabled']})")
        else:
            body = {"name": rp["name"], "enabled": rp["enabled"],
                    "required": rp["required"], "ignored": rp["ignored"],
                    "tags": [], "indexerId": 0}
            s, j = post("/releaseprofile", body)
            print(f"  release profile {rp['name']}: {'criado' if s == 201 else f'FALHOU HTTP {s} {j}'}")

    # 5) remove profiles default nao usados — SO depois de todos os alvos existirem
    fresh = get("/qualityprofile")
    have = {p["name"] for p in fresh}
    if TARGETS <= have:
        used = {s["qualityProfileId"] for s in get("/series")}
        keep = {p["id"] for p in fresh if p["name"] in TARGETS}
        for p in fresh:
            if p["id"] not in keep and p["id"] not in used:
                s, _ = api("DELETE", f"/qualityprofile/{p['id']}")
                print(f"  profile {p['name']} (default, sem uso): {'removido' if s == 200 else f'HTTP {s}'}")
    else:
        print(f"  profiles target incompletos ({len(have & TARGETS)}/4) — nada removido")

    # 6) as TRES acoes que o hub passa a entregar por command (license-br em
    #    media.added, prioritize-episodes em episode.grabbed, progressive-import
    #    em media.imported — topologia em scripts/routes.json, aplicada pelo hub) tem path
    #    direto no Sonarr. Com HUB=1 as notifications diretas saem e os scripts
    #    nao sao instalados no container (senao a acao roda duas vezes). Com HUB=0
    #    o comportamento de hoje e mantido.
    existing_n = {n["name"] for n in get("/notification")}
    if HUB_ON:
        _remove_notification("Licença BR → Profile",
                             "quem delivery e o hub via media.added (command license-br)")
        _remove_notification("Prioritize Episodes (queue)",
                             "quem delivery e o hub via episode.grabbed (command prioritize-episodes)")
        _remove_notification("Import Progressive (pack)",
                             "quem delivery e o hub via media.imported (command progressive-import)")
        print("  scripts de license/prioritize-episodes/progressive-import: nao instalados "
              "(HUB=1 — viram commands do hub)")
    elif not os.path.exists(SCRIPT_SRC):
        # Sem hub o caminho direto precisa do script, e ele nao existe neste repo: a versao viva
        # da acao e' o command `license-br` do executor, entregue pelo hub em media.added. Sem hub
        # E sem o script, pular e' melhor que derrubar o setup inteiro (era o que acontecia:
        # FileNotFoundError aqui abortava toda a configuracao do Sonarr).
        print("  licenca BR: sem hub (HUB=0) e sem scripts/sonarr-license-br.sh — notification")
        print("             CustomScript nao instalada (a acao existe como command do hub)")
    else:
        # 6a) script de license PRIMEIRO (a notification valida o path no container)
        os.makedirs(os.path.dirname(SCRIPT_DST), exist_ok=True)
        if not os.path.exists(SCRIPT_DST):
            shutil.copy(SCRIPT_SRC, SCRIPT_DST)
            os.chmod(SCRIPT_DST, 0o755)
            print(f"  script copiado pra {SCRIPT_DST}")
        else:
            print("  script de license: ja installed")

        # 6b) notification CustomScript (onSeriesAdd)
        if "Licença BR → Profile" not in existing_n:
            body = {"name": "Licença BR → Profile", "implementation": "CustomScript",
                    "configContract": "CustomScriptSettings",
                    "onGrab": False, "onDownload": False, "onImport": False,
                    "onRename": False, "onSeriesAdd": True, "onEpisodeFileDelete": False,
                    "fields": [{"name": "path", "value": "/config/scripts/sonarr-license-br.sh"},
                               {"name": "arguments", "value": ""}]}
            s, j = post("/notification", body)
            print(f"  notification Licença BR → Profile: {'criada' if s == 201 else f'FALHOU HTTP {s} {j}'}")
        else:
            print("  notification Licença BR → Profile: ja existe")

    # 8) translator: com o hub enabled (HUB=1) a delivery passa a ser por
    #    assinatura do topic media.imported (scripts/bus-provisionar.py) e o
    #    path DIRETO e disabled — a notification 'PT-BR Subs → Tradução'
    #    (translator-notify.sh) e removida (idempotente). Sem o hub (HUB=0) ele e
    #    o unico path, entao continua sendo criado quando PTBR_SUBS=1.
    if HUB_ON:
        for n in get("/notification"):
            if n.get("name") == "PT-BR Subs → Tradução":
                s2, _ = api("DELETE", f"/notification/{n['id']}")
                print("  notification direta 'PT-BR Subs → Tradução': "
                      + ("removida (agora quem delivery e o hub via media.imported)"
                         if s2 == 200 else f"HTTP {s2}"))
                break
        else:
            print("  notification direta 'PT-BR Subs → Tradução': ja missing")
    elif PTBR_ON and not os.path.exists(PTBR_SRC):
        print("  translator: PTBR_SUBS=1 mas scripts/translator-notify.sh nao existe — "
              "notification nao instalada (a acao existe como command do hub)")
    elif PTBR_ON:
        if not os.path.exists(PTBR_DST):
            shutil.copy(PTBR_SRC, PTBR_DST)
            os.chmod(PTBR_DST, 0o755)
            print(f"  script translator-notify.sh copiado pra {PTBR_DST}")
        else:
            print("  script translator-notify.sh: ja installed")
        if "PT-BR Subs → Tradução" not in existing_n:
            body = {"name": "PT-BR Subs → Tradução", "implementation": "CustomScript",
                    "configContract": "CustomScriptSettings",
                    "onGrab": False, "onDownload": True, "onImport": False,
                    "onUpgrade": True, "onRename": False, "onSeriesAdd": False,
                    "onEpisodeFileDelete": False,
                    "fields": [{"name": "path", "value": "/config/scripts/translator-notify.sh"},
                               {"name": "arguments", "value": ""}]}
            s, j = post("/notification", body)
            print(f"  notification PT-BR Subs → Tradução: {'criada' if s == 201 else f'FALHOU HTTP {s} {j}'}")
        else:
            print("  notification PT-BR Subs → Tradução: ja existe")
    else:
        print("  translator: notify nao installed (rode com PTBR_SUBS=1 pra ativar)")

    # 8b) hub de events (HUB=1): UMA notification com TODOS os events aponta pro
    #     sonarr-bus-notify.sh, que publica um topic por event no hub
    #     (media.imported, media.added, episode.grabbed, series.removed,
    #     file.removed, file.renamed). Os consumidores passam a assinar o
    #     topic em vez de cada um ser chamado direto pelo hook.
    #     Topologia (topics + subscribers): scripts/bus-provisionar.py.
    #
    #     Limpa tambem a notification legada "PT-BR Subtitles" (name antigo do
    #     path direto) e a "Bus: media.imported" (name antigo, so
    #     onDownload/onUpgrade): a idempotencia e POR NOME, entao elas sobrevivem a
    #     atualizacao e fariam o event publicar em dobro.
    s, notifs = api("GET", "/notification")
    legadas = {"PT-BR Subtitles", "Bus: media.imported"}
    for n in notifs if isinstance(notifs, list) else []:
        urls = " ".join(str(f.get("value")) for f in (n.get("fields") or [])
                        if f.get("name") == "url")
        # Idempotencia por URL, nao por nome: qualquer notification apontando pro
        # /ingest e nossa. Casar so por nome deixou uma duplicata pra tras quando o
        # name mudou — e notification duplicada publica o evento em dobro.
        # Com HUB=1 o gatilho e' a propria "Hub: all events": duplicata com outro name
        # publicaria o event duas vezes, entao sai — mas a "Hub: all events" fica (o
        # _ensure_webhook abaixo repara url/events por name). Com HUB=0 nao ha' hub pra
        # receber, entao qualquer webhook -> /ingest e' residuo e sai.
        if (n.get("name") in legadas
                or ("/ingest" in urls and (not HUB_ON or n.get("name") != "Hub: all events"))):
            s2, _ = api("DELETE", f"/notification/{n['id']}")
            print(f"  notification legada {n.get('name')!r}: "
                  f"{'removida' if s2 == 200 else f'HTTP {s2}'}")

    if HUB_ON:
        # `?origem=sonarr` e' obrigatorio: a topologia declara sonarr + translator (e transmission
        # com ANIME=1), entao um POST sem origem e' ambiguo e o hub responde 400 — o Sonarr
        # reprova a notification no teste e ela nem chega a existir (o setup aborta depois).
        _ensure_webhook("Hub: all events", "http://hub:8095/ingest?origem=sonarr",
                        EVENTS_CUSTOM)
        _remove_file("sonarr-bus-notify.sh",
                     "substituido pela Webhook nativa -> POST /ingest no hub")
    else:
        print("  hub: notify nao installed (rode com HUB=1 pra ativar)")

    # 8c) HUB=1: o jellyfin-refresh vira command do hub (media.imported,
    #     series.removed e file.removed). A notification direta
    #     'Jellyfin Refresh' sai e os scripts/logs que so existiam no path
    #     direto sao removidos do container — senao um hook antigo os chama de
    #     new e a acao roda duas vezes. Com HUB=0 nada e tocado.
    if HUB_ON:
        _remove_notification("Jellyfin Refresh",
                             "quem delivery e o hub (command jellyfin-refresh)")
        for morto in MORTOS:
            _remove_file(morto, "path direto substituido pelo hub")

    # 9) prioritize os primeiros episodes na queue do download client (default ON):
    #    no Grab, o script reordena a queue do Transmission por SxxExx e da
    #    prioridade alta de banda aos primeiros. PRIORIZA_EPS=0 desliga.
    if PRIORIZA_ON:
        if HUB_ON:
            print("  prioritize-episodes: path direto disabled (HUB=1 — vira command "
                  "prioritize-episodes em episode.grabbed); script nao installed")
        elif not os.path.exists(PRIORIZA_SRC):
            print("  prioritize-episodes: sem hub (HUB=0) e sem "
                  "scripts/sonarr-prioritize-episodes.sh — notification nao instalada")
        else:
            if not os.path.exists(PRIORIZA_DST):
                shutil.copy(PRIORIZA_SRC, PRIORIZA_DST)
                os.chmod(PRIORIZA_DST, 0o755)
                print(f"  script sonarr-prioritize-episodes.sh copiado pra {PRIORIZA_DST}")
            else:
                print("  script sonarr-prioritize-episodes.sh: ja installed")
            if "Prioritize Episodes (queue)" not in existing_n:
                body = {"name": "Prioritize Episodes (queue)", "implementation": "CustomScript",
                        "configContract": "CustomScriptSettings",
                        "onGrab": True, "onDownload": False, "onImport": False,
                        "onRename": False, "onSeriesAdd": False, "onEpisodeFileDelete": False,
                        "fields": [{"name": "path",
                                    "value": "/config/scripts/sonarr-prioritize-episodes.sh"},
                                   {"name": "arguments", "value": ""}]}
                s, j = post("/notification", body)
                print(f"  notification Prioritize Episodes (queue): "
                      f"{'criada' if s == 201 else f'FALHOU HTTP {s} {j}'}")
            else:
                print("  notification Prioritize Episodes (queue): ja existe")
    else:
        print("  prioritize-episodes: disabled (PRIORIZA_EPS=0)")

    # 10) import progressive: num season pack em andamento, importa cada ep na
    #     biblioteca assim que o file termina de baixar — da pra assistir o
    #     ep 1 sem esperar o pack inteiro. IMPORT_PROGRESSIVO=0 desliga.
    if IMP_ON:
        if HUB_ON:
            print("  progressive-import: path direto disabled (HUB=1 — vira command "
                  "progressive-import em episode.grabbed); script nao installed")
        elif not os.path.exists(IMP_SRC):
            print("  progressive-import: sem hub (HUB=0) e sem "
                  "scripts/sonarr-progressive-import.sh — notification nao instalada")
        else:
            if not os.path.exists(IMP_DST):
                shutil.copy(IMP_SRC, IMP_DST)
                os.chmod(IMP_DST, 0o755)
                print(f"  script sonarr-progressive-import.sh copiado pra {IMP_DST}")
            else:
                print("  script sonarr-progressive-import.sh: ja installed")
            if "Import Progressive (pack)" not in existing_n:
                body = {"name": "Import Progressive (pack)", "implementation": "CustomScript",
                        "configContract": "CustomScriptSettings",
                        "onGrab": True, "onDownload": False, "onImport": False,
                        "onRename": False, "onSeriesAdd": False, "onEpisodeFileDelete": False,
                        "fields": [{"name": "path",
                                    "value": "/config/scripts/sonarr-progressive-import.sh"},
                                   {"name": "arguments", "value": ""}]}
                s, j = post("/notification", body)
                print(f"  notification Import Progressive (pack): "
                      f"{'criada' if s == 201 else f'FALHOU HTTP {s} {j}'}")
            else:
                print("  notification Import Progressive (pack): ja existe")
    else:
        print("  progressive-import: disabled (IMPORT_PROGRESSIVO=0)")

    print("== Sonarr customizado (formats/profiles/notification prontos) ==")


if __name__ == "__main__":
    main()
