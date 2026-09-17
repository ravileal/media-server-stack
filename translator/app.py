#!/usr/bin/env python3
"""translator — serviço da stack que translate subtitle embutida EN->PT-BR (Argos pb).

Uso (o script do Sonarr chama isso no event de import):
    POST /translate?path=/animes/<series>/<episode>.mkv   -> 202 imediato, processa em background
    POST /events                                        -> 202 imediato, event JSON do webhook-bus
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
from urllib.parse import urlencode, urlparse, parse_qs

SCRIPT = os.environ.get("TRADUZ_EP", "/app/translate-episode.sh")
NOME = os.environ.get("TRADUZ_NOME", "PT-BR")
PORT = int(os.environ.get("PORT", "8080"))
LOG = os.environ.get("TRADUZ_LOG", "/var/log/translator.log")
BUS = os.environ.get("BUS_URL", "http://bus:8095").rstrip("/")

queue: "queue.Queue[str]" = queue.Queue()
_lock = threading.Lock()
_pendentes: set[str] = set()   # caminhos ainda na queue (protecao contra duplicado)
stats = {"recebidos": 0, "ok": 0, "pulados": 0, "falhas": 0}


def enfileira(arq: str, dedup: bool = False) -> bool:
    """Enfileira para translation. Com dedup=True ignora path que ja esta na queue.

    Unica rotina de enfileiramento: usada pelo GET/POST /translate e pelo POST /events.
    """
    with _lock:
        if dedup and arq in _pendentes:
            return False
        _pendentes.add(arq)
        stats["recebidos"] += 1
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
    """Roda o translate-episode.sh. Devolve 'ok', 'pulado:...' ou 'failure:...'."""
    try:
        r = subprocess.run(["/bin/bash", SCRIPT, arq, "--name", NOME],
                           capture_output=True, text=True, timeout=1800)
    except subprocess.TimeoutExpired:
        return "failure:timeout"
    output = (r.stdout or "") + (r.stderr or "")
    if r.returncode == 0:
        return "ok"
    cauda = " | ".join((output.strip().splitlines() or [""])[-2:])
    if r.returncode == 2:
        return f"pulado:{cauda or 'ja existe faixa'}"
    return f"failure:rc={r.returncode} :: {cauda}"[:500]


def alerta(titulo: str, corpo: str, tipo: str = "failure") -> None:
    """Avisa o hub de notificação (Apprise) quando uma tradução failure.

    Opt-in: sem APPRISE_NOTIFY_URL (ex.: http://apprise:8000/notify/media) nada acontece
    — o comportamento padrão do serviço fica intacto. Alerta nunca derruba a tradução.
    """
    url = os.environ.get("APPRISE_NOTIFY_URL", "").strip()
    if not url:
        return
    try:
        data = urlencode({"title": titulo, "body": corpo[:1200], "type": tipo}).encode()
        with urllib.request.urlopen(urllib.request.Request(url, data=data), timeout=8) as r:
            log(f"ALERTA enviado (HTTP {r.status}, type={tipo}) {titulo}")
    except Exception as exc:  # nunca propaga
        log(f"alerta nao enviado: {exc}")


def publica_status(file: str, status: str, motivo: str, segundos: float) -> None:
    """Publica o resultado da translation em `subtitle.status` (fire-and-forget).

    Nunca pode derrubar a translation: qualquer error (bus fora do ar, topic
    missing) vira so uma line no log. Sem listener/servidor new — e um
    POST de output no hub.
    """
    corpo = json.dumps({
        "fonte": "translator", "event": "translation", "status": status,
        "file": file, "motivo": motivo, "segundos": round(segundos, 1),
    }).encode()
    try:
        with urllib.request.urlopen(urllib.request.Request(
                f"{BUS}/events/subtitle.status", data=corpo, method="POST",
                headers={"Content-Type": "application/json"}), timeout=8) as r:
            log(f"STATUS publicado (HTTP {r.status}) {status} {file}")
    except Exception as exc:  # nunca propaga
        log(f"status nao publicado: {exc}")


def processo_worker() -> None:
    while True:
        arq = queue.get()
        try:
            if not os.path.isfile(arq):
                log(f"PULADO  (file nao existe)  {arq}")
                with _lock:
                    stats["pulados"] += 1
                continue
            langs = langs_subtitle(arq)
            if any(re.fullmatch(r"(por|pt|pt-br|pt_br|pob|pb)", l) for l in langs):
                log(f"PULADO  (ja tem PT: {','.join(langs)})  {arq}")
                with _lock:
                    stats["pulados"] += 1
                continue
            if not any(l == "eng" for l in langs):
                log(f"PULADO  (sem subtitle EN: {','.join(langs) or 'nenhuma'})  {arq}")
                with _lock:
                    stats["pulados"] += 1
                continue
            t0 = time.time()
            log(f"TRADUZINDO  {arq}")
            res = traduzir(arq)
            dt = time.time() - t0
            key = "ok" if res == "ok" else ("pulados" if res.startswith("pulado") else "falhas")
            with _lock:
                stats[key] += 1
            log(f"{res.upper()}  ({dt:.0f}s)  {arq}")
            if res == "ok":
                publica_status(arq, "ok", "", dt)
            elif res.startswith("failure"):
                publica_status(arq, "failure", res, dt)
            if res.startswith("failure"):
                alerta(f"PT-BR subs: failure ao traduzir {os.path.basename(arq)}", res)
        except Exception as exc:  # nunca deixa o worker morrer
            log(f"ERRO inesperado em {arq}: {exc}")
            with _lock:
                stats["falhas"] += 1
        finally:
            with _lock:
                _pendentes.discard(arq)
            queue.task_done()


class Handler(BaseHTTPRequestHandler):
    server_version = "translator"

    def _resp(self, code: int, payload: dict) -> None:
        corpo = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(corpo)))
        self.end_headers()
        self.wfile.write(corpo)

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
        """POST /events — receives o event do webhook-bus e enfileira o campo `path`."""
        path = self._corpo_json().get("path")
        if not isinstance(path, str) or not path.strip():
            return self._resp(400, {"error": "path obrigatorio"})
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
        if route.path == "/events":        # subscriber de topic do webhook-bus (corpo JSON)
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
