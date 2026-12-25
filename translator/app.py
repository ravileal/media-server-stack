#!/usr/bin/env python3
"""translator — executor técnico de tradução de legenda EN->PT-BR (Argos pb).

O estado/fila mora no AniDeck (control plane); este serviço só executa um job batch por vez
sob demanda e devolve o desfecho por callback autenticado:
    POST /jobs  {"job_id","lease_token","path","fingerprint"} -> 202 (ou 409 busy), executa em thread
    POST /cues  {"cues":[{"id","start","end","text"}]}         -> 200 texto traduzido (player, ao vivo)
    GET  /health                                               -> 200 {"status":"ok","busy":bool}

O path é o do ARQUIVO DENTRO DO CONTAINER (ex.: /animes/<series>/<episode>.mkv). O serviço confere
antes de traduzir:
  - já tem trilha por/pt/pt-br -> não faz nada (idempotente)
  - não tem trilha de subtitle inglesa -> não faz nada (caso de OCR, fora de escopo)
  - tem ingles e não tem portugues -> translate e injeta a faixa PT-BR no próprio file
A tradução em si é o script translate-episode.sh (verificação antes de substituir).
"""
import glob
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

NOME = os.environ.get("TRADUZ_NOME", "PT-BR")
PORT = int(os.environ.get("PORT", "8080"))
LOG = os.environ.get("TRADUZ_LOG", "/var/log/translator.log")
# Callback autenticado para o AniDeck (control plane). O token viaja so' no header.
DEFAULT_CALLBACK_URL = "http://anideck:8481/api/v1/events/translation-job"
CALLBACK_DELAYS = (2, 5, 10, 20, 30)   # 1 tentativa + 5 retries
CALLBACK_TIMEOUT_SECS = 10
# Usados para descobrir o `tvdbId` de um arquivo (o trace correlaciona por tvdb, e o caminho do
# .mkv nao carrega esse id). Sem eles, a traducao acontece igual — so' o status sai sem ancora.
SONARR_URL = os.environ.get("SONARR_URL", "http://sonarr:8989")
SONARR_API_KEY = os.environ.get("SONARR_API_KEY", "")

SCRATCH_MIN_BYTES = 256 * 1024 * 1024
MUX_EXTRA_BYTES = 100 * 1024 * 1024
DEFAULT_TIMEOUT_SECS = 1800


@dataclass
class Outcome:
    """Resultado normalizado de uma tentativa de traducao."""
    kind: str                 # ok | skipped | deferred | failure
    reason: str = ""
    detail: str = ""
    fallback: str = ""
    seconds: float = 0.0


def scratch_dir() -> str:
    return os.environ.get("TRANSLATOR_SCRATCH_DIR") or "/work"


def media_root() -> str:
    return os.environ.get("TRANSLATOR_MEDIA_ROOT") or "/animes"


def orphan_age_secs() -> int:
    return int(os.environ.get("TRANSLATOR_ORPHAN_AGE_SECS") or "21600")


def scratch_age_secs() -> int:
    return int(os.environ.get("TRANSLATOR_SCRATCH_AGE_SECS") or "86400")


def script_path() -> str:
    return (os.environ.get("TRANSLATE_SCRIPT")
            or os.environ.get("TRADUZ_EP")
            or "/app/translate-episode.sh")


def timeout_secs() -> float:
    try:
        value = float(os.environ.get("TRANSLATOR_TIMEOUT") or DEFAULT_TIMEOUT_SECS)
    except (TypeError, ValueError):
        return float(DEFAULT_TIMEOUT_SECS)
    return value if value > 0 else float(DEFAULT_TIMEOUT_SECS)


def callback_url() -> str:
    return (os.environ.get("ANIDECK_CALLBACK_URL")
            or DEFAULT_CALLBACK_URL).strip()


def job_token() -> str:
    return os.environ.get("TRANSLATION_JOB_TOKEN", "")


class ExecutorState:
    """Estado em memoria do executor: um unico job batch ativo por vez."""

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.busy = False
        self.job_id = ""
        self.lease_token = ""
        self.started_at = 0.0

    def try_acquire(self, job: dict) -> bool:
        with self.lock:
            if self.busy:
                return False
            self.busy = True
            self.job_id = str(job.get("job_id") or "")
            self.lease_token = str(job.get("lease_token") or "")
            self.started_at = time.time()
            return True

    def release(self) -> None:
        with self.lock:
            self.busy = False
            self.job_id = ""
            self.lease_token = ""
            self.started_at = 0.0

    def is_busy(self) -> bool:
        with self.lock:
            return self.busy


ESTADO = ExecutorState()
PARAR = False
_SERVER = None
_PROC = None
_PROC_LOCK = threading.Lock()

# Flag cooperativa `.live-active` para o batch subprocesso (translate-episode.sh) ceder a vez
# ao live entre cues. O handler /cues cria/renova enquanto atende; o script checa antes de
# cada cue. A renovacao (heartbeat) evita que um live longo seja visto como flag obsoleta.
LIVE_FLAG_HEARTBEAT_SECS = 1.0
_LIVE_FLAG_LOCK = threading.Lock()
_LIVE_FLAG_REF = 0
_LIVE_FLAG_STOP: "threading.Event | None" = None
_LIVE_FLAG_THREAD: "threading.Thread | None" = None


def _cue_gate():
    helper_dir = os.path.dirname(os.path.abspath(__file__))
    if helper_dir not in sys.path:
        sys.path.insert(0, helper_dir)
    import cue_gate  # type: ignore
    return cue_gate


def _touch_live_flag() -> None:
    path = _cue_gate().flag_path()
    try:
        parent = os.path.dirname(path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        with open(path, "a", encoding="utf-8"):
            pass
        os.utime(path, None)
    except OSError as exc:
        log(f"live flag: falha ao atualizar {path}: {exc}")


def _heartbeat_live_flag(stop: threading.Event) -> None:
    while not stop.wait(LIVE_FLAG_HEARTBEAT_SECS):
        with _LIVE_FLAG_LOCK:
            if stop.is_set() or _LIVE_FLAG_REF <= 0:
                return
            _touch_live_flag()


def entra_live_flag() -> None:
    """Marca o inicio de um request live (refcount: so' cria/remove na borda 0<->1)."""
    global _LIVE_FLAG_REF, _LIVE_FLAG_STOP, _LIVE_FLAG_THREAD
    with _LIVE_FLAG_LOCK:
        _LIVE_FLAG_REF += 1
        if _LIVE_FLAG_REF == 1:
            _touch_live_flag()
            stop = threading.Event()
            _LIVE_FLAG_STOP = stop
            t = threading.Thread(target=_heartbeat_live_flag, args=(stop,), daemon=True)
            _LIVE_FLAG_THREAD = t
            t.start()


def sai_live_flag() -> None:
    """Marca o fim de um request live; remove a flag quando o ultimo sai."""
    global _LIVE_FLAG_REF, _LIVE_FLAG_STOP, _LIVE_FLAG_THREAD
    with _LIVE_FLAG_LOCK:
        if _LIVE_FLAG_REF > 0:
            _LIVE_FLAG_REF -= 1
        if _LIVE_FLAG_REF == 0:
            stop = _LIVE_FLAG_STOP
            _LIVE_FLAG_STOP = None
            _LIVE_FLAG_THREAD = None
            if stop is not None:
                stop.set()
            try:
                os.remove(_cue_gate().flag_path())
            except OSError:
                pass


def _set_proc(proc) -> None:
    global _PROC
    with _PROC_LOCK:
        _PROC = proc


def _get_proc():
    with _PROC_LOCK:
        return _PROC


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
    """Roda o translate-episode.sh e mapeia o rc para Outcome (sem publicar nada).

    O script imprime `PROGRESSO <feitos>/<total>`; o percentual fica so' no log local (o
    `translating` e' publicado pelo AniDeck no dispatch, e o desfecho volta por callback).
    """
    env = os.environ.copy()
    env.setdefault("TRANSLATOR_SCRATCH_DIR", scratch_dir())
    try:
        p = subprocess.Popen(["/bin/bash", script_path(), arq, "--name", NOME],
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             text=True, bufsize=1, env=env)
    except OSError as exc:
        return Outcome("failure", "unexpected", detail=f"spawn: {exc}"[:400])
    _set_proc(p)
    try:
        try:
            output, _ = p.communicate(timeout=timeout_secs())
            rc = p.returncode
        except subprocess.TimeoutExpired:
            try:
                p.kill()
            except Exception:
                pass
            try:
                p.communicate(timeout=5)
            except Exception:
                pass
            return Outcome("failure", "timeout", detail="timeout")
    finally:
        _set_proc(None)
    output = output or ""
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


def normaliza_outcome(outcome: Outcome) -> "tuple[str, str]":
    """Mapeia Outcome para (status, reason) do callback (ponto unico da decisao)."""
    kind = outcome.kind
    reason = outcome.reason or ""
    if kind == "ok":
        pub_reason = outcome.fallback or (
            reason if reason.startswith("fallback_lines=") else "")
        return "ok", pub_reason
    if kind == "skipped":
        return "skipped", reason
    if kind == "deferred" and reason == "no_space":
        return "deferred", "no_space"
    fail_reason = reason if kind == "failure" else (reason or "unexpected")
    return "failure", fail_reason or "unexpected"


def callback_payload(job: dict, outcome: Outcome, seconds: float, tvdb_id) -> dict:
    status, reason = normaliza_outcome(outcome)
    return {
        "job_id": job.get("job_id"),
        "lease_token": job.get("lease_token"),
        "status": status,
        "reason": reason,
        "seconds": round(seconds, 1),
        "tvdb_id": tvdb_id,
    }


def envia_callback(job: dict, outcome: Outcome, seconds: float) -> bool:
    """Envia o desfecho ao AniDeck com retry; nunca loga o token."""
    arq = str(job.get("path") or "")
    tvdb = tvdb_do_caminho(arq)
    payload = callback_payload(job, outcome, seconds, tvdb)
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    url = callback_url()
    token = job_token()
    delays = CALLBACK_DELAYS
    max_attempts = len(delays) + 1
    for attempt in range(1, max_attempts + 1):
        req = urllib.request.Request(
            url, data=body, method="POST",
            headers={"Content-Type": "application/json",
                     "X-Translation-Token": token})
        retryable = False
        try:
            with urllib.request.urlopen(req, timeout=CALLBACK_TIMEOUT_SECS) as r:
                log(f"CALLBACK ok (HTTP {r.status}) job={payload['job_id']} "
                    f"status={payload['status']} {payload['reason']}")
                return True
        except urllib.error.HTTPError as exc:
            code = int(exc.code)
            retryable = 500 <= code < 600
            try:
                exc.close()
            except Exception:
                pass
            log(f"callback falhou (HTTP {code}) job={payload['job_id']} "
                f"tentativa {attempt}/{max_attempts}")
        except Exception as exc:
            retryable = True
            log(f"callback falhou ({type(exc).__name__}) job={payload['job_id']} "
                f"tentativa {attempt}/{max_attempts}")
        if not retryable:
            return False
        if attempt < max_attempts:
            time.sleep(delays[attempt - 1])
    log(f"callback esgotou tentativas job={payload['job_id']}")
    return False


def executa_job(job: dict) -> None:
    """Executa um job batch e devolve o desfecho por callback; libera busy no finally."""
    arq = str(job.get("path") or "")
    t0 = time.time()
    try:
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
        except Exception as exc:
            log(f"ERRO inesperado em {arq}: {exc}")
            outcome = Outcome("failure", "unexpected", detail=str(exc))
        dt = time.time() - t0
        status, reason = normaliza_outcome(outcome)
        log(f"{status.upper()}  ({dt:.0f}s)  {arq}  {reason}")
        envia_callback(job, outcome, dt)
    except Exception as exc:
        log(f"ERRO no job {arq}: {exc}")
    finally:
        ESTADO.release()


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


class PrioridadeModelo:
    """Lock do modelo com prioridade para o caminho ao vivo (`/cues`) sobre o batch.

    O batch adquire/release POR CUE (ou lote curto) e solta entre cues; o live espera apenas
    enquanto um cue batch esta' em andamento e entra na frente da proxima aquisicao batch.
    O batch so' adquire quando nao ha' live esperando nem live ativo, entao dois requests
    live simultaneos nao sao atravessados por um cue batch.
    """

    def __init__(self) -> None:
        self._cond = threading.Condition()
        self._batch = False
        self._live_waiting = 0
        self._live_active = 0

    def acquire_live(self) -> None:
        with self._cond:
            self._live_waiting += 1
            try:
                while self._batch:
                    self._cond.wait()
                self._live_active += 1
            finally:
                self._live_waiting -= 1

    def acquire_batch(self) -> None:
        with self._cond:
            while self._batch or self._live_waiting > 0 or self._live_active > 0:
                self._cond.wait()
            self._batch = True

    def release(self) -> None:
        with self._cond:
            if self._batch:
                self._batch = False
            elif self._live_active > 0:
                self._live_active -= 1
            self._cond.notify_all()


# Lock global do modelo: `/cues` usa acquire_live por request; o batch usa acquire_batch por cue.
PRIORIDADE = PrioridadeModelo()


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


def _traduz_texto_sem_lock(texto: str, fn=traduz_argos) -> str:
    """Texto de UM cue -> texto traduzido (sem tocar no lock do modelo)."""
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


def traduz_texto(texto: str, fn=traduz_argos, lock: "PrioridadeModelo | None" = None,
                 modo: "str | None" = None) -> str:
    """Texto de UM cue -> texto traduzido.

    Preserva `<i>`/`<b>` (traduzindo SO' o que esta' entre as tags, como o player faz) e as
    quebras de linha do cue: o player desenha uma linha por quebra, entao juntar tudo numa linha
    so' mudaria o desenho. Quem traduz de verdade e' a `fn` recebida; com `lock`/`modo`
    (`live`|`batch`) a chamada adquire o lock de prioridade do modelo e sempre o solta no finally.
    """
    if lock is None or modo not in ("live", "batch"):
        return _traduz_texto_sem_lock(texto, fn)
    if modo == "live":
        lock.acquire_live()
    else:
        lock.acquire_batch()
    try:
        return _traduz_texto_sem_lock(texto, fn)
    finally:
        lock.release()


def _traduz_cues_sem_lock(cues: list, fn=traduz_argos) -> list:
    out = []
    for cue in cues:
        texto = cue.get("text") or ""
        out.append({
            "id": cue.get("id"),
            "start": cue.get("start"),
            "end": cue.get("end"),
            "text": _traduz_texto_sem_lock(texto, fn) if texto.strip() else texto,
        })
    return out


def traduz_cues(cues: list, fn=traduz_argos, lock: "PrioridadeModelo | None" = None,
                modo: "str | None" = None) -> list:
    """Traduz a lista de cues preservando id/start/end e a ORDEM (contrato do player).

    No modo `batch` o lock e' adquirido/solto POR CUE (cedendo a vez ao live entre cues); no
    modo `live` o lock e' adquirido uma vez por request, preservando a ordem dos cues.
    """
    if lock is None or modo not in ("live", "batch"):
        return _traduz_cues_sem_lock(cues, fn)
    if modo == "live":
        lock.acquire_live()
        try:
            return _traduz_cues_sem_lock(cues, fn)
        finally:
            lock.release()
    out = []
    for cue in cues:
        texto = cue.get("text") or ""
        if texto.strip():
            lock.acquire_batch()
            try:
                traduzido = _traduz_texto_sem_lock(texto, fn)
            finally:
                lock.release()
        else:
            traduzido = texto
        out.append({
            "id": cue.get("id"),
            "start": cue.get("start"),
            "end": cue.get("end"),
            "text": traduzido,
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

    def _jobs(self) -> None:
        """POST /jobs — recebe um job batch do AniDeck e executa em thread (um por vez)."""
        if PARAR:
            return self._resp(503, {"error": "shutting down"})
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except (TypeError, ValueError):
            return self._resp(400, {"error": "content-length invalido"})
        if n < 0:
            return self._resp(400, {"error": "content-length invalido"})
        try:
            raw = self.rfile.read(n) if n else b"{}"
            data = json.loads(raw or b"{}")
        except (ValueError, OSError):
            return self._resp(400, {"error": "json invalido"})
        if not isinstance(data, dict):
            return self._resp(400, {"error": "json invalido"})
        job_id = data.get("job_id")
        lease_token = data.get("lease_token")
        path = data.get("path")
        fingerprint = data.get("fingerprint", "")
        if not isinstance(job_id, str) or not job_id.strip():
            return self._resp(400, {"error": "job_id required"})
        if not isinstance(lease_token, str) or not lease_token.strip():
            return self._resp(400, {"error": "lease_token required"})
        if not isinstance(path, str) or not path.startswith("/"):
            return self._resp(400, {"error": "path must be absolute"})
        if not isinstance(fingerprint, str):
            return self._resp(400, {"error": "fingerprint must be string"})
        job = {"job_id": job_id, "lease_token": lease_token,
               "path": path, "fingerprint": fingerprint}
        if not ESTADO.try_acquire(job):
            return self._resp(409, {"error": "busy"})
        log(f"JOB aceito  {job_id}  {path}")
        try:
            threading.Thread(target=executa_job, args=(job,), daemon=True).start()
        except Exception as exc:
            ESTADO.release()
            log(f"ERRO ao iniciar job {job_id}: {exc}")
            return self._resp(500, {"error": "spawn_failed"})
        self._resp(202, {"accepted": True, "job_id": job_id})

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
        # Live adquire por request: espera no maximo o cue batch em andamento, nunca o job todo.
        # A flag `.live-active` avisa o batch subprocesso para pausar entre cues; sai sempre
        # no finally (inclusive em 502/503) e o heartbeat renova o mtime enquanto traduz.
        entra_live_flag()
        try:
            PRIORIDADE.acquire_live()
            try:
                traduzidos = traduz_cues(cues, TRADUZ)
            except ModeloIndisponivel as exc:
                log(f"/cues 503: {exc}")
                return self._resp(503, {"error": "model_not_loaded"}, cors=True)
            except Exception as exc:      # traducao quebrou: o player mantem a legenda original
                log(f"/cues 502: {type(exc).__name__}: {exc}")
                return self._resp(502, {"error": "translate_failed"}, cors=True)
            finally:
                PRIORIDADE.release()
        finally:
            sai_live_flag()
        self._resp(200, {"cues": traduzidos, "model": MODELO_NOME}, cors=True)

    def do_OPTIONS(self) -> None:
        route = urlparse(self.path)
        if route.path == "/cues":     # preflight do CORS
            return self._resp(204, {}, cors=True)
        self._resp(404, {"error": "route desconhecida"})

    def do_GET(self) -> None:
        route = urlparse(self.path)
        if route.path == "/health":
            self._resp(200, {"status": "ok", "busy": ESTADO.is_busy()})
        else:
            self._resp(404, {"error": "use /health, POST /jobs ou POST /cues"})

    def do_POST(self) -> None:
        route = urlparse(self.path)
        if route.path == "/jobs":          # job batch do AniDeck (control plane)
            return self._jobs()
        if route.path == "/cues":          # traducao texto->texto (player, ao vivo)
            return self._cues()
        self._resp(404, {"error": "route desconhecida"})

    def log_message(self, format: str, *args) -> None:  # log do http.server -> nosso log
        log(f"http {self.address_string()} {format % args}")


def _encaminha_sinal(signum, _frame=None) -> None:
    """SIGTERM/SIGINT: encaminha ao script em execucao e nao aceita novo job."""
    global PARAR
    PARAR = True
    proc = _get_proc()
    if proc is not None and proc.poll() is None:
        try:
            proc.send_signal(signum)
        except Exception:
            pass
    srv = _SERVER
    if srv is not None:
        def _shutdown_when_idle():
            deadline = time.time() + 5
            while _get_proc() is not None and time.time() < deadline:
                time.sleep(0.05)
            srv.shutdown()
        threading.Thread(target=_shutdown_when_idle, daemon=True).start()


def main() -> None:
    global _SERVER
    try:
        orfaos = limpa_orfaos(media_root(), scratch_dir(), time.time(),
                              orphan_age_secs(), scratch_age_secs())
        log(f"boot: orfaos={orfaos}")
    except Exception as exc:
        log(f"boot: falha ao limpar orfaos: {exc}")
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    _SERVER = srv
    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            signal.signal(sig, _encaminha_sinal)
        except (ValueError, OSError):
            pass
    log(f"translator no ar na port {PORT} | script={script_path()} | faixa={NOME} | log={LOG}")
    try:
        srv.serve_forever()
    finally:
        srv.server_close()
        _SERVER = None


if __name__ == "__main__":
    sys.exit(main())
