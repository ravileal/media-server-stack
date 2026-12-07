#!/usr/bin/env python3
"""Monitor de ofertas em canais publicos do Telegram.

Le os canais de channels.txt via preview publico (t.me/s/<canal>), filtra as
mensagens pelas regras de produtos.json e grava o que ainda nao foi visto em
data/matches.jsonl.

Cada item de "produtos" em produtos.json aceita:

    nome       rotulo da regra (entra na notificacao e na dedupe por texto)
    exigir     regex que TODAS precisam casar com o texto da mensagem
    proibir    regex que, se qualquer uma casar, descarta a mensagem
    marcas     {marca: regex} usado so quando a mensagem nao tem link
    preco_max  teto em R$ para o custo total (opcional)
    capacidade (opcional) alvo/soma de capacidade do kit:
               {"alvo_gb": 32, "min_gb": ?, "max_gb": ?}

No bloco "capacidade", kits maiores que o alvo sao aceitos: o custo
comparado com o teto vira a fatia proporcional ao alvo (kit de 64GB para
alvo de 32GB conta como metade do preco, o resto fica para revenda).

Sem produtos.json, vale a regra embutida de RAM DDR5 32GB.
"""
import json
import os
import random
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

from dedupe import chave, classificar, salvar
from notify import send as notify_deal

BASE = Path(__file__).resolve().parent
CHANNELS = BASE / "channels.txt"
CONFIG = BASE / "produtos.json"
# Estado gravavel: no hub, data_dir monta RW em /data e injeta EVENT_HUB_DATA_DIR.
DATA_DIR = Path(os.environ.get("EVENT_HUB_DATA_DIR") or os.environ.get("TELEGRAM_MONITOR_DATA_DIR") or BASE / "data")
STATE = DATA_DIR / "seen.json"
OUT = DATA_DIR / "matches.jsonl"
UA = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")

PRICE = re.compile(r"R\$\s*([\d\.]+)(?:,(\d{2}))?")
URL = re.compile(r"https?://\S+")
# Capacidade total do kit: "32GB", "2x16GB", "4x8GB", "1x32GB" etc.
COMBO = re.compile(r"(\d{1,2})\s*[x×]\s*(\d{1,3})(?:\s*gb)?", re.I)
AVULSO = re.compile(r"\b(\d{1,3})\s*gb\b", re.I)

PROIBIR_PADRAO = (
    r"notebook|notebooks|desktop|all[ -]?in[ -]?one|computador\s+completo|gabinete|"
    r"setup\s+completo|placa\s+de\s+v[ií]deo|\bgddr\d?\b|\bgpu\b|\bmonitor\b|"
    r"console|celular|smartphone|\b(?:gtx|rtx|rx)\s?\d{3,4}\b|"
    r"\b(?:i[3579]|ryzen\s?[3579])[ -]?\d{3,5}\b|"
    r"\b(?:celeron|pentium|athlon)\b|\bssd\s+\d+\s*(?:gb|tb)\b"
)
REGRA_PADRAO = {
    "nome": "ram-ddr5-32gb",
    "exigir": [r"\bddr5\b", r"mem[oó]ria|pente\s+de\s+ram|\bram\b"],
    "proibir": [PROIBIR_PADRAO],
    "capacidade": {"alvo_gb": 32},
}


def carregar_regras() -> list[dict]:
    if not CONFIG.exists():
        return [REGRA_PADRAO]
    try:
        dados = json.loads(CONFIG.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as erro:
        print(f"produtos.json invalido ({erro}); usando regra padrao", file=sys.stderr)
        return [REGRA_PADRAO]
    regras = [r for r in dados.get("produtos", []) if r.get("nome") and r.get("exigir")]
    return regras or [REGRA_PADRAO]


def fetch(channel: str) -> str:
    url = f"https://t.me/s/{channel}"
    r = subprocess.run(
        ["curl", "-sL", "-m", "25", "-A", UA,
         "-H", "Accept-Language: pt-BR,pt;q=0.9", url],
        capture_output=True, text=True, errors="ignore",
    )
    return r.stdout


def parse(html_text: str) -> list[dict]:
    import html as htmllib

    blocks = re.findall(
        r'data-post="([^"]+)".*?<div class="tgme_widget_message_text[^"]*"[^>]*>'
        r"(.*?)</div>\s*<div class=\"tgme_widget_message_footer",
        html_text,
        re.S,
    )
    out = []
    for post, raw in blocks:
        text = re.sub(r"<br\s*/?>", "\n", raw)
        text = re.sub(r"<[^>]+>", "", text)
        text = htmllib.unescape(text).strip()
        out.append({"post": post, "text": text})
    return out


def capacidade_gb(texto: str) -> int | None:
    """Soma a capacidade dos pentes citados (2x16=32, 4x8=32) ou o pente unico."""
    combos = [(int(a), int(b)) for a, b in COMBO.findall(texto)]
    soma = sum(a * b for a, b in combos if a <= 8 and 1 <= b <= 128)
    if soma:
        return soma
    for bruto in AVULSO.findall(texto):
        valor = int(bruto)
        if 4 <= valor <= 128:
            return valor
    return None


def fator_do(regra: dict, texto: str) -> float | None:
    """Quantas vezes o anuncio representa o alvo da regra.

    Kit de 64GB para alvo de 32GB vale 0,5 (metade do kit fica com voce e o
    resto vai para revenda); pente de 8GB vale 4 (precisa de quatro). Retorna
    None quando o anuncio nao serve: avulso que nao divide o alvo (24GB para
    32GB) ou fora dos limites opcionais da regra.
    """
    alvo = regra.get("capacidade")
    if not alvo:
        return None
    gb = capacidade_gb(texto)
    if not gb:
        return None
    meta = int(alvo.get("alvo_gb", 32))
    if gb < meta and meta % gb:
        return None
    if alvo.get("min_gb") and gb < int(alvo["min_gb"]):
        return None
    if alvo.get("max_gb") and gb > int(alvo["max_gb"]):
        return None
    return meta / gb


def casa(regra: dict, texto: str) -> bool:
    if not all(re.search(p, texto, re.I) for p in regra["exigir"]):
        return False
    if any(re.search(p, texto, re.I) for p in regra.get("proibir") or []):
        return False
    if not PRICE.search(texto):
        return False
    if regra.get("capacidade") and fator_do(regra, texto) is None:
        return False
    return True


def resumir(texto: str, limite: int) -> str:
    """Corta o texto sem partir palavra nem URL.

    O corte e feito na ultima fronteira de palavra antes do limite: como um
    link nunca tem espaco dentro, ele sai inteiro ou nao sai.
    """
    texto = re.sub(r"\s+", " ", texto).strip()
    if len(texto) <= limite:
        return texto
    corte = texto[:limite]
    espaco = corte.rfind(" ")
    if espaco <= 0:
        return ""
    return corte[:espaco].rstrip(" ,;:-—") + "…"


# Links de cupom, prime, bot e grupo aparecem junto do link do produto; a
# notificacao deve levar ao anuncio, entao esses contextos sao ignorados e a
# preferencia fica com links de loja conhecida.
IGNORAR = re.compile(
    r"cupom|cupons|resgate|moedas|indique|convite|\bprime\b|gr[aá]tis|"
    r"bot\s+de\s+alertas|t\.me/|grupo|canal|whatsapp",
    re.I,
)
LOJAS = re.compile(
    r"shopee\.com|amazon\.|amzn\.to|mercadolivre\.com|magazineluiza|magalu|"
    r"kabum\.com|terabyteshop|pichau\.com|aliexpress|ali\.|americanas|"
    r"submarino|casasbahia|pontofrio|extra\.com",
    re.I,
)
PRODUTO = re.compile(r"produto|link do|comprar|oferta", re.I)


def escolher_link(texto: str) -> str | None:
    candidatos = [
        (m.group(0), texto[max(0, m.start() - 50):m.start()])
        for m in URL.finditer(texto)
    ]
    if not candidatos:
        return None
    uteis = [(url, ctx) for url, ctx in candidatos if not IGNORAR.search(ctx)]
    for criterio in (lambda u, c: bool(LOJAS.search(u)),
                     lambda u, c: bool(PRODUTO.search(c))):
        for url, ctx in uteis:
            if criterio(url, ctx):
                return url
    return (uteis or candidatos)[0][0]


def price_of(text: str) -> float | None:
    m = PRICE.search(text)
    if not m:
        return None
    inteiro = m.group(1).replace(".", "")
    cent = m.group(2) or "00"
    try:
        return float(f"{inteiro}.{cent}")
    except ValueError:
        return None


def teto_de(regra: dict) -> float | None:
    """Menor valor entre o teto da regra e os limites globais do ambiente."""
    limites = []
    if regra.get("preco_max") is not None:
        try:
            limites.append(float(regra["preco_max"]))
        except (TypeError, ValueError):
            pass
    for nome in ("MAX_PRICE", "RAM_MAX_PRICE"):
        bruto = os.environ.get(nome, "").strip()
        if not bruto:
            continue
        try:
            limites.append(float(bruto))
        except ValueError:
            pass
    return min(limites) if limites else None


def titulo_de(regra: dict, preco: float, gb: int | None,
              total: float | None) -> str:
    if not gb or total is None:
        return f"R$ {preco:.2f}"
    alvo = (regra.get("capacidade") or {}).get("alvo_gb") or 32
    if gb > alvo:
        return f"R$ {preco:.2f} o kit de {gb}GB = R$ {total:.2f} por {alvo}GB"
    if gb < alvo:
        return f"R$ {preco:.2f} cada x {round(alvo / gb)} pecas = R$ {total:.2f} ({alvo}GB)"
    return f"R$ {preco:.2f}"


def main() -> int:
    if not CHANNELS.exists():
        print(f"falta {CHANNELS}", file=sys.stderr)
        return 1

    STATE.parent.mkdir(parents=True, exist_ok=True)
    seen = set(json.loads(STATE.read_text())) if STATE.exists() else set()
    canais = [l.strip().split("#")[0].strip()
              for l in CHANNELS.read_text().splitlines()]
    canais = [c for c in canais if c]
    regras = carregar_regras()

    novos = []
    for i, canal in enumerate(canais):
        if i:
            time.sleep(random.uniform(1.0, 2.0))
        for msg in parse(fetch(canal)):
            if msg["post"] in seen:
                continue
            seen.add(msg["post"])
            regra = next((r for r in regras if casa(r, msg["text"])), None)
            if not regra:
                continue
            plano = re.sub(r"\s+", " ", msg["text"])
            link = escolher_link(msg["text"]) or f"https://t.me/{msg['post']}"
            preco = price_of(msg["text"])
            capacidade = capacidade_gb(msg["text"]) if regra.get("capacidade") else None
            fator = fator_do(regra, msg["text"])
            total = round(preco * fator, 2) if preco and fator else None
            estado = classificar(chave(msg["text"], link, regra, capacidade), preco)
            if estado == "repetido":
                continue
            novos.append({
                "ts": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                "canal": canal,
                "post": msg["post"],
                "regra": regra["nome"],
                "preco": preco,
                "capacidade": capacidade,
                "custo32": total,
                "link": link,
                "estado": estado,
                "texto": resumir(plano, 400),
            })

    STATE.write_text(json.dumps(sorted(seen)))
    # Dedupe so persiste depois do seen: um kill entre os dois deixa o
    # disco no estado anterior (a proxima rodada reprocessa), nunca com
    # keys avancadas e seen velho suprimindo a oferta.
    salvar()
    if novos:
        with OUT.open("a") as fh:
            for n in novos:
                fh.write(json.dumps(n, ensure_ascii=False) + "\n")
        for n in novos:
            preco = f"R$ {n['preco']:.2f}" if n["preco"] else "sem preco"
            print(f"[{n['canal']}] {n['regra']} {preco} -> {n['link']}")
            print(f"    {resumir(n['texto'], 160)}")
        # "Promo legal": primeira oferta ou queda de preco (dedupe de 7 dias),
        # respeitando o teto da regra e os limites globais (R$).
        for n in novos:
            if n["estado"] not in ("novo", "queda"):
                continue
            regra = next(r for r in regras if r["nome"] == n["regra"])
            teto = teto_de(regra)
            comparavel = n.get("custo32") or n.get("preco")
            if teto is not None and (comparavel is None or comparavel > teto):
                continue
            titulo = titulo_de(regra, n["preco"], n.get("capacidade"), n.get("custo32"))
            if notify_deal(f"[{n['canal']}] {titulo}\n{resumir(n['texto'], 220)}\n{n['link']}"):
                print("    aviso: enviado")
    else:
        print("nada novo")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
