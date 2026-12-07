#!/usr/bin/env python3
"""Deduplicacao de anuncios entre canais.

O mesmo produto chega por canais diferentes, com texto e link diferentes.
A identidade vem do link resolvido (ID do produto na loja); quando nao ha
link utilizavel, cai para uma assinatura de texto (marca + capacidade +
velocidade + CL). Guarda o menor preco ja visto por produto e trata preco
menor como queda, nao como repeticao.

A persistencia e' adiada: classificar/resolve so mexem nos caches em
memoria e quem grava keys/links e' salvar(), chamado uma vez no fim da
rodada (depois do seen.json). Um timeout no meio do loop nao deixa o
disco meio-avancado — a proxima rodada reprocessa as mesmas mensagens
como se nada tivesse rodado, em vez de suprimir a oferta como repetida.
"""
import json
import os
import re
import subprocess
import time
from datetime import datetime, timezone
from pathlib import Path

BASE = Path(__file__).resolve().parent
DATA_DIR = Path(os.environ.get("EVENT_HUB_DATA_DIR") or os.environ.get("TELEGRAM_MONITOR_DATA_DIR") or BASE / "data")
LINKS = DATA_DIR / "links.json"
KEYS = DATA_DIR / "keys.json"
UA = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
TTL_DIAS = 7

# Medidas citadas no anuncio (1TB, 32GB, 5600MHz, 850W...). Servem de
# assinatura quando a mensagem nao traz link de produto.
MEDIDA = re.compile(r"\b(\d{1,4})\s*(gb|tb|mb|mhz|w|mm|hz)\b", re.I)

MARCA = {
    "kingston": r"kingston|fury|renegade",
    "corsair": r"corsair|vengeance|dominator",
    "teamgroup": r"team\s*group|teamgroup|t-force|tforce|delta|vulcan|expert",
    "xpg": r"\bxpg\b|lancer|gammix",
    "adata": r"adata",
    "crucial": r"crucial|ballistix",
    "gskill": r"g\.?\s*skill|trident|ripjaws|flare",
    "netac": r"netac",
    "hiksemi": r"hiksemi|hiker",
    "risemode": r"rise\s*mode",
    "geil": r"geil|polaris|orion",
    "klevv": r"klevv",
    "lexar": r"lexar|ares",
    "asgard": r"asgard",
    "juhor": r"juhor",
    "kingspec": r"kingspec",
    "hynix": r"hynix|hmt",
    "samsung": r"samsung",
    "mancer": r"mancer",
    "husky": r"husky",
    "keepdata": r"keepdata",
    "fnx": r"\bfnx\b",
    "oxybr": r"oxybr",
    "ktrok": r"ktrok",
}

PADROES = [
    ("amazon", r"/dp/([A-Z0-9]{10})"),
    ("amazon", r"/gp/product/([A-Z0-9]{10})"),
    ("mercadolivre", r"/p/(MLB\d+)"),
    ("mercadolivre", r"MLB-?(\d{6,})"),
    ("aliexpress", r"aliexpress[^/]*/item/(\d+)\.html"),
    ("aliexpress", r"[?&]productId=(\d+)"),
    ("shopee", r"i\.(\d+)\.(\d+)"),
    ("shopee", r"/product/(\d+)/(\d+)"),
    ("kabum", r"kabum\.com\.br/produto/(\d+)"),
    ("terabyte", r"terabyteshop\.com\.br/produto/(\d+)"),
    ("pichau", r"pichau\.com\.br/([a-z0-9\-]{12,})"),
    ("magalu", r"magazineluiza\.com\.br/([a-z0-9\-]{12,})/p/"),
]


def _load(path: Path) -> dict:
    if not path.exists():
        return {}
    try:
        return json.loads(path.read_text())
    except json.JSONDecodeError:
        return {}


def _dump(path: Path, obj: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, ensure_ascii=False))


# Caches em memoria: disco so e' escrito por salvar(), no fim da rodada.
_cache_links: dict | None = None
_cache_keys: dict | None = None


def _links() -> dict:
    global _cache_links
    if _cache_links is None:
        _cache_links = _load(LINKS)
    return _cache_links


def _keys() -> dict:
    global _cache_keys
    if _cache_keys is None:
        _cache_keys = _load(KEYS)
    return _cache_keys


def salvar() -> None:
    """Grava links/keys acumulados nesta rodada (uma vez, no fim dela)."""
    if _cache_keys is not None:
        _dump(KEYS, _cache_keys)
    if _cache_links is not None:
        _dump(LINKS, _cache_links)


def resolve(url: str) -> str:
    """Segue encurtador de afiliado e devolve a URL final, com cache."""
    cache = _links()
    if url in cache:
        return cache[url]
    try:
        r = subprocess.run(
            ["curl", "-sIL", "-m", "15", "-A", UA, "-o", "/dev/null",
             "-w", "%{url_effective}", url],
            capture_output=True, text=True, errors="ignore",
        )
        final = (r.stdout or "").strip() or url
    except Exception:
        final = url
    cache[url] = final
    return final


def url_key(url: str) -> str | None:
    final = resolve(url)
    for loja, padrao in PADROES:
        m = re.search(padrao, final, re.I)
        if not m:
            continue
        partes = [g for g in m.groups() if g]
        return f"{loja}:" + ":".join(partes)
    m = re.match(r"https?://([^/]+)/([^?#]+)", final)
    if m and len(m.group(2)) > 8:
        return f"url:{m.group(1)}/{m.group(2)}"
    return None


def text_key(texto: str, regra: dict | None = None, gb: int | None = None) -> str:
    """Assinatura de texto, usada so quando a mensagem nao tem link utilizavel."""
    regra = regra or {}
    low = texto.lower()
    marcas = regra.get("marcas") or MARCA
    marca = next((k for k, p in marcas.items() if re.search(p, low)), "?")
    nome = regra.get("nome", "?")
    medidas = sorted({f"{n}{u.lower()}" for n, u in MEDIDA.findall(low)})
    if gb:
        return f"txt:{nome}:{marca}:{gb}gb:{'+'.join(medidas) or '?'}"
    return f"txt:{nome}:{marca}:{'+'.join(medidas) or '?'}"


def chave(texto: str, link: str | None, regra: dict | None = None,
          gb: int | None = None) -> str | None:
    if link:
        k = url_key(link)
        if k:
            return k
    return text_key(texto, regra, gb)


def classificar(jkey: str | None, preco: float | None) -> str:
    """Retorna 'novo', 'queda' ou 'repetido', atualizando o banco."""
    if not jkey:
        # Sem identidade confiavel (sem link e sem assinatura): trata como novo.
        return "novo"

    banco = _keys()
    agora = datetime.now(timezone.utc).isoformat(timespec="seconds")
    antigo = banco.get(jkey)

    if antigo:
        try:
            idade = (time.time() - datetime.fromisoformat(antigo["ts"]).timestamp()) / 86400
        except (KeyError, ValueError):
            idade = TTL_DIAS + 1
        if idade < TTL_DIAS:
            pmin = antigo.get("preco_min")
            if preco is not None and pmin is not None and preco < pmin * 0.995:
                antigo["preco_min"] = preco
                antigo["ts"] = agora
                banco[jkey] = antigo
                return "queda"
            return "repetido"

    banco[jkey] = {"preco_min": preco, "ts": agora}
    return "novo"
