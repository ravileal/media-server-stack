#!/usr/bin/env python3
"""plex-library.py — cria a biblioteca 'Animes' (TV Shows) apontando /animes.

A API HTTP do Plex 1.43 recusa criar secao (HTTP 400), entao a secao e
inserida direto no SQLite do Plex com o container PARADO (receita validada em
producao), o container volta e um scan e disparado.

Idempotente: se a secao 'Animes' (section_type=2) ja existir, nao faz nada.
Seguro: qualquer erro -> container volta a subir + mensagem de fallback.

Env: PLEX_CONTAINER (default 'plex'), PLEX_PORT (default 32400).
Uso: python3 scripts/plex-library.py
"""
import os
import re
import sqlite3
import subprocess
import sys
import time
import urllib.parse
import urllib.request
import uuid

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PMS = os.path.join(ROOT, "config", "Library", "Application Support",
                   "Plex Media Server")
PLEX_DB = os.path.join(PMS, "Plug-in Support", "Databases",
                       "com.plexapp.plugins.library.db")
PREFS = os.path.join(PMS, "Preferences.xml")
CONTAINER = os.environ.get("PLEX_CONTAINER", "plex")
PORT = int(os.environ.get("PLEX_PORT", "32400"))
SECTION = "Animes"


def docker(*args: str) -> None:
    subprocess.run(["docker", *args], check=True, capture_output=True)


def colmap(ts: int) -> dict:
    """Valores por coluna da library_sections (filtrar pelo schema real)."""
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


def main() -> int:
    if not os.path.exists(PLEX_DB):
        print(f"Plex ainda nao subiu (sem {PLEX_DB}).")
        print("Rode de novo quando o plex estiver no ar: python3 scripts/plex-library.py")
        return 1

    # 0) idempotente: secao ja existe?
    con = sqlite3.connect(f"file:{PLEX_DB}?mode=ro", uri=True)
    row = con.execute(
        "SELECT id FROM library_sections WHERE name=? AND section_type=2",
        (SECTION,)).fetchone()
    con.close()
    if row:
        print(f"Biblioteca '{SECTION}' ja existe (id={row[0]}) — nada a fazer.")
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
        cols = [r[1] for r in cur.execute("PRAGMA table_info(library_sections)")]
        vals = {c: v for c, v in colmap(ts).items() if c in cols}
        q = (f"INSERT INTO library_sections ({','.join(vals)}) VALUES "
             f"({','.join('?' * len(vals))})")
        cur.execute(q, list(vals.values()))
        sid = cur.lastrowid
        lcols = [r[1] for r in cur.execute("PRAGMA table_info(section_locations)")]
        if "library_section_id" in lcols:
            cur.execute(
                "INSERT INTO section_locations (library_section_id, root_path,"
                " available, scanned_at, created_at, updated_at)"
                " VALUES (?, ?, 1, ?, ?, ?)",
                (sid, "/animes", ts, ts, ts))
        con.commit()
        con.close()
        print(f"Secao '{SECTION}' (TV Shows, /animes) inserida (id={sid}).")
    except Exception as e:  # noqa: BLE001 — fallback manual sempre
        print(f"ERRO ao inserir no SQLite: {e}")
        docker("start", CONTAINER)
        print("Container religado. Crie a biblioteca manualmente na UI do Plex.")
        return 1

    # 2) volta o plex e espera a API
    docker("start", CONTAINER)
    up = False
    for _ in range(60):
        try:
            with urllib.request.urlopen(
                    f"http://localhost:{PORT}/identity", timeout=3) as r:
                if r.status == 200:
                    up = True
                    break
        except Exception:  # noqa: BLE001
            pass
        time.sleep(2)
    if not up:
        print("Plex religado mas API nao respondeu em 2min — scan manual:")
        print(f"  GET http://localhost:{PORT}/library/sections/{sid}/refresh")
        return 1

    # 3) scan (so com token — server nao claimado nao tem)
    tok = None
    if os.path.exists(PREFS):
        m = re.search(r'PlexOnlineToken="([^"]+)"', open(PREFS).read())
        tok = m.group(1) if m else None
    if tok:
        with urllib.request.urlopen(
                f"http://localhost:{PORT}/library/sections/{sid}/refresh"
                f"?X-Plex-Token={tok}", timeout=15) as r:
            print(f"Scan disparado (HTTP {r.status}).")
    else:
        print("Sem PlexOnlineToken (server nao claimado) — scan quando logar.")

    # 4) customConnections: app mobile conecta via https://IP_LAN:PORTA (TLS nativo do plex)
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
            print(f"AVISO: falha ao setar customConnections: {e}")
    elif lan:
        print("customConnections: sem token ainda — setar depois do claim "
              "(ou manual em Settings > Network)")
    else:
        print("customConnections: PLEX_LAN_IP nao informado — pule")
    print("Biblioteca 'Animes' pronta.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
