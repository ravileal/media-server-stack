#!/usr/bin/env python3
"""ptbr-subs — serviço da stack que traduz legenda embutida EN->PT-BR (Argos pb).

Uso (o script do Sonarr chama isso no evento de import):
    POST /translate?path=/animes/<serie>/<episodio>.mkv   -> 202 imediato, processa em background
    GET  /health                                          -> 200 {"status":"ok","fila":N}

O caminho é o do ARQUIVO DENTRO DO CONTAINER (o Sonarr manda sonarr_episodefile_path,
que já vem como /animes/...). O serviço confere antes de traduzir:
  - já tem trilha por/pt/pt-br -> não faz nada (idempotente)
  - não tem trilha de legenda inglesa -> não faz nada (caso de OCR, fora de escopo)
  - tem ingles e não tem portugues -> traduz e injeta a faixa PT-BR no próprio arquivo
A tradução em si é o script traduz-ep.sh (testado: ~16s por episódio, verificação antes de substituir).
"""
import json
import os
import queue
import re
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

SCRIPT = os.environ.get("TRADUZ_EP", "/app/traduz-ep.sh")
NOME = os.environ.get("TRADUZ_NOME", "PT-BR")
PORTA = int(os.environ.get("PORT", "8080"))
LOG = os.environ.get("TRADUZ_LOG", "/var/log/ptbr-subs.log")

fila: "queue.Queue[str]" = queue.Queue()
_lock = threading.Lock()
stats = {"recebidos": 0, "ok": 0, "pulados": 0, "falhas": 0}


def log(msg: str) -> None:
    linha = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}"
    print(linha, flush=True)
    try:
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(linha + "\n")
    except OSError:
        pass


def langs_legenda(arq: str) -> list[str]:
    """Idiomas das trilhas de legenda do arquivo (via ffprobe)."""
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
    """Roda o traduz-ep.sh. Devolve 'ok', 'pulado:...' ou 'falha:...'."""
    try:
        r = subprocess.run(["/bin/bash", SCRIPT, arq, "--nome", NOME],
                           capture_output=True, text=True, timeout=1800)
    except subprocess.TimeoutExpired:
        return "falha:timeout"
    saida = (r.stdout or "") + (r.stderr or "")
    if r.returncode == 0:
        return "ok"
    cauda = " | ".join((saida.strip().splitlines() or [""])[-2:])
    if r.returncode == 2:
        return f"pulado:{cauda or 'ja existe faixa'}"
    return f"falha:rc={r.returncode} :: {cauda}"[:500]


def processo_worker() -> None:
    while True:
        arq = fila.get()
        try:
            if not os.path.isfile(arq):
                log(f"PULADO  (arquivo nao existe)  {arq}")
                with _lock:
                    stats["pulados"] += 1
                continue
            langs = langs_legenda(arq)
            if any(re.fullmatch(r"(por|pt|pt-br|pt_br|pob|pb)", l) for l in langs):
                log(f"PULADO  (ja tem PT: {','.join(langs)})  {arq}")
                with _lock:
                    stats["pulados"] += 1
                continue
            if not any(l == "eng" for l in langs):
                log(f"PULADO  (sem legenda EN: {','.join(langs) or 'nenhuma'})  {arq}")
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
        except Exception as exc:  # nunca deixa o worker morrer
            log(f"ERRO inesperado em {arq}: {exc}")
            with _lock:
                stats["falhas"] += 1
        finally:
            fila.task_done()


class Handler(BaseHTTPRequestHandler):
    server_version = "ptbr-subs"

    def _resp(self, code: int, payload: dict) -> None:
        corpo = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(corpo)))
        self.end_headers()
        self.wfile.write(corpo)

    def _aceita(self, arq: str) -> None:
        """Enfileira a traducao (aceito por GET e por POST — GET permite --data-urlencode)."""
        if not arq.startswith("/"):
            return self._resp(400, {"erro": "informe ?path= com caminho absoluto dentro do container"})
        with _lock:
            stats["recebidos"] += 1
        fila.put(arq)
        log(f"RECEBIDO  {arq}  (fila={fila.qsize()})")
        self._resp(202, {"aceito": arq, "fila": fila.qsize()})

    def do_GET(self) -> None:
        rota = urlparse(self.path)
        if rota.path == "/health":
            self._resp(200, {"status": "ok", "fila": fila.qsize(), **stats})
        elif rota.path == "/stats":
            self._resp(200, {"fila": fila.qsize(), **stats})
        elif rota.path == "/translate":   # aceito tambem por GET: curl -G --data-urlencode "path=..."
            self._aceita((parse_qs(rota.query).get("path") or [""])[0])
        else:
            self._resp(404, {"erro": "use /health, /stats ou /translate?path=<arquivo>"})

    def do_POST(self) -> None:
        rota = urlparse(self.path)
        if rota.path != "/translate":
            return self._resp(404, {"erro": "rota desconhecida"})
        self._aceita((parse_qs(rota.query).get("path") or [""])[0])

    def log_message(self, format: str, *args) -> None:  # log do http.server -> nosso log
        log(f"http {self.address_string()} {format % args}")


def main() -> None:
    threading.Thread(target=processo_worker, daemon=True).start()
    log(f"ptbr-subs no ar na porta {PORTA} | script={SCRIPT} | faixa={NOME} | log={LOG}")
    ThreadingHTTPServer(("0.0.0.0", PORTA), Handler).serve_forever()


if __name__ == "__main__":
    sys.exit(main())
