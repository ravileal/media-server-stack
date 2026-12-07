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


def traduzir(arq: str) -> str:
    """Roda o translate-episode.sh publicando o avanco dos blocos como `translating`.

    O script imprime `PROGRESSO <feitos>/<total>` a cada 5% dos blocos. Cada linha vira um
    `subtitle.status` com `status='translating'`, para o trace mostrar que a traducao esta' viva
    enquanto roda; o desfecho continua sendo um evento separado, `ok`/`skipped`/`failure`. O
    percentual NAO vai no payload: o mapa do hub nao tem `progress` (o evento chegaria sem ele) e
    nenhum consumidor o le — ele fica so' no log local, pelo parametro `progress` de `publica_status`.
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
            if any(re.fullmatch(r"(por|pt|pt-br|pt_br|pob|pb)", lang) for lang in langs):
                log(f"PULADO  (ja tem PT: {','.join(langs)})  {arq}")
                with _lock:
                    stats["skipped"] += 1
                # Publica o PULADO tambem: sem isto o trace nao mostra nada deste arquivo, e o
                # silencio e' indistinguivel de "o translator nunca recebeu o evento". Medido:
                # 100% dos releases do e2e caem aqui (trazem `por`), entao o trace de traducao
                # ficava permanentemente vazio sem que houvesse bug na traducao em si.
                publica_status(arq, "skipped", f"ja tem PT: {','.join(langs)}", 0.0)
                continue
            if not any(lang == "eng" for lang in langs):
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
                publica_status(arq, "ok", "", dt)
            elif res.startswith("pulado"):
                # `traduzir` tambem pode pular (ex.: sem faixa EN detectada pelo fluxo do script)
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
            self._resp(200, {"status": "ok", "queue": queue.qsize(), **stats})
        elif route.path == "/stats":
            self._resp(200, {"queue": queue.qsize(), **stats})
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
    threading.Thread(target=processo_worker, daemon=True).start()
    log(f"translator no ar na port {PORT} | script={SCRIPT} | faixa={NOME} | log={LOG}")
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()


if __name__ == "__main__":
    sys.exit(main())
