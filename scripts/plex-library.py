#!/usr/bin/env python3
"""plex-library.py — cria/reaproveita a biblioteca do Plex apontando PLEX_ROOT.

A API HTTP do Plex 1.43 recusa create secao (HTTP 400), entao a secao e
inserida direto no SQLite do Plex com o container PARADO (receita validada em
producao), o container volta e um scan e disparado.

Idempotente: se ja existir QUALQUER secao (section_type=2), ela e reaproveitada:
o nome e' ajustado para PLEX_SECTION e o root_path vazio passa a apontar
PLEX_ROOT. Nunca cria uma segunda secao.

Seguro: qualquer error -> container volta a subir + message de fallback.

Env: PLEX_CONFIG_DIR (default <repo>/config), PLEX_CONTAINER (default 'plex'),
     PLEX_PORT (default 32400), PLEX_SECTION (default 'Animes'),
     PLEX_ROOT (default '/animes', path DENTRO do container), PLEX_LAN_IP.
Uso: python3 scripts/plex-library.py
"""
import os
import re
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONFIG = os.environ.get("PLEX_CONFIG_DIR") or os.path.join(ROOT, "config")
PMS = os.path.join(CONFIG, "Library", "Application Support",
                   "Plex Media Server")
PLEX_DB = os.path.join(PMS, "Plug-in Support", "Databases",
                       "com.plexapp.plugins.library.db")
PREFS = os.path.join(PMS, "Preferences.xml")
CONTAINER = os.environ.get("PLEX_CONTAINER", "plex")
PORT = int(os.environ.get("PLEX_PORT") or "32400")
SECTION = os.environ.get("PLEX_SECTION") or "Animes"
ROOT_PATH = os.environ.get("PLEX_ROOT") or "/animes"


def docker(*args: str) -> None:
    subprocess.run(["docker", *args], check=True, capture_output=True)


def http_get(url: str, timeout: int = 10) -> tuple[int | None, bytes]:
    """GET sem excecao: devolve (status, body). HTTPError -> (code, b'')."""
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, b""
    except Exception:  # noqa: BLE001 — network caiu etc: status None
        return None, b""


def read_token() -> str | None:
    """PlexOnlineToken atual do Preferences.xml (None se missing/empty)."""
    if not os.path.exists(PREFS):
        return None
    m = re.search(r'PlexOnlineToken="([^"]+)"', open(PREFS).read())
    return m.group(1) if m else None


def wait_api(timeout: int = 120) -> bool:
    """Espera /identity responder 200 (ate `timeout` segundos)."""
    for _ in range(max(1, timeout // 2)):
        st, _ = http_get(f"http://localhost:{PORT}/identity", timeout=3)
        if st == 200:
            return True
        time.sleep(2)
    return False


def refresh_section(sid: int, tok: str) -> None:
    """Scan best-effort da secao (retry 3x) — nunca levanta excecao."""
    st = None
    for _ in range(3):
        st, _ = http_get(
            f"http://localhost:{PORT}/library/sections/{sid}/refresh"
            f"?X-Plex-Token={tok}", timeout=15)
        if st == 200:
            print("Scan disparado (HTTP 200).")
            return
        time.sleep(5)
    print(f"AVISO: scan falhou (HTTP {st}) — rode pela UI do Plex ou:")
    print(f"  GET http://localhost:{PORT}/library/sections/{sid}/refresh")


def colmap(ts: int) -> dict:
    """Valores por column da library_sections (filtrar pelo schema real)."""
    return {
        "library_id": None, "name": SECTION, "name_sort": SECTION,
        "section_type": 2, "language": "pt-BR",
        "agent": "tv.plex.agents.series", "scanner": "Plex TV Series",
        "user_thumb_url": None, "user_art_url": None,
        "user_theme_music_url": None, "public": 1,
        "created_at": ts, "updated_at": ts, "scanned_at": ts,
        "display_secondary_level": 0, "user_fields": None,
        "query_xml": "", "query_type": "NONE", "uuid": str(uuid.uuid4()),
        "changed_at": ts, "content_changed_at": ts,
        "metadata_agent_provider_group_id": None,
    }


def insert_location(cur: sqlite3.Cursor, sid: int, ts: int) -> None:
    """Cria a section_locations da secao (se o schema tiver a coluna)."""
    lcols = [r[1] for r in cur.execute("PRAGMA table_info(section_locations)")]
    if "library_section_id" in lcols:
        cur.execute(
            "INSERT INTO section_locations (library_section_id, root_path,"
            " available, scanned_at, created_at, updated_at)"
            " VALUES (?, ?, 1, ?, ?, ?)",
            (sid, ROOT_PATH, ts, ts, ts))


def main() -> int:
    if not os.path.exists(PLEX_DB):
        print(f"Plex ainda nao subiu (sem {PLEX_DB}).")
        print("Rode de new quando o plex estiver no ar: python3 scripts/plex-library.py")
        return 1

    # 0) idempotente: qual e' a secao existente? (a PRIMEIRA secao de TV)
    con = sqlite3.connect(f"file:{PLEX_DB}?mode=ro", uri=True)
    row = con.execute(
        "SELECT id, name FROM library_sections WHERE section_type=2"
        " ORDER BY id LIMIT 1").fetchone()
    loc = None
    if row:
        loc = con.execute(
            "SELECT root_path FROM section_locations"
            " WHERE library_section_id=? ORDER BY id LIMIT 1",
            (row[0],)).fetchone()
    con.close()

    # Nome certo E root_path preenchido: nada a escrever, so' tenta o scan.
    if row and row[1] == SECTION and loc and loc[0]:
        sid = row[0]
        print(f"Biblioteca '{SECTION}' ja existe (id={sid}) — nada a create.")
        tok = read_token()
        if tok:
            refresh_section(sid, tok)
        else:
            print("Sem PlexOnlineToken (server nao claimado) — scan quando logar.")
        return 0

    # 1) para o plex (db precisa estar consistente p/ escrita)
    try:
        docker("stop", CONTAINER)
    except subprocess.CalledProcessError as e:
        print(f"ERRO: docker stop {CONTAINER} falhou: {e.stderr.decode()[:200]}")
        return 1

    try:
        ts = int(time.time())
        con = sqlite3.connect(PLEX_DB)
        cur = con.cursor()
        if row:
            # Reaproveita a secao existente: renomeia e/ou corrige o root_path.
            sid = row[0]
            if row[1] != SECTION:
                cur.execute(
                    "UPDATE library_sections SET name=?, name_sort=? WHERE id=?",
                    (SECTION, SECTION, sid))
                print(f"Biblioteca existente renomeada: '{row[1]}' -> '{SECTION}'")
            if not (loc and loc[0]):
                if loc:
                    cur.execute(
                        "UPDATE section_locations SET root_path=?"
                        " WHERE library_section_id=?", (ROOT_PATH, sid))
                else:
                    insert_location(cur, sid, ts)
                print(f"Biblioteca existente apontada para {ROOT_PATH}.")
        else:
            cols = [r[1] for r in cur.execute("PRAGMA table_info(library_sections)")]
            vals = {c: v for c, v in colmap(ts).items() if c in cols}
            q = (f"INSERT INTO library_sections ({','.join(vals)}) VALUES "
                 f"({','.join('?' * len(vals))})")
            cur.execute(q, list(vals.values()))
            sid = cur.lastrowid
            assert sid is not None  # insert executado acima
            insert_location(cur, sid, ts)
            print(f"Secao '{SECTION}' (TV Shows, {ROOT_PATH}) inserida (id={sid}).")
        con.commit()
        con.close()
    except Exception as e:  # noqa: BLE001 — fallback manual sempre
        print(f"ERRO ao inserir no SQLite: {e}")
        docker("start", CONTAINER)
        print("Container religado. Crie a biblioteca manualmente na UI do Plex.")
        return 1

    # 2) volta o plex e espera a API
    docker("start", CONTAINER)
    if not wait_api(120):
        print("Plex religado mas API nao respondeu em 2min.")
        print(f"  Scan manual: GET http://localhost:{PORT}/library/sections/{sid}/refresh")
        return 1

    # 3) token do claim — no primeiro boot (PLEX_CLAIM) ele e gravado depois
    tok = None
    for _ in range(60):  # ate ~2min
        tok = read_token()
        if tok:
            break
        time.sleep(2)
    if not tok:
        print("Sem PlexOnlineToken (claim em andamento?). A biblioteca foi criada;")
        print(f"  scan manual: GET http://localhost:{PORT}/library/sections/{sid}/refresh")
        return 0

    # 4) espera a secao aparecer na API — valida o token e o fim do boot
    #    (refresh cedo demais apos restart/claim pode devolver 403)
    seen = False
    bad = 0
    st = None
    for _ in range(30):  # ate ~60s
        st, body = http_get(
            f"http://localhost:{PORT}/library/sections?X-Plex-Token={tok}")
        if st == 200 and f'id="{sid}"' in body.decode("utf-8", "ignore"):
            seen = True
            break
        bad = bad + 1 if st in (401, 403) else 0
        if bad >= 5:
            break
        time.sleep(2)
    if not seen:
        print(f"AVISO: token nao autorizado ou secao ainda invisivel (HTTP {st}).")
        print("A biblioteca foi criada no SQLite; se o claim terminou agora, rode o")
        print(f"  scan na UI do Plex ou: GET http://localhost:{PORT}/library/sections/{sid}/refresh")
        return 0

    # 5) scan (best-effort — a secao ja existe; scan so preenche metadata)
    refresh_section(sid, tok)

    # 6) customConnections: app mobile conecta via https://IP_LAN:PORT (TLS nativo do plex)
    lan = os.environ.get("PLEX_LAN_IP", "")
    if tok and lan:
        cc = f"https://{lan}:{PORT}"
        try:
            req = urllib.request.Request(
                f"http://localhost:{PORT}/:/prefs"
                f"?customConnections={urllib.parse.quote(cc, safe='')}"
                f"&X-Plex-Token={tok}", method="PUT")
            with urllib.request.urlopen(req, timeout=15) as r:
                print(f"customConnections={cc} (HTTP {r.status})")
        except Exception as e:  # noqa: BLE001
            print(f"AVISO: failure ao setar customConnections: {e}")
    elif lan:
        print("customConnections: sem token ainda — setar depois do claim "
              "(ou manual em Settings > Network)")
    else:
        print("customConnections: PLEX_LAN_IP nao informado — pule")
    print(f"Biblioteca '{SECTION}' pronta.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
