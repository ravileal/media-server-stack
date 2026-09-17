#!/usr/bin/env python3
"""sonarr-customize.py — configura o Sonarr inteiro (idempotente).

Garante o download client Transmission + indexer Nyaa (cria se faltar, testa
na criação), custom formats, os 4 perfis (CR padrão/DSNP/AMZ/Genérico) com
os scores da matriz em sonarr/profiles.json, remove perfis padrão não usados,
cria a notification CustomScript (onSeriesAdd) e instala o script de licença BR.
Com BUS=1 instala a notification `Bus: todos os eventos` (CustomScript, todos os
eventos) que aponta pro sonarr-bus-notify.sh — ele publica um tópico por evento
no hub — e DESLIGA o caminho direto: remove a notification `PT-BR Subs → Tradução`
(quem entrega a tradução passa a ser o hub, com o ptbr-subs assinante de
`midia.importada`; a topologia mora em scripts/rotas.json e o hub aplica no boot), as três
notifications diretas que viram comando do hub (`Licença BR → Perfil`,
`Prioriza Episodios (fila)`, `Import Progressivo (pack)`) e a `Jellyfin Refresh`
(que vira o comando jellyfin-refresh), sem instalar os scripts correspondentes no
container do Sonarr (a ação não pode rodar duas vezes). Também limpa os scripts
mortos do container (sonarr-licenca-br.sh, sonarr-prioriza-eps.sh,
sonarr-import-progressivo.sh, ptbr-subs-notify.sh) e o log bus-notify.log.
Com BUS=0 as três continuam no caminho direto.
Sem o hub (BUS=0) o ptbr-subs ainda usa o caminho direto: com PTBR_SUBS=1 instala
o notify do ptbr-subs (onDownload/onUpgrade), que pede a tradução EN->PT-BR da
legenda embutida no evento de import.
Instala também o sonarr-prioriza-eps.sh (onGrab), que reordena a fila do
Transmission por episódio — os primeiros eps de uma série nova baixam primeiro
(PRIORIZA_EPS=0 desliga).
E o sonarr-import-progressivo.sh (onGrab), que importa os eps de um season pack
conforme cada arquivo termina, pra assistir o ep 1 sem esperar o pack inteiro
(IMPORT_PROGRESSIVO=0 desliga).

Uso (repo root):  python3 scripts/sonarr-customize.py
Env: SONARR_BASE (default http://127.0.0.1:32560) — via nginx com Host header;
     aponte direto pro container (ex: http://localhost:8989) em testes.
"""
import json
import os
import re
import shutil
import sys
import time
import urllib.request
import uuid
from typing import Any
from urllib.error import HTTPError

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASE = os.environ.get("SONARR_BASE", "http://127.0.0.1:32560").rstrip("/")
API = BASE + "/api/v3"
CONFIG_XML = os.path.join(ROOT, "sonarr", "config", "config.xml")
TARGETS = {"CR padrão", "DSNP", "AMZ", "Genérico"}
SCRIPT_SRC = os.path.join(ROOT, "scripts", "sonarr-licenca-br.sh")
SCRIPT_DST = os.path.join(ROOT, "sonarr", "config", "scripts", "sonarr-licenca-br.sh")
PTBR_SRC = os.path.join(ROOT, "scripts", "ptbr-subs-notify.sh")
PTBR_DST = os.path.join(ROOT, "sonarr", "config", "scripts", "ptbr-subs-notify.sh")
PTBR_ON = os.environ.get("PTBR_SUBS", "0") == "1"
PRIORIZA_SRC = os.path.join(ROOT, "scripts", "sonarr-prioriza-eps.sh")
PRIORIZA_DST = os.path.join(ROOT, "sonarr", "config", "scripts", "sonarr-prioriza-eps.sh")
PRIORIZA_ON = os.environ.get("PRIORIZA_EPS", "1") not in ("0", "false", "no")
IMP_SRC = os.path.join(ROOT, "scripts", "sonarr-import-progressivo.sh")
IMP_DST = os.path.join(ROOT, "sonarr", "config", "scripts", "sonarr-import-progressivo.sh")
IMP_ON = os.environ.get("IMPORT_PROGRESSIVO", "1") not in ("0", "false", "no")
# O hook `sonarr-bus-notify.sh` foi APOSENTADO: o Sonarr manda o payload dele por uma
# notification Webhook nativa direto pro `POST /ingest` do hub, que roteia por
# `eventType` pela tabela de rotas (scripts/rotas.json). Nenhum script mora no container.
BUS_ON = os.environ.get("BUS", "0") == "1"
SCRIPTS_DST = os.path.join(ROOT, "sonarr", "config", "scripts")
# Scripts/logs que o hub aposenta quando BUS=1: sem eles nenhum hook antigo
# pode rodar a acao de novo por fora do bus.
MORTOS = ("sonarr-licenca-br.sh", "sonarr-prioriza-eps.sh",
          "sonarr-import-progressivo.sh", "ptbr-subs-notify.sh",
          "bus-notify.log")
_key: str = ""


def api(method: str, path: str, body: Any = None) -> tuple[int, Any]:
    """Retorna (status, json|None). Levanta erro se a API nao responder."""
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
          "fields": [{"name": "host", "value": "transmission"},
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
    """400 com excecao de conexao = servico ainda subindo (ex: transmission atras do warp)."""
    if s != 400:
        return False
    t = str(j).lower()
    return any(k in t for k in ("connection refused", "timed out", "timeout",
                                "unable to connect", "no connection could be made"))


def _msg(j: Any) -> str:
    """Extrai errorMessage do body de erro do Sonarr p/ print limpo."""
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
    """POST com retry (~2min) p/ servicos que sobem devagar (warp/transmission)."""
    for i in range(12):
        s, j = post(path, body)
        if s in (200, 201) or not _conn_error(s, j):
            return s, j
        print(f"    {label}: servico ainda subindo ({_msg(j)}) — "
              f"tentativa {i + 1}/12")
        time.sleep(10)
    return s, j


def _ensure(kind: str, plural: str, name: str, payload: dict,
             flags: tuple[str, ...] = ()) -> None:
    """Cria se nao existir (por nome); repara flags desabilitadas de instalacoes
    antigas (payload pre-enableRss); 'should be unique' no POST = ja existe."""
    items = get(f"/{plural}")
    item = next((c for c in items if c.get("name") == name), None)
    if item:
        if flags and any(not item.get(f) for f in flags):
            body = dict(item)
            for f in flags:
                body[f] = True
            s, j = api("PUT", f"/{plural}/{item['id']}", body)
            print(f"  {kind} {name}: corrigido ({', '.join(flags)} ligados) HTTP {s}")
        else:
            print(f"  {kind} {name}: ja existe")
        return
    s, j = _post_retry(f"/{plural}", payload, f"criando {kind} {name}")
    if s == 201:
        print(f"  {kind} {name}: criado (id={j['id'] if isinstance(j, dict) else '?'})")
        # /test valida unicidade de nome — usa nome temporario unico p/ testar
        # a CONEXAO de verdade (o nome recem-criado ocuparia o proprio teste)
        probe = dict(payload)
        probe["name"] = f"{name}-test-{uuid.uuid4().hex[:6]}"
        s2, j2 = _post_retry(f"/{plural}/test", probe, f"testando {kind} {name}")
        if s2 == 200 and (not isinstance(j2, dict) or j2.get("isValid", True)):
            print(f"  {kind} {name}: teste de conexao OK")
        else:
            print(f"  {kind} {name}: teste FALHOU (HTTP {s2}) {_msg(j2)}")
    elif s == 400 and "should be unique" in str(j).lower():
        print(f"  {kind} {name}: ja existe (criado em run anterior)")
    else:
        print(f"  {kind} {name}: FALHOU HTTP {s} {_msg(j)}")
        if _conn_error(s, j):
            print("    o servico nao respondeu em ~2min — confira 'docker compose ps'")
            print("    (o transmission espera o warp ficar healthy; warp registra na Cloudflare)")


EVENTOS_CUSTOM = ("onGrab", "onDownload", "onImport", "onUpgrade", "onRename",
                  "onSeriesAdd", "onSeriesDelete", "onEpisodeFileDelete")


def _ensure_custom_script(nome: str, caminho: str,
                          eventos: tuple[str, ...]) -> None:
    """Cria/atualiza uma notification CustomScript com os eventos pedidos.

    Idempotente (por nome): cria se faltar e repara flags/path divergentes —
    instalacoes antigas (ex.: so onDownload/onUpgrade) precisam do PUT pra
    passar a publicar todos os eventos.
    """
    quer = {e: e in eventos for e in EVENTOS_CUSTOM}
    quer["path"] = caminho
    item = next((n for n in get("/notification") if n.get("name") == nome), None)
    if item is None:
        body = {"name": nome, "implementation": "CustomScript",
                "configContract": "CustomScriptSettings", **quer,
                "fields": [{"name": "path", "value": caminho},
                           {"name": "arguments", "value": ""}]}
        s, j = post("/notification", body)
        print(f"  notification {nome}: "
              f"{'criada' if s == 201 else f'FALHOU HTTP {s} {_msg(j)}'}")
        return
    atual = {e: bool(item.get(e)) for e in EVENTOS_CUSTOM}
    atual["path"] = next((f.get("value") for f in (item.get("fields") or [])
                          if f.get("name") == "path"), None)
    if atual != quer:
        body = dict(item)
        body.update({e: e in eventos for e in EVENTOS_CUSTOM})
        for f in body.get("fields", []):
            if f.get("name") == "path":
                f["value"] = caminho
        s, j = api("PUT", f"/notification/{item['id']}", body)
        print(f"  notification {nome}: atualizada (HTTP {s})"
              + ("" if s in (200, 202) else f" {_msg(j)}"))
    else:
        print(f"  notification {nome}: ja existe")


def _ensure_webhook(nome: str, url: str, eventos: tuple[str, ...]) -> None:
    """Cria/atualiza uma notification Webhook NATIVA (configContract WebhookSettings).

    Substitui o CustomScript do hub: o Sonarr passa a mandar o payload dele direto pro
    `POST /ingest`, que roteia por `eventType`. Se existir uma notification com o mesmo
    nome mas de outro tipo (CustomScript, do modelo antigo), ela sai antes: o PUT nao
    troca a `implementation`.
    """
    item = next((n for n in get("/notification") if n.get("name") == nome), None)
    if item is not None and item.get("implementation") != "Webhook":
        api("DELETE", f"/notification/{item['id']}")
        print(f"  notification {nome}: {item.get('implementation')} antiga removida "
              "(vira Webhook nativa)")
        item = None
    quer = {e: e in eventos for e in EVENTOS_CUSTOM}
    if item is None:
        body = {"name": nome, "implementation": "Webhook",
                "configContract": "WebhookSettings", **quer,
                "fields": [{"name": "url", "value": url},
                           {"name": "method", "value": 1}]}
        s, j = post("/notification", body)
        print(f"  notification {nome} (Webhook): "
              f"{'criada' if s == 201 else f'FALHOU HTTP {s} {_msg(j)}'}")
        return
    atual: dict[str, Any] = {e: bool(item.get(e)) for e in EVENTOS_CUSTOM}
    atual["url"] = next((f.get("value") for f in (item.get("fields") or [])
                         if f.get("name") == "url"), None)
    if atual != quer:
        body = dict(item)
        body.update({e: e in eventos for e in EVENTOS_CUSTOM})
        for f in body.get("fields", []):
            if f.get("name") == "url":
                f["value"] = url
        s, j = api("PUT", f"/notification/{item['id']}", body)
        print(f"  notification {nome} (Webhook): atualizada (HTTP {s})"
              + ("" if s in (200, 202) else f" {_msg(j)}"))
    else:
        print(f"  notification {nome} (Webhook): ja existe")


def _remove_notification(nome: str, motivo: str = "") -> None:
    """Remove uma notification direta pelo nome (idempotente).

    Usada quando o hub assume a entrega (BUS=1): o caminho direto precisa sair
    pra acao nao rodar duas vezes. Loga o que removeu.
    """
    for n in get("/notification"):
        if n.get("name") == nome:
            s, _ = api("DELETE", f"/notification/{n['id']}")
            extra = f" — {motivo}" if motivo else ""
            print(f"  notification direta '{nome}': "
                  + (f"removida{extra}" if s == 200 else f"HTTP {s}"))
            return
    print(f"  notification direta '{nome}': ja ausente")


def _remove_file(nome: str, motivo: str = "") -> None:
    """Remove um script/log do container do Sonarr (idempotente).

    Usada quando o hub assume a entrega (BUS=1): o script do caminho direto
    nao pode sobrar no container, senao um hook antigo (ou um manual) chama a
    acao de novo. Loga o que removeu.
    """
    caminho = os.path.join(SCRIPTS_DST, nome)
    if os.path.exists(caminho):
        try:
            os.remove(caminho)
            extra = f" — {motivo}" if motivo else ""
            print(f"  script morto '{nome}': removido{extra}")
        except OSError as exc:
            print(f"  script morto '{nome}': FALHOU ({exc})")
    else:
        print(f"  script morto '{nome}': ja ausente")


def ensure_download_client() -> None:
    _ensure("Download client", "downloadclient", "Transmission", CLIENT)


def ensure_indexer() -> None:
    _ensure("Indexer", "indexer", "Nyaa", INDEXER,
            flags=("enableRss", "enableAutomaticSearch", "enableInteractiveSearch"))


def ensure_ui_auth_off() -> None:
    """Acesso LAN sem login: forms + disabledForLocalAddresses (o Sonarr fresco
    bloqueia o 1o acesso com 'configure authentication'; method=none NAO resolve —
    o Sonarr normaliza required=enabled e mostra o gate). Quem vem de fora da
    LAN ainda e recebido pelo login forms (credencial de reserva gerada aqui).
    API (ApiKey) segue intacta. Enums numericos no PUT; GET devolve strings."""
    s, h = api("GET", "/config/host")
    ok = (h.get("authenticationMethod") == "forms"
          and h.get("authenticationRequired") == "disabledForLocalAddresses")
    if ok and h.get("username"):
        print("  Auth da UI: LAN sem login (forms + disabledForLocalAddresses)")
        return
    if not h.get("username"):
        h["username"] = "admin"
    if not h.get("password"):
        reserve = uuid.uuid4().hex[:10]
        h["password"] = h["passwordConfirmation"] = reserve
    h["authenticationMethod"] = 2   # forms
    h["authenticationRequired"] = 1  # disabledForLocalAddresses
    s, j = api("PUT", "/config/host", h)
    nova = f" (reserva: admin / {reserve})" if "reserve" in locals() else ""
    print(f"  Auth da UI: LAN sem login aplicado{nova}" if s in (200, 202)
          else f"  Auth da UI: FALHOU HTTP {s} {j}")


def ensure_root_folder(path: str = "/animes") -> None:
    """Registra a root folder de midia (sem ela o Add Series da UI falha com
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

    # 0) versao do Sonarr (aviso do bug v4 #8770 — re-grab de hash ja importado)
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

    # 2) custom formats (cria faltantes; REPARA regex se o template mudou —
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

    # 3) perfis: clone VERBATIM do template (items com ids — o cutoff referencia
    #    ids internos; remover quebra o POST com NullReference) + formatItems novos
    all_profiles = get("/qualityprofile")
    names = {p["name"] for p in all_profiles}
    template = next((p for p in all_profiles if p["name"] not in TARGETS), all_profiles[0])
    for prof in profiles:
        if prof["name"] in names:
            print(f"  perfil {prof['name']}: ja existe")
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
        # CFs fora dela (ex: Judas num perfil que nao pontua o grupo)
        body["formatItems"] = [{"format": existing[f], "score": prof["scores"].get(f, 0)}
                               for f in existing]
        s, j = post("/qualityprofile", body)
        if s == 201:
            names.add(prof["name"])
            print(f"  perfil {prof['name']}: criado (id={j['id']})")
        else:
            print(f"  perfil {prof['name']}: FALHOU HTTP {s} {j}")

    # 3b) repara instalacoes antigas: sync de scores + upgradeAllowed/cutoff.
    #     Scores: merge da matriz do profiles.json (so soma/altera os CFs da
    #     matriz, preserva qualquer CF extra que o user tenha adicionado na
    #     UI); upgradeAllowed/cutoff: perfis criados antes do fix nascem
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
        # comparacao por MAPA nome->score; PUT so soma/altera (nunca remove
        # item — API 400 se o PUT omitir um CF que o perfil ja tem)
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
            print(f"  perfil {prof['name']}: scores/cutoff sincronizados (HTTP {s})")
        else:
            print(f"  perfil {prof['name']}: scores ok")

    # 4) release profile MultiSub — SYNC: cria se faltar, repara se existir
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

    # 5) remove perfis padrao nao usados — SO depois de todos os alvos existirem
    fresh = get("/qualityprofile")
    have = {p["name"] for p in fresh}
    if TARGETS <= have:
        used = {s["qualityProfileId"] for s in get("/series")}
        keep = {p["id"] for p in fresh if p["name"] in TARGETS}
        for p in fresh:
            if p["id"] not in keep and p["id"] not in used:
                s, _ = api("DELETE", f"/qualityprofile/{p['id']}")
                print(f"  perfil {p['name']} (padrao, sem uso): {'removido' if s == 200 else f'HTTP {s}'}")
    else:
        print(f"  perfis alvo incompletos ({len(have & TARGETS)}/4) — nada removido")

    # 6) as TRES acoes que o hub passa a entregar por comando (licenca-br em
    #    midia.adicionada, prioriza-eps em episodio.prioridade, import-progressivo
    #    em midia.importada — topologia em scripts/rotas.json, aplicada pelo hub) tem caminho
    #    direto no Sonarr. Com BUS=1 as notifications diretas saem e os scripts
    #    nao sao instalados no container (senao a acao roda duas vezes). Com BUS=0
    #    o comportamento de hoje e mantido.
    existing_n = {n["name"] for n in get("/notification")}
    if BUS_ON:
        _remove_notification("Licença BR → Perfil",
                             "quem entrega e o hub via midia.adicionada (comando licenca-br)")
        _remove_notification("Prioriza Episodios (fila)",
                             "quem entrega e o hub via episodio.prioridade (comando prioriza-eps)")
        _remove_notification("Import Progressivo (pack)",
                             "quem entrega e o hub via midia.importada (comando import-progressivo)")
        print("  scripts de licenca/prioriza-eps/import-progressivo: nao instalados "
              "(BUS=1 — viram comandos do hub)")
    else:
        # 6a) script de licenca PRIMEIRO (a notification valida o path no container)
        os.makedirs(os.path.dirname(SCRIPT_DST), exist_ok=True)
        if not os.path.exists(SCRIPT_DST):
            shutil.copy(SCRIPT_SRC, SCRIPT_DST)
            os.chmod(SCRIPT_DST, 0o755)
            print(f"  script copiado pra {SCRIPT_DST}")
        else:
            print("  script de licenca: ja instalado")

        # 6b) notification CustomScript (onSeriesAdd)
        if "Licença BR → Perfil" not in existing_n:
            body = {"name": "Licença BR → Perfil", "implementation": "CustomScript",
                    "configContract": "CustomScriptSettings",
                    "onGrab": False, "onDownload": False, "onImport": False,
                    "onRename": False, "onSeriesAdd": True, "onEpisodeFileDelete": False,
                    "fields": [{"name": "path", "value": "/config/scripts/sonarr-licenca-br.sh"},
                               {"name": "arguments", "value": ""}]}
            s, j = post("/notification", body)
            print(f"  notification Licença BR → Perfil: {'criada' if s == 201 else f'FALHOU HTTP {s} {j}'}")
        else:
            print("  notification Licença BR → Perfil: ja existe")

    # 8) ptbr-subs: com o hub ligado (BUS=1) a entrega passa a ser por
    #    assinatura do topico midia.importada (scripts/bus-provisionar.py) e o
    #    caminho DIRETO e desligado — a notification 'PT-BR Subs → Tradução'
    #    (ptbr-subs-notify.sh) e removida (idempotente). Sem o hub (BUS=0) ele e
    #    o unico caminho, entao continua sendo criado quando PTBR_SUBS=1.
    if BUS_ON:
        for n in get("/notification"):
            if n.get("name") == "PT-BR Subs → Tradução":
                s2, _ = api("DELETE", f"/notification/{n['id']}")
                print("  notification direta 'PT-BR Subs → Tradução': "
                      + ("removida (agora quem entrega e o hub via midia.importada)"
                         if s2 == 200 else f"HTTP {s2}"))
                break
        else:
            print("  notification direta 'PT-BR Subs → Tradução': ja ausente")
    elif PTBR_ON:
        if not os.path.exists(PTBR_DST):
            shutil.copy(PTBR_SRC, PTBR_DST)
            os.chmod(PTBR_DST, 0o755)
            print(f"  script ptbr-subs-notify.sh copiado pra {PTBR_DST}")
        else:
            print("  script ptbr-subs-notify.sh: ja instalado")
        if "PT-BR Subs → Tradução" not in existing_n:
            body = {"name": "PT-BR Subs → Tradução", "implementation": "CustomScript",
                    "configContract": "CustomScriptSettings",
                    "onGrab": False, "onDownload": True, "onImport": False,
                    "onUpgrade": True, "onRename": False, "onSeriesAdd": False,
                    "onEpisodeFileDelete": False,
                    "fields": [{"name": "path", "value": "/config/scripts/ptbr-subs-notify.sh"},
                               {"name": "arguments", "value": ""}]}
            s, j = post("/notification", body)
            print(f"  notification PT-BR Subs → Tradução: {'criada' if s == 201 else f'FALHOU HTTP {s} {j}'}")
        else:
            print("  notification PT-BR Subs → Tradução: ja existe")
    else:
        print("  ptbr-subs: notify nao instalado (rode com PTBR_SUBS=1 pra ativar)")

    # 8b) bus de eventos (BUS=1): UMA notification com TODOS os eventos aponta pro
    #     sonarr-bus-notify.sh, que publica um topico por evento no hub
    #     (midia.importada, midia.adicionada, episodio.prioridade, serie.removida,
    #     arquivo.removido, arquivo.renomeado). Os consumidores passam a assinar o
    #     topico em vez de cada um ser chamado direto pelo hook.
    #     Topologia (topicos + assinantes): scripts/bus-provisionar.py.
    #
    #     Limpa tambem a notification legada "PT-BR Subtitles" (nome antigo do
    #     caminho direto) e a "Bus: midia.importada" (nome antigo, so
    #     onDownload/onUpgrade): a idempotencia e POR NOME, entao elas sobrevivem a
    #     atualizacao e fariam o evento publicar em dobro.
    s, notifs = api("GET", "/notification")
    for n in notifs if isinstance(notifs, list) else []:
        if n.get("name") == "PT-BR Subtitles":
            s2, _ = api("DELETE", f"/notification/{n['id']}")
            print(f"  notification legada 'PT-BR Subtitles': "
                  f"{'removida' if s2 == 200 else f'HTTP {s2}'}")

    if BUS_ON:
        for n in notifs if isinstance(notifs, list) else []:
            if n.get("name") == "Bus: midia.importada":
                s2, _ = api("DELETE", f"/notification/{n['id']}")
                print(f"  notification legada 'Bus: midia.importada': "
                      f"{'removida' if s2 == 200 else f'HTTP {s2}'}")
        _ensure_webhook("Bus: todos os eventos", "http://bus:8095/ingest",
                        EVENTOS_CUSTOM)
        _remove_file("sonarr-bus-notify.sh",
                     "substituido pela Webhook nativa -> POST /ingest no hub")
    else:
        print("  bus: notify nao instalado (rode com BUS=1 pra ativar)")

    # 8c) BUS=1: o jellyfin-refresh vira comando do hub (midia.importada,
    #     serie.removida e arquivo.removido). A notification direta
    #     'Jellyfin Refresh' sai e os scripts/logs que so existiam no caminho
    #     direto sao removidos do container — senao um hook antigo os chama de
    #     novo e a acao roda duas vezes. Com BUS=0 nada e tocado.
    if BUS_ON:
        _remove_notification("Jellyfin Refresh",
                             "quem entrega e o hub (comando jellyfin-refresh)")
        for morto in MORTOS:
            _remove_file(morto, "caminho direto substituido pelo hub")

    # 9) prioriza os primeiros episodios na fila do download client (default ON):
    #    no Grab, o script reordena a fila do Transmission por SxxExx e da
    #    prioridade alta de banda aos primeiros. PRIORIZA_EPS=0 desliga.
    if PRIORIZA_ON:
        if BUS_ON:
            print("  prioriza-eps: caminho direto desligado (BUS=1 — vira comando "
                  "prioriza-eps em episodio.prioridade); script nao instalado")
        else:
            if not os.path.exists(PRIORIZA_DST):
                shutil.copy(PRIORIZA_SRC, PRIORIZA_DST)
                os.chmod(PRIORIZA_DST, 0o755)
                print(f"  script sonarr-prioriza-eps.sh copiado pra {PRIORIZA_DST}")
            else:
                print("  script sonarr-prioriza-eps.sh: ja instalado")
            if "Prioriza Episodios (fila)" not in existing_n:
                body = {"name": "Prioriza Episodios (fila)", "implementation": "CustomScript",
                        "configContract": "CustomScriptSettings",
                        "onGrab": True, "onDownload": False, "onImport": False,
                        "onRename": False, "onSeriesAdd": False, "onEpisodeFileDelete": False,
                        "fields": [{"name": "path",
                                    "value": "/config/scripts/sonarr-prioriza-eps.sh"},
                                   {"name": "arguments", "value": ""}]}
                s, j = post("/notification", body)
                print(f"  notification Prioriza Episodios (fila): "
                      f"{'criada' if s == 201 else f'FALHOU HTTP {s} {j}'}")
            else:
                print("  notification Prioriza Episodios (fila): ja existe")
    else:
        print("  prioriza-eps: desligado (PRIORIZA_EPS=0)")

    # 10) import progressivo: num season pack em andamento, importa cada ep na
    #     biblioteca assim que o arquivo termina de baixar — da pra assistir o
    #     ep 1 sem esperar o pack inteiro. IMPORT_PROGRESSIVO=0 desliga.
    if IMP_ON:
        if BUS_ON:
            print("  import-progressivo: caminho direto desligado (BUS=1 — vira comando "
                  "import-progressivo em midia.importada); script nao instalado")
        else:
            if not os.path.exists(IMP_DST):
                shutil.copy(IMP_SRC, IMP_DST)
                os.chmod(IMP_DST, 0o755)
                print(f"  script sonarr-import-progressivo.sh copiado pra {IMP_DST}")
            else:
                print("  script sonarr-import-progressivo.sh: ja instalado")
            if "Import Progressivo (pack)" not in existing_n:
                body = {"name": "Import Progressivo (pack)", "implementation": "CustomScript",
                        "configContract": "CustomScriptSettings",
                        "onGrab": True, "onDownload": False, "onImport": False,
                        "onRename": False, "onSeriesAdd": False, "onEpisodeFileDelete": False,
                        "fields": [{"name": "path",
                                    "value": "/config/scripts/sonarr-import-progressivo.sh"},
                                   {"name": "arguments", "value": ""}]}
                s, j = post("/notification", body)
                print(f"  notification Import Progressivo (pack): "
                      f"{'criada' if s == 201 else f'FALHOU HTTP {s} {j}'}")
            else:
                print("  notification Import Progressivo (pack): ja existe")
    else:
        print("  import-progressivo: desligado (IMPORT_PROGRESSIVO=0)")

    print("== Sonarr customizado (formats/perfis/notification prontos) ==")


if __name__ == "__main__":
    main()
