#!/usr/bin/env python3
"""translator — serviço da stack que translate subtitle embutida EN->PT-BR (Argos pb).

Uso (o script do Sonarr chama isso no event de import):
    POST /translate?path=/animes/<series>/<episode>.mkv   -> 202 imediato, processa em background
    POST /events                                        -> 202 imediato, event JSON do event-hub
    GET  /health                                          -> 200 {"status":"ok","queue":N}

O path é o do ARQUIVO DENTRO DO CONTAINER (o Sonarr manda sonarr_episodefile_path,
que já vem como /animes/...). O serviço confere antes de traduzir:
  - já tem trilha por/pt/pt-br -> não faz nada (idempotente)
  - não tem trilha de subtitle inglesa -> não faz nada (caso de OCR, fora de escopo)
  - tem ingles e não tem portugues -> translate e injeta a faixa PT-BR no próprio file
A tradução em si é o script translate-episode.sh (testado: ~16s por episódio, verificação antes de substituir).
"""
import json
import os
import queue
import re
import subprocess
import sys
import threading
import time
import urllib.request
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

queue: "queue.Queue[str]" = queue.Queue()
_lock = threading.Lock()
_pendentes: set[str] = set()   # caminhos ainda na queue (protecao contra duplicado)
stats = {"received": 0, "ok": 0, "skipped": 0, "failures": 0}


def enfileira(arq: str, dedup: bool = False) -> bool:
    """Enfileira para translation. Com dedup=True ignora path que ja esta na queue.

    Unica rotina de enfileiramento: usada pelo GET/POST /translate e pelo POST /events.
    """
    with _lock:
        if dedup and arq in _pendentes:
            return False
        _pendentes.add(arq)
        stats["received"] += 1
    queue.put(arq)
    log(f"RECEBIDO  {arq}  (queue={queue.qsize()})")
    return True


def log(msg: str) -> None:
    line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}"
    print(line, flush=True)
    try:
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def langs_subtitle(arq: str) -> list[str]:
    """Idiomas das trilhas de subtitle do file (via ffprobe)."""
    try:
        out = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "s",
             "-show_entries", "stream_tags=language", "-of", "csv=p=0", arq],
            capture_output=True, text=True, timeout=60).stdout
    except (subprocess.SubprocessError, OSError) as exc:
        log(f"ERRO ffprobe {arq}: {exc}")
        return []
    return [l.strip().lower() for l in out.splitlines() if l.strip()]


def traduzir(arq: str) -> str:
    """Roda o translate-episode.sh publicando o avanco dos blocos.

    O script imprime `PROGRESSO <feitos>/<total>` a cada 5% dos blocos. Cada linha vira um
    `subtitle.status` com `status='translating'` e `progress`, que e' o percentual que a fila
    mostra no hover enquanto a traducao roda (T27); o desfecho continua sendo um evento separado,
    `ok`/`skipped`/`failure`. Sem isso a traducao e' uma caixa-preta de minutos.
    """
    try:
        p = subprocess.Popen(["/bin/bash", SCRIPT, arq, "--name", NOME],
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             text=True, bufsize=1)
    except OSError as exc:
        return f"failure:spawn: {exc}"[:500]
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
        rc = p.wait(timeout=1800)
    except subprocess.TimeoutExpired:
        p.kill()
        return "failure:timeout"
    output = "\n".join(linhas)
    if rc == 0:
        return "ok"
    cauda = " | ".join((output.strip().splitlines() or [""])[-2:])
    if rc == 2:
        return f"pulado:{cauda or 'ja existe faixa'}"
    return f"failure:rc={rc} :: {cauda}"[:500]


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
        # 0–100 enquanto `status='translating'`; nulo quando o evento nao mede avanco.
        "progress": progress,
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
            log(f"STATUS publicado (HTTP {r.status}) {status} tvdb={tvdb or '?'} {file}")
    except Exception as exc:  # nunca propaga
        log(f"status nao publicado: {exc}")


def processo_worker() -> None:
    while True:
        arq = queue.get()
        try:
            if not os.path.isfile(arq):
                log(f"PULADO  (file nao existe)  {arq}")
                with _lock:
                    stats["skipped"] += 1
                continue
            langs = langs_subtitle(arq)
            if any(re.fullmatch(r"(por|pt|pt-br|pt_br|pob|pb)", l) for l in langs):
                log(f"PULADO  (ja tem PT: {','.join(langs)})  {arq}")
                with _lock:
                    stats["skipped"] += 1
                # Publica o PULADO tambem: sem isto o trace nao mostra nada deste arquivo, e o
                # silencio e' indistinguivel de "o translator nunca recebeu o evento". Medido:
                # 100% dos releases do e2e caem aqui (trazem `por`), entao o trace de traducao
                # ficava permanentemente vazio sem que houvesse bug na traducao em si.
                publica_status(arq, "skipped", f"ja tem PT: {','.join(langs)}", 0.0)
                continue
            if not any(l == "eng" for l in langs):
                log(f"PULADO  (sem subtitle EN: {','.join(langs) or 'nenhuma'})  {arq}")
                with _lock:
                    stats["skipped"] += 1
                publica_status(arq, "skipped", f"sem subtitle EN: {','.join(langs) or 'nenhuma'}", 0.0)
                continue
            t0 = time.time()
            log(f"TRADUZINDO  {arq}")
            res = traduzir(arq)
            dt = time.time() - t0
            key = "ok" if res == "ok" else ("skipped" if res.startswith("pulado") else "failures")
            with _lock:
                stats[key] += 1
            log(f"{res.upper()}  ({dt:.0f}s)  {arq}")
            if res == "ok":
                publica_status(arq, "ok", "", dt, progress=100)
            elif res.startswith("pulado"):
                # `traduzir` tambem pode pular (ex.: sem faixa EN no nivel do mkvmerge)
                publica_status(arq, "skipped", res, dt)
            elif res.startswith("failure"):
                # A falha ja' vai pro hub nesta linha (`subtitle.status`) e e' la' que a
                # reentrega acontece. O POST direto pro Apprise saiu: `APPRISE_NOTIFY_URL` nunca
                # era definido em lugar nenhum (nem no compose, nem no .env, nem no setup), entao
                # era caminho morto — dava a impressao de existir notificacao sem existir.
                publica_status(arq, "failure", res, dt)
        except Exception as exc:  # nunca deixa o worker morrer
            log(f"ERRO inesperado em {arq}: {exc}")
            with _lock:
                stats["failures"] += 1
        finally:
            with _lock:
                _pendentes.discard(arq)
            queue.task_done()


class Handler(BaseHTTPRequestHandler):
    server_version = "translator"

    def _resp(self, code: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _aceita(self, arq: str) -> None:
        """Enfileira a translation (aceito por GET e por POST — GET permite --data-urlencode)."""
        if not arq.startswith("/"):
            return self._resp(400, {"error": "informe ?path= com path absoluto dentro do container"})
        enfileira(arq)
        self._resp(202, {"aceito": arq, "queue": queue.qsize()})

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

    def do_GET(self) -> None:
        route = urlparse(self.path)
        if route.path == "/health":
            self._resp(200, {"status": "ok", "queue": queue.qsize(), **stats})
        elif route.path == "/stats":
            self._resp(200, {"queue": queue.qsize(), **stats})
        elif route.path == "/translate":   # aceito tambem por GET: curl -G --data-urlencode "path=..."
            self._aceita((parse_qs(route.query).get("path") or [""])[0])
        else:
            self._resp(404, {"error": "use /health, /stats ou /translate?path=<file>"})

    def do_POST(self) -> None:
        route = urlparse(self.path)
        if route.path == "/events":        # subscriber de topic do event-hub (body JSON)
            return self._event()
        if route.path != "/translate":
            return self._resp(404, {"error": "route desconhecida"})
        self._aceita((parse_qs(route.query).get("path") or [""])[0])

    def log_message(self, format: str, *args) -> None:  # log do http.server -> nosso log
        log(f"http {self.address_string()} {format % args}")


def main() -> None:
    threading.Thread(target=processo_worker, daemon=True).start()
    log(f"translator no ar na port {PORT} | script={SCRIPT} | faixa={NOME} | log={LOG}")
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()


if __name__ == "__main__":
    sys.exit(main())
