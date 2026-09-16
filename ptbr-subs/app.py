#!/usr/bin/env python3
"""ptbr-subs — serviço da stack que traduz legenda embutida EN->PT-BR (Argos pb).

Uso (o script do Sonarr chama isso no evento de import):
    POST /translate?path=/animes/<serie>/<episodio>.mkv   -> 202 imediato, processa em background
    POST /eventos                                        -> 202 imediato, evento JSON do webhook-bus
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
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlencode, urlparse, parse_qs

SCRIPT = os.environ.get("TRADUZ_EP", "/app/traduz-ep.sh")
NOME = os.environ.get("TRADUZ_NOME", "PT-BR")
PORTA = int(os.environ.get("PORT", "8080"))
LOG = os.environ.get("TRADUZ_LOG", "/var/log/ptbr-subs.log")
BUS = os.environ.get("BUS_URL", "http://bus:8095").rstrip("/")

fila: "queue.Queue[str]" = queue.Queue()
_lock = threading.Lock()
_pendentes: set[str] = set()   # caminhos ainda na fila (protecao contra duplicado)
stats = {"recebidos": 0, "ok": 0, "pulados": 0, "falhas": 0}


def enfileira(arq: str, dedup: bool = False) -> bool:
    """Enfileira para traducao. Com dedup=True ignora caminho que ja esta na fila.

    Unica rotina de enfileiramento: usada pelo GET/POST /translate e pelo POST /eventos.
    """
    with _lock:
        if dedup and arq in _pendentes:
            return False
        _pendentes.add(arq)
        stats["recebidos"] += 1
    fila.put(arq)
    log(f"RECEBIDO  {arq}  (fila={fila.qsize()})")
    return True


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


def alerta(titulo: str, corpo: str, tipo: str = "failure") -> None:
    """Avisa o hub de notificação (Apprise) quando uma tradução falha.

    Opt-in: sem APPRISE_NOTIFY_URL (ex.: http://apprise:8000/notify/media) nada acontece
    — o comportamento padrão do serviço fica intacto. Alerta nunca derruba a tradução.
    """
    url = os.environ.get("APPRISE_NOTIFY_URL", "").strip()
    if not url:
        return
    try:
        dados = urlencode({"title": titulo, "body": corpo[:1200], "type": tipo}).encode()
        with urllib.request.urlopen(urllib.request.Request(url, data=dados), timeout=8) as r:
            log(f"ALERTA enviado (HTTP {r.status}, type={tipo}) {titulo}")
    except Exception as exc:  # nunca propaga
        log(f"alerta nao enviado: {exc}")


def publica_status(arquivo: str, status: str, motivo: str, segundos: float) -> None:
    """Publica o resultado da traducao em `legenda.status` (fire-and-forget).

    Nunca pode derrubar a traducao: qualquer erro (bus fora do ar, topico
    inexistente) vira so uma linha no log. Sem listener/servidor novo — e um
    POST de saida no hub.
    """
    corpo = json.dumps({
        "fonte": "ptbr-subs", "evento": "traducao", "status": status,
        "arquivo": arquivo, "motivo": motivo, "segundos": round(segundos, 1),
    }).encode()
    try:
        with urllib.request.urlopen(urllib.request.Request(
                f"{BUS}/eventos/legenda.status", data=corpo, method="POST",
                headers={"Content-Type": "application/json"}), timeout=8) as r:
            log(f"STATUS publicado (HTTP {r.status}) {status} {arquivo}")
    except Exception as exc:  # nunca propaga
        log(f"status nao publicado: {exc}")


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
            if res == "ok":
                publica_status(arq, "ok", "", dt)
            elif res.startswith("falha"):
                publica_status(arq, "falha", res, dt)
            if res.startswith("falha"):
                alerta(f"PT-BR subs: falha ao traduzir {os.path.basename(arq)}", res)
        except Exception as exc:  # nunca deixa o worker morrer
            log(f"ERRO inesperado em {arq}: {exc}")
            with _lock:
                stats["falhas"] += 1
        finally:
            with _lock:
                _pendentes.discard(arq)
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
        enfileira(arq)
        self._resp(202, {"aceito": arq, "fila": fila.qsize()})

    def _corpo_json(self) -> dict:
        try:
            n = int(self.headers.get("Content-Length") or 0)
            dados = json.loads(self.rfile.read(n) or b"{}")
        except (ValueError, TypeError, OSError):
            return {}
        return dados if isinstance(dados, dict) else {}

    def _evento(self) -> None:
        """POST /eventos — recebe o evento do webhook-bus e enfileira o campo `caminho`."""
        caminho = self._corpo_json().get("caminho")
        if not isinstance(caminho, str) or not caminho.strip():
            return self._resp(400, {"erro": "caminho obrigatorio"})
        enfileira(caminho, dedup=True)
        self._resp(202, {"enfileirado": True, "caminho": caminho})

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
        if rota.path == "/eventos":        # assinante de topico do webhook-bus (corpo JSON)
            return self._evento()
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
