#!/usr/bin/env python3
"""translator — serviço da stack que translate subtitle embutida EN->PT-BR (Argos pb).

Uso (o script do Sonarr chama isso no event de import):
    POST /translate?path=/animes/<series>/<episode>.mkv   -> 202 imediato, processa em background
    POST /events                                        -> 202 imediato, event JSON do event-hub
    POST /cues     {"cues":[{"id","start","end","text"}]} -> 200 texto traduzido (player, ao vivo)
    GET  /health                                          -> 200 {"status":"ok","queue":N}

O path é o do ARQUIVO DENTRO DO CONTAINER (o Sonarr manda sonarr_episodefile_path,
que já vem como /animes/...). O serviço confere antes de traduzir:
  - já tem trilha por/pt/pt-br -> não faz nada (idempotente)
  - não tem trilha de subtitle inglesa -> não faz nada (caso de OCR, fora de escopo)
  - tem ingles e não tem portugues -> translate e injeta a faixa PT-BR no próprio file
A tradução em si é o script translate-episode.sh (testado: ~16s por episódio, verificação antes de substituir).
"""
import glob
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import threading
import time
import urllib.request
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote, urlparse, parse_qs

SCRIPT = os.environ.get("TRADUZ_EP", "/app/translate-episode.sh")
NOME = os.environ.get("TRADUZ_NOME", "PT-BR")
PORT = int(os.environ.get("PORT", "8080"))
LOG = os.environ.get("TRADUZ_LOG", "/var/log/translator.log")
HUB = os.environ.get("HUB_URL", "http://hub:8095").rstrip("/")
# Nome de produtor com que o translator assina o que publica. O hub exige `?origem=` sempre que a
# tabela de rotas declara mais de um produtor (o sandbox declara dois), e e' por esse nome que a
# topologia sabe que `event=translation` vai para `subtitle.status`.
PRODUCER = os.environ.get("HUB_PRODUCER", "translator")
# Linha que o translate-episode.sh imprime a cada 5% dos blocos: `PROGRESSO 42/130`.
_PROGRESSO = re.compile(r"^PROGRESSO (\d+)/(\d+)$")
# Usados para descobrir o `tvdbId` de um arquivo (o trace correlaciona por tvdb, e o caminho do
# .mkv nao carrega esse id). Sem eles, a traducao acontece igual — so' o status sai sem ancora.
SONARR_URL = os.environ.get("SONARR_URL", "http://sonarr:8989")
SONARR_API_KEY = os.environ.get("SONARR_API_KEY", "")

_lock = threading.Lock()
stats = {"received": 0, "ok": 0, "skipped": 0, "deferred": 0, "failures": 0}
_wake = threading.Event()

SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
  path TEXT PRIMARY KEY,
  fingerprint TEXT NOT NULL,
  status TEXT NOT NULL,
  reason TEXT NOT NULL DEFAULT '',
  attempts INTEGER NOT NULL DEFAULT 0,
  defer_count INTEGER NOT NULL DEFAULT 0,
  next_attempt_at REAL NOT NULL DEFAULT 0,
  priority INTEGER NOT NULL DEFAULT 0,
  created_at REAL NOT NULL,
  updated_at REAL NOT NULL,
  last_error TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_jobs_due
  ON jobs(status, next_attempt_at, priority DESC, created_at);
"""

NO_SPACE_DELAYS = (900, 3600, 21600, 43200)
RETRY_DELAYS = (60, 600)
MAX_ATTEMPTS = 3
SCRATCH_MIN_BYTES = 256 * 1024 * 1024
MUX_EXTRA_BYTES = 100 * 1024 * 1024
TRADUZ_TIMEOUT_SECS = 1800


@dataclass
class Outcome:
    """Resultado normalizado de uma tentativa de traducao."""
    kind: str                 # ok | skipped | deferred | failure
    reason: str = ""
    detail: str = ""
    fallback: str = ""
    seconds: float = 0.0


def state_db_path() -> str:
    return os.environ.get("TRANSLATOR_STATE_DB") or "/state/translator.db"


def scratch_dir() -> str:
    return os.environ.get("TRANSLATOR_SCRATCH_DIR") or "/work"


def media_root() -> str:
    return os.environ.get("TRANSLATOR_MEDIA_ROOT") or "/animes"


def orphan_age_secs() -> int:
    return int(os.environ.get("TRANSLATOR_ORPHAN_AGE_SECS") or "21600")


def scratch_age_secs() -> int:
    return int(os.environ.get("TRANSLATOR_SCRATCH_AGE_SECS") or "86400")


def poll_secs() -> float:
    return float(os.environ.get("TRANSLATOR_POLL_SECS") or "2")


_DB_LOCK = threading.RLock()
_CONN = None
_CONN_PATH = None


def open_db(path: "str | None" = None) -> sqlite3.Connection:
    """Abre (ou cria) o banco da fila com o schema aplicado."""
    path = path or state_db_path()
    parent = os.path.dirname(os.path.abspath(path))
    if parent:
        os.makedirs(parent, exist_ok=True)
    conn = sqlite3.connect(path, timeout=30.0, check_same_thread=False,
                           isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA busy_timeout=30000")
    conn.execute("PRAGMA synchronous=NORMAL")
    conn.executescript(SCHEMA)
    return conn


def _get_conn() -> sqlite3.Connection:
    global _CONN, _CONN_PATH
    path = state_db_path()
    with _DB_LOCK:
        if _CONN is None or _CONN_PATH != path:
            if _CONN is not None:
                try:
                    _CONN.close()
                except Exception:
                    pass
            _CONN = open_db(path)
            _CONN_PATH = path
        return _CONN


def close_db() -> None:
    global _CONN, _CONN_PATH
    with _DB_LOCK:
        if _CONN is not None:
            try:
                _CONN.close()
            except Exception:
                pass
        _CONN = None
        _CONN_PATH = None


def fingerprint(arq: str) -> str:
    try:
        st = os.stat(arq)
        return f"{st.st_size}:{st.st_mtime_ns}"
    except OSError:
        return ""


def enfileira(arq: str, dedup: bool = False, now: "float | None" = None,
              conn: "sqlite3.Connection | None" = None) -> bool:
    """Enfileira para translation no SQLite (upsert por path).

    - queued/running: nao duplica (retorna False);
    - terminal (done/skipped): mesmo fingerprint ignora; fingerprint diferente reseta;
    - deferred/failed: reagenda para agora, sobe prioridade, mantem attempts/defer_count.
    """
    conn = conn or _get_conn()
    now = time.time() if now is None else float(now)
    fp = fingerprint(arq)
    inserted = False
    with _DB_LOCK:
        conn.execute("BEGIN IMMEDIATE")
        try:
            row = conn.execute("SELECT * FROM jobs WHERE path=?", (arq,)).fetchone()
            if row is None:
                conn.execute(
                    "INSERT INTO jobs (path, fingerprint, status, reason, attempts,"
                    " defer_count, next_attempt_at, priority, created_at, updated_at,"
                    " last_error) VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                    (arq, fp, "queued", "", 0, 0, now, 0, now, now, ""))
                inserted = True
            elif row["status"] in ("queued", "running"):
                conn.execute(
                    "UPDATE jobs SET priority=priority+1, updated_at=? WHERE path=?",
                    (now, arq))
                inserted = False
            elif row["status"] in ("done", "skipped"):
                if row["fingerprint"] == fp:
                    inserted = False
                else:
                    conn.execute(
                        "UPDATE jobs SET fingerprint=?, status='queued', reason='',"
                        " attempts=0, defer_count=0, next_attempt_at=?, priority=0,"
                        " updated_at=?, last_error='' WHERE path=?",
                        (fp, now, now, arq))
                    inserted = True
            elif row["status"] in ("deferred", "failed"):
                conn.execute(
                    "UPDATE jobs SET fingerprint=?, status='queued', reason='',"
                    " priority=priority+1, next_attempt_at=?, updated_at=?"
                    " WHERE path=?",
                    (fp, now, now, arq))
                inserted = True
            else:
                conn.execute(
                    "UPDATE jobs SET fingerprint=?, status='queued', reason='',"
                    " next_attempt_at=?, updated_at=? WHERE path=?",
                    (fp, now, now, arq))
                inserted = True
            conn.execute("COMMIT")
        except Exception:
            conn.execute("ROLLBACK")
            raise
    if inserted:
        with _lock:
            stats["received"] += 1
        _wake.set()
        log(f"RECEBIDO  {arq}  (queue={queue_size()})")
    return inserted


def queue_size() -> int:
    """Jobs pendentes na fila (queued + running)."""
    try:
        conn = _get_conn()
        with _DB_LOCK:
            row = conn.execute(
                "SELECT COUNT(*) FROM jobs WHERE status IN ('queued','running')"
            ).fetchone()
        return int(row[0]) if row else 0
    except Exception:
        return 0


def reivindica(conn: sqlite3.Connection, now: "float | None" = None):
    """Pega o proximo job devido (prioridade desc, next_attempt/created asc) e marca running."""
    now = time.time() if now is None else float(now)
    with _DB_LOCK:
        conn.execute("BEGIN IMMEDIATE")
        try:
            row = conn.execute(
                "SELECT * FROM jobs WHERE status='queued' AND next_attempt_at <= ?"
                " ORDER BY priority DESC, next_attempt_at ASC, created_at ASC, path ASC"
                " LIMIT 1", (now,)).fetchone()
            if row is None:
                conn.execute("COMMIT")
                return None
            conn.execute(
                "UPDATE jobs SET status='running', updated_at=? WHERE path=?",
                (now, row["path"]))
            conn.execute("COMMIT")
        except Exception:
            conn.execute("ROLLBACK")
            raise
    job = dict(row)
    job["status"] = "running"
    job["updated_at"] = now
    return job


def finaliza(conn: sqlite3.Connection, arq: str, outcome: Outcome,
             now: "float | None" = None, seconds: "float | None" = None) -> dict:
    """Grava o desfecho no banco e devolve o status a publicar no hub."""
    now = time.time() if now is None else float(now)
    kind = outcome.kind
    reason = outcome.reason or ""
    detail = (outcome.detail or "")[:500]
    with _DB_LOCK:
        row = conn.execute("SELECT * FROM jobs WHERE path=?", (arq,)).fetchone()
        if row is None:
            return {"status": "failure", "reason": "unexpected", "terminal": True}
        conn.execute("BEGIN IMMEDIATE")
        try:
            if kind == "ok":
                pub_reason = outcome.fallback or (reason if reason.startswith("fallback_lines=") else "")
                conn.execute(
                    "UPDATE jobs SET status='done', reason=?, next_attempt_at=0,"
                    " last_error='', updated_at=? WHERE path=?",
                    (pub_reason, now, arq))
                published = {"status": "ok", "reason": pub_reason, "terminal": True}
            elif kind == "skipped":
                conn.execute(
                    "UPDATE jobs SET status='skipped', reason=?, next_attempt_at=0,"
                    " last_error='', updated_at=? WHERE path=?",
                    (reason, now, arq))
                published = {"status": "skipped", "reason": reason, "terminal": True}
            elif kind == "deferred" and reason == "no_space":
                defer_count = int(row["defer_count"]) + 1
                delay = NO_SPACE_DELAYS[min(defer_count - 1, len(NO_SPACE_DELAYS) - 1)]
                err = (f"no_space: {detail}" if detail else "no_space")[:500]
                conn.execute(
                    "UPDATE jobs SET status='deferred', reason='no_space',"
                    " defer_count=?, next_attempt_at=?, updated_at=?, last_error=?"
                    " WHERE path=?",
                    (defer_count, now + delay, now, err, arq))
                published = {"status": "deferred", "reason": "no_space", "terminal": False}
            else:
                # falha transitoria (ou deferred desconhecido): tenta de novo com backoff
                fail_reason = reason if kind == "failure" else (reason or "unexpected")
                attempts = int(row["attempts"]) + 1
                err = (f"{fail_reason}: {detail}" if detail else fail_reason)[:500]
                if attempts >= MAX_ATTEMPTS:
                    conn.execute(
                        "UPDATE jobs SET status='failed', reason=?, attempts=?,"
                        " next_attempt_at=0, updated_at=?, last_error=? WHERE path=?",
                        (fail_reason, attempts, now, err, arq))
                    published = {"status": "failure", "reason": fail_reason, "terminal": True}
                else:
                    delay = RETRY_DELAYS[min(attempts - 1, len(RETRY_DELAYS) - 1)]
                    conn.execute(
                        "UPDATE jobs SET status='deferred', reason='retry_wait',"
                        " attempts=?, next_attempt_at=?, updated_at=?, last_error=?"
                        " WHERE path=?",
                        (attempts, now + delay, now, err, arq))
                    published = {"status": "deferred", "reason": "retry_wait", "terminal": False}
            conn.execute("COMMIT")
        except Exception:
            conn.execute("ROLLBACK")
            raise
    if seconds is not None:
        published["seconds"] = round(seconds, 1)
    return published


def recupera_boot(conn: sqlite3.Connection, now: "float | None" = None) -> int:
    """No boot, job que ficou running volta para queued (reprocesso seguro)."""
    now = time.time() if now is None else float(now)
    with _DB_LOCK:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cur = conn.execute(
                "UPDATE jobs SET status='queued', updated_at=? WHERE status='running'",
                (now,))
            conn.execute("COMMIT")
            return cur.rowcount
        except Exception:
            conn.execute("ROLLBACK")
            raise


def _free_bytes(path: str, statvfs_fn) -> int:
    try:
        st = statvfs_fn(path)
        return int(st.f_bavail) * int(st.f_frsize)
    except OSError:
        return 0


def preflight_espaco(arq: str, scratch: str, statvfs_fn=os.statvfs):
    """Confere espaco em $DIR (1.05x + 100 MiB) e no rascunho (min 256 MiB)."""
    try:
        size = os.path.getsize(arq)
    except OSError:
        size = 0
    required = int(size * 1.05) + MUX_EXTRA_BYTES
    media_dir = os.path.dirname(os.path.abspath(arq)) or "."
    free_media = _free_bytes(media_dir, statvfs_fn)
    if free_media < required:
        return False, (f"no_space media livre={free_media} requerido={required}")
    free_scratch = _free_bytes(scratch, statvfs_fn)
    if free_scratch < SCRATCH_MIN_BYTES:
        return False, (f"no_space scratch livre={free_scratch} "
                       f"requerido={SCRATCH_MIN_BYTES}")
    return True, ""


def limpa_orfaos(media_root: str, scratch: str, now: "float | None" = None,
                 orphan_age: "int | None" = None,
                 scratch_age: "int | None" = None) -> int:
    """Remove temporarios antigos da biblioteca e rascunhos antigos do scratch."""
    now = time.time() if now is None else float(now)
    orphan_age = orphan_age_secs() if orphan_age is None else orphan_age
    scratch_age = scratch_age_secs() if scratch_age is None else scratch_age
    removed = 0
    if media_root and os.path.isdir(media_root):
        cutoff = now - orphan_age
        for root, _dirs, files in os.walk(media_root):
            for name in files:
                if not (name.endswith(".translate.tmp.mkv")
                        or name.endswith(".translate.src.srt")):
                    continue
                p = os.path.join(root, name)
                try:
                    if os.path.getmtime(p) < cutoff:
                        os.remove(p)
                        removed += 1
                except OSError:
                    pass
    if scratch and os.path.isdir(scratch):
        cutoff = now - scratch_age
        try:
            names = os.listdir(scratch)
        except OSError:
            names = []
        for name in names:
            if not name.startswith("translate."):
                continue
            p = os.path.join(scratch, name)
            try:
                if os.path.isdir(p) and os.path.getmtime(p) < cutoff:
                    shutil.rmtree(p, ignore_errors=True)
                    removed += 1
            except OSError:
                pass
    return removed


def log(msg: str) -> None:
    line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}"
    print(line, flush=True)
    try:
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def ffprobe_bin() -> str:
    """ffprobe executavel: FFPROBE_BIN override, senao ``ffprobe`` no PATH."""
    return os.environ.get("FFPROBE_BIN") or "ffprobe"


def langs_subtitle(arq: str) -> list[str]:
    """Idiomas das trilhas de subtitle do file (via ffprobe)."""
    try:
        out = subprocess.run(
            [ffprobe_bin(), "-v", "error", "-select_streams", "s",
             "-show_entries", "stream_tags=language", "-of", "csv=p=0", arq],
            capture_output=True, text=True, timeout=60).stdout
    except (subprocess.SubprocessError, OSError) as exc:
        log(f"ERRO ffprobe {arq}: {exc}")
        return []
    return [lang.strip().lower() for lang in out.splitlines() if lang.strip()]


def traduzir(arq: str) -> Outcome:
    """Roda o translate-episode.sh publicando o avanco dos blocos como `translating`.

    O script imprime `PROGRESSO <feitos>/<total>` a cada 5% dos blocos. Cada linha vira um
    `subtitle.status` com `status='translating'`, para o trace mostrar que a traducao esta' viva
    enquanto roda; o desfecho continua sendo um evento separado, `ok`/`skipped`/`deferred`/
    `failure`. O percentual NAO vai no payload: o mapa do hub nao tem `progress` (o evento chegaria
    sem ele) e nenhum consumidor o le — ele fica so' no log local, pelo parametro `progress` de
    `publica_status`.
    """
    env = os.environ.copy()
    env.setdefault("TRANSLATOR_SCRATCH_DIR", scratch_dir())
    try:
        p = subprocess.Popen(["/bin/bash", SCRIPT, arq, "--name", NOME],
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             text=True, bufsize=1, env=env)
    except OSError as exc:
        return Outcome("failure", "unexpected", detail=f"spawn: {exc}"[:400])
    linhas: list[str] = []
    ultimo_pct = -5
    try:
        for linha in p.stdout:  # type: ignore[union-attr]
            linha = linha.rstrip()
            linhas.append(linha)
            achado = _PROGRESSO.match(linha.strip())
            if achado:
                feitos, total = int(achado.group(1)), max(1, int(achado.group(2)))
                pct = min(100, int(feitos * 100 / total))
                if pct - ultimo_pct >= 5 or pct >= 100:
                    ultimo_pct = pct
                    publica_status(arq, "translating", "", 0.0, progress=pct)
            elif len(linhas) > 400:      # so' a cauda interessa no motivo de falha
                del linhas[:200]
        rc = p.wait(timeout=TRADUZ_TIMEOUT_SECS)
    except subprocess.TimeoutExpired:
        try:
            p.kill()
        except Exception:
            pass
        return Outcome("failure", "timeout", detail="timeout")
    output = "\n".join(linhas)
    cauda = " | ".join((output.strip().splitlines() or [""])[-2:])[:400]
    fallback = ""
    achado_fb = re.search(r"QA fallback_lines=(\d+)/(\d+)", output)
    if achado_fb:
        n, total = int(achado_fb.group(1)), int(achado_fb.group(2))
        if n > 0:
            fallback = f"fallback_lines={n}/{total}"
    if rc == 0:
        return Outcome("ok", reason=fallback, detail=cauda, fallback=fallback)
    if rc == 2:
        achado_pul = re.search(r"PULADO:([A-Za-z0-9_]+)", output)
        reason = achado_pul.group(1) if achado_pul else "skipped"
        return Outcome("skipped", reason=reason, detail=cauda)
    if rc == 5:
        return Outcome("deferred", "no_space", detail=cauda)
    if rc == 6:
        return Outcome("failure", "qa_systemic", detail=cauda)
    if rc == 7:
        return Outcome("failure", "mux_failed", detail=cauda)
    return Outcome("failure", "unexpected", detail=f"rc={rc} {cauda}"[:400])


def precheca_arquivo(arq: str) -> "Outcome | None":
    """Pre-checagem leve com subtitle_source: devolve Outcome terminal ou None para seguir."""
    if not os.path.isfile(arq):
        return Outcome("skipped", "no_translatable_subtitle", detail="arquivo nao existe")
    helper_dir = os.path.dirname(os.path.abspath(__file__))
    if helper_dir not in sys.path:
        sys.path.insert(0, helper_dir)
    try:
        import subtitle_source as ss  # type: ignore
    except Exception:
        return None
    try:
        streams = ss.probe_streams(arq, ffprobe_bin())
    except Exception:
        return None
    if not streams:
        return None
    subs = [s for s in streams if ss._is_subtitle_stream(s)]
    for track in subs:
        tags = track.get("tags") or {}
        if (ss.is_text_codec(track.get("codec_name"))
                and str(tags.get("title") or "").strip().lower() == NOME.strip().lower()):
            return Outcome("ok", reason="")
    try:
        res = ss.candidates(streams, arq)
    except Exception:
        return None
    status = res.get("status")
    if status == "has_pt":
        return Outcome("skipped", "has_pt")
    if status == "none" and subs:
        return Outcome("skipped", "no_translatable_subtitle",
                       detail=str(res.get("detail") or ""))
    return None


def tvdb_do_caminho(caminho: str) -> int | None:
    """Descobre o `tvdbId` da serie a partir do caminho do arquivo, consultando o Sonarr.

    ## Por que isto existe

    O translator recebe o caminho de um .mkv. O hub/trace correlaciona por `tvdb_id` (o unico id
    que cruza Seerr, Sonarr e hub). O caminho NAO tem o tvdbId — entao alguem tem que traduzir
    "caminho" -> "serie". Quem sabe isso e' o Sonarr, que gerencia a biblioteca.

    ## Como

    1. `GET /api/v3/series` (lista, ja' vem com `path` e `tvdbId`)
    2. casa pelo prefixo de caminho mais LONGO (uma serie pode estar dentro do diretorio de outra
       em casos de pastas aninhadas; o prefixo mais longo e' o mais especifico)

    ## Custo e degradacao

    Uma consulta por arquivo traduzido, com cache em memoria por 5 min (as series nao mudam de
    tvdbId). Se o Sonarr estiver fora ou a serie nao for encontrada, devolve `None` — o status
    ainda e' publicado, so' sem a ancora de titulo (melhor publicar sem tvdb do que nao publicar).
    """
    global _SERIES_CACHE
    agora = time.time()
    with _CACHE_LOCK:
        if _SERIES_CACHE["em"] and agora - _SERIES_CACHE["em"] < 300:
            series = _SERIES_CACHE["dados"]
        else:
            series = None

    if series is None:
        url = f"{SONARR_URL.rstrip('/')}/api/v3/series"
        try:
            req = urllib.request.Request(url, headers={"X-Api-Key": SONARR_API_KEY})
            with urllib.request.urlopen(req, timeout=8) as r:
                series = json.loads(r.read().decode())
            with _CACHE_LOCK:
                _SERIES_CACHE["dados"] = series
                _SERIES_CACHE["em"] = agora
        except Exception as exc:
            log(f"tvdb_do_caminho: falha ao consultar o Sonarr: {exc}")
            return None

    melhor_tvdb = None
    melhor_tam = -1
    for s in series or []:
        raiz = (s.get("path") or "").rstrip("/")
        if raiz and caminho.startswith(raiz) and len(raiz) > melhor_tam:
            melhor_tam = len(raiz)
            melhor_tvdb = s.get("tvdbId")
    return melhor_tvdb


# Cache das series do Sonarr (caminho -> tvdbId). 5 min e' suficiente: a biblioteca muda pouco.
_SERIES_CACHE: dict = {"dados": None, "em": 0.0}
_CACHE_LOCK = threading.Lock()


def publica_status(file: str, status: str, reason: str, seconds: float,
                   progress: "int | None" = None) -> None:
    """Publica o resultado da traducao no hub, para o trace ancorar.

    Nunca pode derrubar a traducao: qualquer erro (hub fora do ar, topic inexistente) vira so'
    uma linha no log.

    `progress` e' 0-100 enquanto `status='translating'` e NAO vai no payload: o mapa do produtor em
    `events.json` nao tem essa chave (o hub a descartaria em silencio) e nenhum consumidor a le.
    O parametro existe so' para o log local mostrar o quanto da traducao ja' andou.

    ## Por que manda `tvdb_id`, e por que `?origem=`

    O trace correlaciona por `tvdb_id` — e' o unico identificador que cruza Seerr, Sonarr e o hub.
    O payload antigo so' tinha o `file`, entao o evento chegava e **nao ancorava em titulo
    nenhum**: o trace mostrava tudo do anime e nada da traducao.

    O `/ingest` resolve o topico e os campos pelo produtor declarado em `events.json`. Ate' a T27 o
    translator chamava `/ingest?topic=subtitle.status` sem `?origem=` — o hub ignora `topic` nessa
    rota e, com mais de um produtor na tabela, recusa a entrega com 400 `table with varios
    producers: informe ?origem=<name>` — 100% das publicacoes morriam, e o trace nunca via a
    traducao. Agora o nome vem de `HUB_PRODUCER` (default `translator`) e o produtor `translator`
    existe nos dois events.json (media-stack e anime-tracker), roteando `event=translation` para
    `subtitle.status` e mapeando `file`, `path`, `status`, `reason`, `seconds` e `tvdb_id`.

    O `tvdb_id` sai do proprio caminho do arquivo, via `tvdb_do_caminho` (consulta o Sonarr, que e'
    quem sabe a serie de cada arquivo).
    """
    tvdb = tvdb_do_caminho(file)
    body = json.dumps({
        "source": "translator",
        "event": "translation",
        "eventType": "translation",
        "status": status,
        "file": file,
        "path": file,
        "reason": reason,
        "seconds": round(seconds, 1),
        # a ancora do trace: sem isto o evento chega mas nao entra no trace de nenhum titulo
        "tvdb_id": tvdb,
    }).encode()
    # O topico sai do produtor `translator` na tabela de rotas (`event=translation`); sem `origem`
    # o hub nao sabe qual produtor esta' falando e recusa a entrega com 400.
    url = f"{HUB}/ingest?origem={quote(PRODUCER, safe='')}"
    try:
        with urllib.request.urlopen(urllib.request.Request(
                url, data=body, method="POST",
                headers={"Content-Type": "application/json"}), timeout=8) as r:
            pct = f" {progress}%" if progress is not None else ""
            log(f"STATUS publicado (HTTP {r.status}) {status}{pct} tvdb={tvdb or '?'} {file}")
    except Exception as exc:  # nunca propaga
        log(f"status nao publicado: {exc}")


def executa_proximo_job(conn: sqlite3.Connection, now: "float | None" = None):
    """Reivindica e processa um job devido; devolve o resultado ou None se a fila esta vazia."""
    job = reivindica(conn, now=now)
    if job is None:
        return None
    arq = job["path"]
    t0 = time.time()
    try:
        limpa_orfaos(media_root(), scratch_dir(), time.time(),
                     orphan_age_secs(), scratch_age_secs())
        if not os.path.isfile(arq):
            outcome = Outcome("skipped", "no_translatable_subtitle",
                              detail="arquivo nao existe")
        else:
            ok, detail = preflight_espaco(arq, scratch_dir())
            if not ok:
                outcome = Outcome("deferred", "no_space", detail=detail)
            else:
                pre = precheca_arquivo(arq)
                if pre is not None:
                    outcome = pre
                else:
                    log(f"TRADUZINDO  {arq}")
                    outcome = traduzir(arq)
        dt = time.time() - t0
        published = finaliza(conn, arq, outcome, now=now, seconds=dt)
        status = published["status"]
        key = {"ok": "ok", "skipped": "skipped",
               "deferred": "deferred", "failure": "failures"}.get(status, "failures")
        with _lock:
            stats[key] = stats.get(key, 0) + 1
        log(f"{status.upper()}  ({dt:.0f}s)  {arq}  {published['reason']}")
        # `failure`/`deferred` tambem vao pro hub: e' o trace que mostra o motivo e o retry.
        publica_status(arq, status, published["reason"], dt)
        return {**job, "outcome": outcome, "published": published}
    except Exception as exc:  # nunca deixa o job preso em running
        log(f"ERRO inesperado em {arq}: {exc}")
        outcome = Outcome("failure", "unexpected", detail=str(exc))
        try:
            published = finaliza(conn, arq, outcome, now=now)
            with _lock:
                stats["failures"] += 1
            publica_status(arq, published["status"], published["reason"],
                           time.time() - t0)
        except Exception as exc2:
            log(f"ERRO ao finalizar {arq}: {exc2}")
            try:
                conn.execute(
                    "UPDATE jobs SET status='failed', reason='unexpected', updated_at=?"
                    " WHERE path=?", (time.time(), arq))
            except Exception:
                pass
            published = {"status": "failure", "reason": "unexpected", "terminal": True}
        return {**job, "outcome": outcome, "published": published}


def processo_worker() -> None:
    while True:
        try:
            conn = _get_conn()
            res = executa_proximo_job(conn)
        except Exception as exc:  # nunca deixa o worker morrer
            log(f"ERRO no worker: {exc}")
            res = None
        if res is None:
            _wake.wait(timeout=poll_secs())
            _wake.clear()


# --------------------------------------------------------------- POST /cues (texto -> texto)
#
# O player (service `player`, opt-in PLAYER=1) traduz a legenda AO VIVO chamando este endpoint:
# manda os cues de um trecho e recebe a mesma quantidade, na mesma ordem, com o timing ecoado.
# Nada de arquivo e nada de ffmpeg aqui — texto entra, texto sai.
#
# O modelo e' o MESMO pacote Argos en->pb que o translate-episode.sh usa: a image do translator ja'
# o traz em /opt/argos (HOME do usuario do container). Carregado UMA vez (lazy, na primeira
# chamada) e mantido no processo — este e' o caminho quente do player, nao pode reabrir o
# ctranslate2 a cada request.
MAX_CUES = 500                       # cues por request
MAX_CUE_BYTES = 4096                 # 4 KB por cue
MAX_BODY_BYTES = 4 * 1024 * 1024     # teto do corpo (500 cues x 4 KB + JSON cabem com folga)
MODELO_NOME = "argos-en-pt"

_MOTOR: tuple | None = None
_MOTOR_ERRO = ""
_MOTOR_LOCK = threading.Lock()


class ModeloIndisponivel(RuntimeError):
    """O modelo Argos (ou o ctranslate2) nao esta' disponivel neste container -> HTTP 503."""


def dir_do_modelo() -> str:
    """Diretorio do pacote Argos en->pb: ARGOS_MODEL_DIR, o HOME (o da image e' /opt/argos) ou
    o caminho do Argos Translate do host. Vazio quando nenhum pacote existe."""
    candidatos = []
    env = os.environ.get("ARGOS_MODEL_DIR", "").strip()
    if env:
        candidatos.append(env)
    for raiz in (os.path.expanduser("~"), "/opt/argos"):
        candidatos.append(os.path.join(raiz, ".local/share/argos-translate/packages"))
    for caminho in candidatos:
        # aceita o pacote direto (tem model/ + sentencepiece.model) ou a pasta de pacotes
        if os.path.isdir(os.path.join(caminho, "model")) \
                and os.path.isfile(os.path.join(caminho, "sentencepiece.model")):
            return caminho
        achados = sorted(glob.glob(os.path.join(caminho, "translate-en_pb-*")))
        if achados:
            return achados[-1]
    return ""


def motor_argos() -> tuple:
    """(sentencepiece, ctranslate2) do pacote en->pb, carregado uma unica vez."""
    global _MOTOR, _MOTOR_ERRO
    with _MOTOR_LOCK:
        if _MOTOR is not None:
            return _MOTOR
        try:
            import ctranslate2  # importado aqui: o service funciona sem o modelo (503 no /cues)
            import sentencepiece as spm

            pkg = dir_do_modelo()
            if not pkg:
                raise FileNotFoundError("pacote Argos en->pb nao encontrado (ARGOS_MODEL_DIR/HOME)")
            sp = spm.SentencePieceProcessor(model_file=os.path.join(pkg, "sentencepiece.model"))
            tr = ctranslate2.Translator(os.path.join(pkg, "model"), device="cpu",
                                        inter_threads=1, intra_threads=0, compute_type="auto")
        except Exception as exc:  # nunca derruba o processo: /cues responde 503 e o resto segue
            _MOTOR_ERRO = f"{type(exc).__name__}: {exc}"
            log(f"modelo Argos indisponivel: {_MOTOR_ERRO}")
            raise ModeloIndisponivel(_MOTOR_ERRO) from exc
        _MOTOR = (sp, tr)
        _MOTOR_ERRO = ""
        log(f"modelo Argos en->pb carregado de {pkg}")
        return _MOTOR


# Mesma normalizacao PT-PT -> PT-BR do scripts/translate-episode.sh: o pacote en->pb traduz para
# portugues EUROPEU, e a legenda do dia a dia aqui e' pt-BR.
_LEX = {"telemóvel": "celular", "casa de banho": "banheiro", "autocarro": "ônibus",
        "pequeno-almoço": "café da manhã", "ecrã": "tela", "utilizador": "usuário",
        "rapariga": "garota", "frigorífico": "geladeira", "autoclismo": "descarga",
        "comboio": "trem", "sumo": "suco", "connosco": "conosco", "convosco": "com vocês",
        "contigo": "com você", "equipa": "equipe", "facto": "fato", "objectivo": "objetivo",
        "acção": "ação", "a seguir": "depois"}
_VERBOS = {"tens": "tem", "estás": "está", "estas": "está", "queres": "quer", "podes": "pode",
           "vais": "vai", "fazes": "faz", "achas": "acha", "sabes": "sabe", "és": "é",
           "dizes": "diz", "pensas": "pensa", "foste": "foi", "serás": "será",
           "conseguiste": "conseguiu", "querias": "queria", "deverias": "deveria",
           "terias": "teria", "havias": "havia"}
_AUX = {"estou": "estou", "está": "está", "estás": "você está", "estamos": "estamos",
        "estão": "estão"}
_GER = {"ar": "ando", "er": "endo", "ir": "indo"}
_ABREV = re.compile(r"\b(Mr|Mrs|Ms|Dr|Prof|St|vs|etc|Jr|Sr|no|No|Inc|Ltd)\.$")
_FRASE = re.compile(r"(?<=[.!?\u2026])\s+(?=[A-Z\u00c1\u00c9\u00cd\u00d3\u00da\u00c2\u00ca"
                    r"\u00d4\u00c3\u00d5\"'\u201c])")
_TAG_INLINE = re.compile(r"(<[^<>]{1,40}>)")


def normaliza(texto: str) -> str:
    """Aplica o vocabulario PT-BR por cima do que o Argos devolveu em PT-PT."""
    s = texto
    for k, v in _LEX.items():
        s = re.sub(r"\b" + re.escape(k) + r"\b", v, s, flags=re.I)
    s = re.sub(r"\b(estou|está|estás|estamos|estão)\s+a\s+(\w+?)(ar|er|ir)\b",
               lambda m: _AUX.get(m.group(1).lower(), m.group(1).lower()) + " " + m.group(2).lower()
               + _GER.get(m.group(3).lower(), ""), s, flags=re.I)
    s = re.sub(r"\b(preciso|precisamos|tenho|temos|tinha|tínhamos|vou|vamos|há)\s+de\s+(?=\w)",
               r"\1 ", s, flags=re.I)
    for a, b in (("a minha", "minha"), ("o meu", "meu"), ("a tua", "sua"), ("o teu", "seu"),
                 ("a vossa", "sua"), ("o vosso", "seu"), ("as minhas", "minhas"),
                 ("os meus", "meus"), ("as tuas", "suas"), ("os teus", "seus")):
        s = re.sub(r"\b" + a + r"\b", b, s, flags=re.I)
    s = re.sub(r"\bti\b", "você", s, flags=re.I)
    for k, v in _VERBOS.items():
        s = re.sub(r"\b" + k + r"\b", v, s, flags=re.I)
    s = re.sub(r"\btu\b", "você", s, flags=re.I)
    return re.sub(r"\bvós\b", "vocês", s, flags=re.I)


def traduz_argos(texto: str) -> str:
    """Traduz um trecho com o modelo carregado + normalizacao PT-BR (a fn REAL do /cues)."""
    try:
        sp, tr = motor_argos()
    except ModeloIndisponivel:
        raise
    h = tr.translate_batch([sp.encode(texto, out_type=str)], beam_size=4)[0].hypotheses[0]
    return normaliza(re.sub(r"\s+", " ", sp.decode(h).replace("\u2581", " ")).strip())


# Hook trocavel: os testes (translator/test-cues.py) substituem por um dublê, entao o contrato da
# rota e' testado sem modelo, sem ctranslate2 e sem rede.
TRADUZ = traduz_argos


def traduz_frases(texto: str, fn=traduz_argos) -> str:
    """Traduz por FRASE e remonta o trecho, como o translate-episode.sh faz na legenda.

    O modelo en->pb as vezes engole o fim de um trecho com varias frases ("Don't fight him? But
    he's tricking me." -> so' "Mas ele esta me enganando."); fatiar por frase devolve o trecho
    inteiro. Abreviacao (Mr. Smith) nao quebra a frase.
    """
    partes = [p for p in _FRASE.split(texto) if p.strip()]
    juntas: list[str] = []
    for parte in partes:
        if juntas and _ABREV.search(juntas[-1].strip()):
            juntas[-1] = juntas[-1] + " " + parte
        else:
            juntas.append(parte)
    if len(juntas) <= 1:
        return fn(texto).strip()
    return " ".join(fn(p).strip() for p in juntas).strip()


def caixa_alta(texto: str) -> bool:
    letras = [c for c in texto if c.isalpha()]
    return bool(letras) and sum(1 for c in letras if c.isupper()) / len(letras) > 0.85


def traduz_texto(texto: str, fn=traduz_argos) -> str:
    """Texto de UM cue -> texto traduzido.

    Preserva `<i>`/`<b>` (traduzindo SO' o que esta' entre as tags, como o player faz) e as
    quebras de linha do cue: o player desenha uma linha por quebra, entao juntar tudo numa linha
    so' mudaria o desenho. Funcao pura: quem traduz de verdade e' a `fn` recebida.
    """
    saida: list[str] = []
    for parte in _TAG_INLINE.split(texto):
        if not parte:
            continue
        if _TAG_INLINE.fullmatch(parte):      # <i>, </i>, <b>, <font ...> — vai intacta
            saida.append(parte)
            continue
        linhas = []
        for linha in parte.split("\n"):
            if not linha.strip():
                linhas.append(linha)          # linha vazia nao passa pelo modelo
                continue
            alto = caixa_alta(linha)
            out = traduz_frases(linha, fn)
            # Trecho sem pontuacao final (quebra de linha de legenda) nao ganha ponto do modelo:
            # "Hello" sozinho volta "Olá." e, colado na linha seguinte, vira um ponto no meio da
            # fala. So' o ponto que a fonte NAO tinha e' removido — a pontuacao da fonte fica.
            if out.endswith(".") and not linha.rstrip().endswith((".", "!", "?", "\u2026")):
                out = out[:-1].rstrip()
            # o strip do modelo comeria o espaco que separa o texto da tag (`<i>Hello</i> world`
            # viraria `<i>Olá</i>mundo`): devolve as pontas exatamente como vieram
            ini = len(linha) - len(linha.lstrip())
            fim = len(linha.rstrip())
            linhas.append(linha[:ini] + (out.upper() if alto else out) + linha[fim:])
        saida.append("\n".join(linhas))
    return "".join(saida)


def traduz_cues(cues: list, fn=traduz_argos) -> list:
    """Traduz a lista de cues preservando id/start/end e a ORDEM (contrato do player)."""
    out = []
    for cue in cues:
        texto = cue.get("text") or ""
        out.append({
            "id": cue.get("id"),
            "start": cue.get("start"),
            "end": cue.get("end"),
            "text": traduz_texto(texto, fn) if texto.strip() else texto,
        })
    return out


class Handler(BaseHTTPRequestHandler):
    server_version = "translator"

    def _resp(self, code: int, payload: dict, cors: bool = False) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        if cors:
            # O /cues e' chamado server-side pelo player, mas a rota fica aberta como as outras
            # do service: sem o header, um consumidor no browser levaria CORS no mesmo stack.
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Headers", "Content-Type")
            self.send_header("Access-Control-Allow-Methods", "POST, OPTIONS")
        self.end_headers()
        self.wfile.write(body)

    def _aceita(self, arq: str) -> None:
        """Enfileira a translation (aceito por GET e por POST — GET permite --data-urlencode)."""
        if not arq.startswith("/"):
            return self._resp(400, {"error": "informe ?path= com path absoluto dentro do container"})
        enfileira(arq)
        self._resp(202, {"aceito": arq, "queue": queue_size()})

    def _corpo_json(self) -> dict:
        try:
            n = int(self.headers.get("Content-Length") or 0)
            data = json.loads(self.rfile.read(n) or b"{}")
        except (ValueError, TypeError, OSError):
            return {}
        return data if isinstance(data, dict) else {}

    def _event(self) -> None:
        """POST /events — receives o event do event-hub e enfileira o campo `path`."""
        path = self._corpo_json().get("path")
        if not isinstance(path, str) or not path.strip():
            return self._resp(400, {"error": "path required"})
        enfileira(path, dedup=True)
        self._resp(202, {"enfileirado": True, "path": path})

    def _cues(self) -> None:
        """POST /cues — traducao texto->texto dos cues de um trecho (o player chama isto).

        Contrato: mesma quantidade, mesma ordem, timing ecoado, `<i>`/`<b>` preservados.
        400 JSON invalido/sem `cues`; 413 acima de 500 cues ou 4 KB por cue; 502 quando a
        traducao falha; 503 quando o modelo nao carregou (o player segue com a legenda original).
        """
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except (TypeError, ValueError):
            n = -1
        if n < 0:
            return self._resp(400, {"error": "content-length invalido"}, cors=True)
        if n > MAX_BODY_BYTES:
            # nao le' o corpo inteiro: fecha a conexao logo depois da resposta
            self.close_connection = True
            return self._resp(413, {"error": "corpo grande demais",
                                    "limit": MAX_BODY_BYTES}, cors=True)
        try:
            data = json.loads(self.rfile.read(n) or b"{}")
        except (ValueError, OSError):
            return self._resp(400, {"error": "json invalido"}, cors=True)
        cues = data.get("cues") if isinstance(data, dict) else None
        if not isinstance(cues, list):
            return self._resp(400, {"error": "cues required"}, cors=True)
        if len(cues) > MAX_CUES:
            return self._resp(413, {"error": "cues demais", "limit": MAX_CUES}, cors=True)
        for cue in cues:
            if not isinstance(cue, dict):
                return self._resp(400, {"error": "cue invalido"}, cors=True)
            texto = cue.get("text")
            if not isinstance(texto, str):
                return self._resp(400, {"error": "cue sem text"}, cors=True)
            if len(texto.encode("utf-8")) > MAX_CUE_BYTES:
                return self._resp(413, {"error": "cue grande demais",
                                        "limit": MAX_CUE_BYTES}, cors=True)
        try:
            traduzidos = traduz_cues(cues, TRADUZ)
        except ModeloIndisponivel as exc:
            log(f"/cues 503: {exc}")
            return self._resp(503, {"error": "model_not_loaded"}, cors=True)
        except Exception as exc:      # traducao quebrou: o player mantem a legenda original
            log(f"/cues 502: {type(exc).__name__}: {exc}")
            return self._resp(502, {"error": "translate_failed"}, cors=True)
        self._resp(200, {"cues": traduzidos, "model": MODELO_NOME}, cors=True)

    def do_OPTIONS(self) -> None:
        route = urlparse(self.path)
        if route.path == "/cues":     # preflight do CORS
            return self._resp(204, {}, cors=True)
        self._resp(404, {"error": "route desconhecida"})

    def do_GET(self) -> None:
        route = urlparse(self.path)
        if route.path == "/health":
            self._resp(200, {"status": "ok", "queue": queue_size(), **stats})
        elif route.path == "/stats":
            self._resp(200, {"queue": queue_size(), **stats})
        elif route.path == "/translate":   # aceito tambem por GET: curl -G --data-urlencode "path=..."
            self._aceita((parse_qs(route.query).get("path") or [""])[0])
        else:
            self._resp(404, {"error": "use /health, /stats, /translate?path=<file> ou POST /cues"})

    def do_POST(self) -> None:
        route = urlparse(self.path)
        if route.path == "/events":        # subscriber de topic do event-hub (body JSON)
            return self._event()
        if route.path == "/cues":          # traducao texto->texto (player, ao vivo)
            return self._cues()
        if route.path != "/translate":
            return self._resp(404, {"error": "route desconhecida"})
        self._aceita((parse_qs(route.query).get("path") or [""])[0])

    def log_message(self, format: str, *args) -> None:  # log do http.server -> nosso log
        log(f"http {self.address_string()} {format % args}")


def main() -> None:
    try:
        conn = _get_conn()
        recuperados = recupera_boot(conn)
        orfaos = limpa_orfaos(media_root(), scratch_dir(), time.time(),
                              orphan_age_secs(), scratch_age_secs())
        log(f"boot: db={state_db_path()} recuperados={recuperados} orfaos={orfaos}")
    except Exception as exc:
        log(f"boot: falha ao abrir fila/limpar orfaos: {exc}")
    threading.Thread(target=processo_worker, daemon=True).start()
    log(f"translator no ar na port {PORT} | script={SCRIPT} | faixa={NOME} | log={LOG}")
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()


if __name__ == "__main__":
    sys.exit(main())
