#!/usr/bin/env python3
"""plex-prefs.py — aplica prefs de operacao do Plex via PUT /:/prefs (idempotente).

Cobre o que nao cabe em config do compose e que nao pode ficar dependente de
clicar na UI:

  ButlerTaskBackupDatabase=0
      Desliga o backup agendado do banco. Motivo (evidencia de prod 25/09/2026):
      a thread do job 'Database backup' pegou conexao do SQLite as 02:03 e nunca
      devolveu; o pool de 20 sessoes travou ('N threads are waiting on db
      connections held by threads: ...' subindo de 6 para 10) e o server ficou
      mudo das 21:11 ate o restart. Restaram dois `com.plexapp.plugins.library.db
      -2026-09-13-tmp` / `-2026-09-25-tmp` de 0 bytes: backup que comecou e nao
      terminou. PLEX_DB_BACKUP=1 reativa o task (o risco de deadlock volta).

Idempotente: le o valor atual e so faz PUT do que esta diferente; no fim le de
volta e confere. Sem token ou com o Plex fora do ar: avisa e sai com 1 (o
setup.sh nao deve quebrar por causa disso).

Env: PLEX_PORT (default 32400), PLEX_TOKEN (default: PlexOnlineToken do
     Preferences.xml), PLEX_CONFIG_DIR (default <repo>/config).
Uso: python3 scripts/plex-prefs.py
"""
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CONFIG = os.environ.get("PLEX_CONFIG_DIR") or os.path.join(ROOT, "config")
PREFS_XML = os.path.join(CONFIG, "Library", "Application Support",
                         "Plex Media Server", "Preferences.xml")
PORT = int(os.environ.get("PLEX_PORT") or "32400")
BASE = f"http://localhost:{PORT}"


def read_token() -> str | None:
    """PlexOnlineToken atual do Preferences.xml (None se missing/empty)."""
    if not os.path.exists(PREFS_XML):
        return None
    m = re.search(r'PlexOnlineToken="([^"]+)"', open(PREFS_XML).read())
    return m.group(1) if m else None


def desired() -> dict[str, str]:
    """Prefs alvo. Env reativa o que o default desliga."""
    return {
        # default off: foi a causa do deadlock de 25/09. PLEX_DB_BACKUP=1 reativa.
        "ButlerTaskBackupDatabase": "1" if os.environ.get("PLEX_DB_BACKUP") == "1" else "0",
    }


def request(method: str, path: str, timeout: int = 15) -> tuple[int | None, str]:
    """PUT/GET sem excecao: devolve (status, body). Erro de rede -> (None, '')."""
    try:
        req = urllib.request.Request(f"{BASE}{path}", method=method)
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read().decode("utf-8", "ignore")
    except urllib.error.HTTPError as e:
        return e.code, ""
    except Exception:  # noqa: BLE001 — plex fora do ar / DNS / timeout
        return None, ""


def current(tok: str) -> dict[str, str] | None:
    """Valores atuais dos ids que interessam (None se a API nao respondeu)."""
    st, body = request("GET", f"/:/prefs?X-Plex-Token={tok}")
    if st != 200:
        return None
    ids = "|".join(desired())
    found = {}
    for m in re.finditer(r'<Setting id="([^"]+)"[^>]*?value="([^"]*)"', body):
        if re.fullmatch(ids, m.group(1)):
            found[m.group(1)] = m.group(2)
    return found


def main() -> int:
    tok = os.environ.get("PLEX_TOKEN") or read_token()
    if not tok:
        print("Sem PlexOnlineToken (server nao claimado) — prefs do Plex puladas.")
        print("  Depois do claim: python3 scripts/plex-prefs.py")
        return 1

    want = desired()
    have = current(tok)
    if have is None:
        print("Plex nao respondeu em /:/prefs — prefs puladas.")
        print("  Depois que subir: python3 scripts/plex-prefs.py")
        return 1

    changed = {k: v for k, v in want.items() if have.get(k) != v}
    for k, v in want.items():
        if k not in changed:
            print(f"{k}={v} (ja estava)")

    if changed:
        qs = urllib.parse.urlencode(changed)
        st, _ = request("PUT", f"/:/prefs?{qs}&X-Plex-Token={tok}")
        if st != 200:
            print(f"AVISO: PUT /:/prefs devolveu HTTP {st} — aplique na UI "
                  f"(Settings > Scheduled Tasks).")
            return 1
        for k, v in changed.items():
            print(f"{k}={v} aplicado")

    # le de volta: PUT aceito nao e prova de que a pref ficou
    after = current(tok)
    if after is None:
        print("AVISO: nao deu para reler /:/prefs (valor nao confirmado).")
        return 1
    bad = {k: after.get(k) for k, v in want.items() if after.get(k) != v}
    if bad:
        print(f"AVISO: valor nao confirmado: {bad} (esperado {want})")
        return 1
    print("Prefs do Plex ok: " + ", ".join(f"{k}={v}" for k, v in want.items()))
    if want["ButlerTaskBackupDatabase"] == "0":
        print("  Backend de backup do Plex: desligado (PLEX_DB_BACKUP=1 reativa).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
