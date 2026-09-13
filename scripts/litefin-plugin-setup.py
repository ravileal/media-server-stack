#!/usr/bin/env python3
"""Instala e configura o plugin do Litefin no Jellyfin (cliente de TV Tizen/webOS).

O Litefin NAO fala com o Jellyseerr direto: ele usa o plugin companion
`MoazSalem/litefin-plugin` rodando NO SERVIDOR Jellyfin, que guarda
`SeerrUrl`+`SeerrApiKey` e expoe as rotas `Litefin/Seerr/*` pro app.
Sem o plugin o app mostra "o servidor nao encontra o seerr".

O que faz (idempotente, sem sudo/docker):
  1. Le o manifesto (branch `release`) e escolhe a versao mais nova compativel
     com a versao do Jellyfin instalado (targetAbi);
  2. Se o plugin nao estiver instalado (ou estiver em versao antiga), baixa o
     zip, CONFERE O MD5 contra o manifesto e extrai em
     <jellyfin-data>/plugins/Litefin/ (na imagem linuxserver = config/data/plugins,
     que e onde o Jellyfin realmente le); depois reinicia o Jellyfin pela API;
  3. Grava `SeerrUrl` (default http://litefin-seerr — o bloco do nginx que forca
     Discover so de anime) e `SeerrApiKey` (lida de jellyseerr/config/settings.json)
     na configuracao do plugin;
  4. Confere com GET /Litefin/Seerr/Status.

Envs:
  JELLYFIN_PASSWORD      (obrigatorio; default admin123, igual ao setup.sh)
  JELLYFIN_ADMIN_USER    (default admin)
  JELLYFIN_URL           (default http://127.0.0.1:8096)
  LITEFIN_SEERR_URL      (default http://litefin-seerr — alias de rede do nginx)
  LITEFIN_PLUGIN_VERSION (default: a mais nova compativel do manifesto)
  LITEFIN_PLUGIN_MANIFEST (default: manifesto do repo do plugin)

Idempotente: re-rodar com tudo no lugar nao baixa nada, nao reinicia nada.
"""

import json
import hashlib
import io
import os
import re
import sys
import time
import urllib.error
import urllib.request
import zipfile

JELLYFIN_URL = os.environ.get("JELLYFIN_URL", "http://127.0.0.1:8096").rstrip("/")
ADMIN_USER = os.environ.get("JELLYFIN_ADMIN_USER", "admin")
ADMIN_PASS = os.environ.get("JELLYFIN_PASSWORD", "admin123")
SEERR_URL = os.environ.get("LITEFIN_SEERR_URL", "http://litefin-seerr")
MANIFEST = os.environ.get(
    "LITEFIN_PLUGIN_MANIFEST",
    "https://raw.githubusercontent.com/MoazSalem/litefin-plugin/release/manifest.json",
)
PLUGIN_GUID = "f5c68360ca474648b47c3da5f112aa8f"  # Litefin (sem hifens, como a API usa)
PLUGIN_NAME = "Litefin"

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EMBY = 'MediaBrowser Client="litefin-setup", Device="cli", DeviceId="litefin-setup", Version="1.0"'

_ok = 0
_bad = 0


def ok(msg):
    global _ok
    _ok += 1
    print(f"  PASS: {msg}")


def bad(msg):
    global _bad
    _bad += 1
    print(f"  FAIL: {msg}")


def jf(method, path, body=None, token=None, timeout=60):
    headers = {"Content-Type": "application/json", "X-Emby-Authorization": EMBY}
    if token:
        headers["X-Emby-Authorization"] += f', Token="{token}"'
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(JELLYFIN_URL + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode()
            return resp.status, (json.loads(raw) if raw.strip().startswith(("{", "[")) else raw)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:200]
    except Exception as e:  # noqa: BLE001 — rede: reporta e segue
        return 0, str(e)[:200]


def vtuple(v):
    return tuple(int(x) for x in re.findall(r"\d+", v or "0")[:4]) or (0,)


def main():
    # 1) Jellyfin de pe + versao
    server = None
    for _ in range(40):
        status, info = jf("GET", "/System/Info/Public", timeout=15)
        if status == 200 and isinstance(info, dict):
            server = info.get("Version", "")
            break
        time.sleep(3)
    if not server:
        bad("Jellyfin nao respondeu em /System/Info/Public")
        return 1
    major_minor = ".".join(server.split(".")[:2])
    ok(f"Jellyfin {server} em {JELLYFIN_URL}")

    # 2) manifesto -> versao + url + md5
    try:
        with urllib.request.urlopen(MANIFEST, timeout=40) as resp:
            manifest = json.loads(resp.read().decode())
    except Exception as e:  # noqa: BLE001
        bad(f"nao consegui ler o manifesto do plugin ({e})")
        return 1
    pkg = next((p for p in manifest if p.get("guid") == PLUGIN_GUID or p.get("name") == PLUGIN_NAME), None)
    if not pkg:
        bad("pacote Litefin nao esta no manifesto")
        return 1
    compativeis = [v for v in pkg.get("versions", []) if str(v.get("targetAbi", "")).startswith(major_minor)]
    candidatos = compativeis or pkg.get("versions", [])
    if not candidatos:
        bad("manifesto do plugin sem versoes")
        return 1
    querida = os.environ.get("LITEFIN_PLUGIN_VERSION")
    entry = (
        next((v for v in candidatos if v.get("version") == querida), None)
        if querida
        else max(candidatos, key=lambda v: vtuple(v["version"]))
    )
    if not entry:
        bad(f"versao {querida} nao encontrada (ou incompativel com Jellyfin {major_minor})")
        return 1
    escolhida = entry["version"]
    ok(f"plugin {PLUGIN_NAME} {escolhida} (targetAbi {entry.get('targetAbi')}, compat Jellyfin {major_minor})")

    # 3) login admin
    status, auth = jf("POST", "/Users/AuthenticateByName", {"Username": ADMIN_USER, "Pw": ADMIN_PASS})
    if status != 200 or not isinstance(auth, dict):
        bad(f"login admin no Jellyfin falhou (HTTP {status}) — confira JELLYFIN_PASSWORD")
        return 1
    token = auth["AccessToken"]

    # 4) ja instalado? ATENCAO: /Plugins lista o que esta carregado NA MEMORIA —
    #    se os arquivos sumiram do disco o plugin continua aparecendo ali ate o
    #    proximo boot, entao a checagem TEM de olhar tambem o disco.
    base = os.path.join(ROOT, "jellyfin", "config")
    data_dir = os.path.join(base, "data") if os.path.isdir(os.path.join(base, "data")) else base
    dest = os.path.join(data_dir, "plugins", PLUGIN_NAME)
    dll = os.path.join(dest, "Litefin.Plugin.dll")

    _, installed = jf("GET", "/Plugins", token=token)
    atual = next((p for p in installed if p.get("Id") == PLUGIN_GUID or p.get("Name") == PLUGIN_NAME), None) if isinstance(installed, list) else None
    no_disco = os.path.isfile(dll)
    if atual and no_disco and vtuple(atual.get("Version", "")) >= vtuple(escolhida):
        ok(f"plugin ja instalado (v{atual.get('Version')}, status {atual.get('Status')})")
    else:
        if atual and not no_disco:
            print("  -> /Plugins diz instalado mas os arquivos nao estao em disco: reinstalando")
        elif atual:
            print(f"  -> atualizando v{atual.get('Version')} -> v{escolhida}")
        atual = None
    if not atual:
        # 4a) baixa o zip e confere o md5
        try:
            with urllib.request.urlopen(entry["sourceUrl"], timeout=180) as resp:
                blob = resp.read()
        except Exception as e:  # noqa: BLE001
            bad(f"download do plugin falhou ({e})")
            return 1
        esperado = (entry.get("checksum") or "").lower()
        obtido = hashlib.md5(blob).hexdigest()
        if esperado and obtido != esperado:
            bad(f"md5 do zip nao bate (esperado {esperado}, obtido {obtido}) — nao instalei")
            return 1
        ok(f"zip v{escolhida} baixado e md5 conferido" + ("" if esperado else " (manifesto sem checksum!)"))

        # 4b) extrai em <jellyfin-data>/plugins/Litefin (linuxserver = config/data)
        os.makedirs(dest, exist_ok=True)
        with zipfile.ZipFile(io.BytesIO(blob)) as z:
            membros = [n for n in z.namelist() if n.lower().endswith((".dll", ".json", ".pdb", ".xml"))]
            z.extractall(dest, members=membros)
        ok(f"extraido em {os.path.relpath(dest, ROOT)} ({len(membros)} arquivos)")

        # 4c) restart pela API (o plugin e carregado no boot)
        jf("POST", "/System/Restart", token=token)
        voltou = False
        for _ in range(40):
            time.sleep(3)
            if jf("GET", "/System/Info/Public", timeout=10)[0] == 200:
                voltou = True
                break
        if not voltou:
            bad("Jellyfin nao voltou depois do restart")
            return 1
        status, auth = jf("POST", "/Users/AuthenticateByName", {"Username": ADMIN_USER, "Pw": ADMIN_PASS})
        token = auth["AccessToken"]
        _, installed = jf("GET", "/Plugins", token=token)
        carregado = any((p.get("Name") == PLUGIN_NAME) for p in installed) if isinstance(installed, list) else False
        if carregado:
            ok("plugin carregado pelo Jellyfin apos o restart")
        else:
            bad("plugin nao apareceu em /Plugins depois do restart (caminho de plugins errado?)")
            return 1

    # 5) configura o Seerr (URL interna + api key do Jellyseerr)
    settings_path = os.path.join(ROOT, "jellyseerr", "config", "settings.json")
    api_key = ""
    if os.path.isfile(settings_path):
        try:
            api_key = (json.load(open(settings_path)) or {}).get("main", {}).get("apiKey", "")
        except Exception:  # noqa: BLE001
            api_key = ""
    if not api_key:
        bad(f"api key do Jellyseerr nao encontrada em {os.path.relpath(settings_path, ROOT)}")
        return 1

    status, cfg = jf("GET", f"/Plugins/{PLUGIN_GUID}/Configuration", token=token)
    if status != 200 or not isinstance(cfg, dict):
        bad(f"nao consegui ler a config do plugin (HTTP {status})")
        return 1
    if cfg.get("SeerrUrl") == SEERR_URL and cfg.get("SeerrApiKey") == api_key:
        ok(f"Seerr ja configurado no plugin ({SEERR_URL})")
    else:
        cfg["SeerrUrl"] = SEERR_URL
        cfg["SeerrApiKey"] = api_key
        cfg.setdefault("Backups", [])
        status, resp = jf("POST", f"/Plugins/{PLUGIN_GUID}/Configuration", cfg, token=token)
        if status in (200, 204):
            ok(f"Seerr configurado no plugin ({SEERR_URL})")
        else:
            bad(f"gravar config do plugin falhou (HTTP {status} {resp})")
            return 1

    # 6) status final (prova que o SERVIDOR alcanca o seerr)
    status, st = jf("GET", "/Litefin/Seerr/Status", token=token)
    if status == 200 and isinstance(st, dict) and st.get("available"):
        ok("plugin alcanca o Seerr (available: true)")
    else:
        bad(f"plugin configurado mas nao alcancou o Seerr ({st}) — URL {SEERR_URL} precisa resolver de DENTRO do container do Jellyfin")
    return 0


if __name__ == "__main__":
    try:
        rc = main()
    except KeyboardInterrupt:
        rc = 1
    print(f"== Litefin plugin: {_ok} passaram, {_bad} falharam")
    if _bad:
        print("Obs: o app mostra 'o servidor nao encontra o seerr' enquanto o plugin nao estiver instalado+configurado.")
    sys.exit(1 if _bad else rc)
