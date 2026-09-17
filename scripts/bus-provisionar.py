#!/usr/bin/env python3
"""bus-provisionar.py — aplica a topologia do hub (webhook-bus) a partir do JSON.

A tabela NAO mora mais aqui: ela vive em `scripts/rotas.json`, o MESMO arquivo que
o hub le como `--rotas`. Secoes:

    topicos:       topico -> { descricao, assinantes[] }   (o que este script cria)
    produtores:    produtor -> { seletor, rotas, campos }  (o roteamento do /ingest)
    topico_padrao: destino dos eventos sem rota

Cada assinante: { nome, tipo: webhook|comando, url | comando, timeout_ms?,
max_tentativas?, backoff_ms? }.

Idempotente: cria o que falta e pula o que ja existe (casando por nome DENTRO do
topico). Os TOPICOS existem antes de qualquer produtor publicar (topico inexistente
-> HTTP 404 e o evento se perde, porque o produtor e fire-and-forget).

O mesmo comando `jellyfin-refresh` assina midia.importada, serie.removida e
arquivo.removido; ele decide pelo campo `evento` do JSON — o fan-out e do hub.

Uso (repo root):  python3 scripts/bus-provisionar.py
Env: BUS_URL (default http://bus:8095) — entre containers o nome e `bus`.
     ROTAS_JSON (default scripts/rotas.json).
"""
import json
import os
import urllib.request
from typing import Any
from urllib.error import HTTPError, URLError

BUS = os.environ.get("BUS_URL", "http://bus:8095").rstrip("/")

# A topologia mora ao lado deste script, no rotas.json — o mesmo arquivo que o hub
# le como --rotas (secao `topicos`). O fluxo inteiro fica descrito por um arquivo
# so, e nao por codigo.
ROTAS_JSON = os.environ.get(
    "ROTAS_JSON",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "rotas.json"))


def carregar_tabela(caminho: str = ROTAS_JSON) -> list[dict]:
    """Le a secao `topicos` do JSON, no formato que o main consome."""
    if not os.path.exists(caminho):
        raise SystemExit(f"tabela de rotas nao encontrada: {caminho}")
    with open(caminho, encoding="utf-8") as fh:
        cfg = json.load(fh)
    topicos = cfg.get("topicos") or {}
    if not topicos:
        raise SystemExit(f"{caminho}: secao 'topicos' vazia ou ausente")
    return [{"nome": nome, **corpo, "assinantes": corpo.get("assinantes") or []}
            for nome, corpo in topicos.items()]


def api(method: str, path: str, body: Any = None) -> tuple[int, Any]:
    """Retorna (status, json|None). Levanta URLError se o bus nao responder."""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        f"{BUS}{path}", data=data, method=method,
        headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else None
    except HTTPError as e:
        return e.code, e.read().decode()[:200]


def main() -> None:
    try:
        s, topicos = api("GET", "/topicos")
    except URLError as exc:
        raise SystemExit(f"bus em {BUS} nao respondeu: {exc}")
    if s != 200 or not isinstance(topicos, list):
        raise SystemExit(f"GET /topicos -> HTTP {s}: {topicos}")

    existentes = {t.get("nome"): t for t in topicos}
    criados = 0
    for topico in carregar_tabela():
        nome = topico["nome"]
        atual = existentes.get(nome)
        if atual is None:
            s, j = api("POST", "/topicos",
                       {"nome": nome, "descricao": topico["descricao"]})
            if s != 201:
                print(f"  topico {nome}: FALHOU HTTP {s} {j}")
                continue
            print(f"  topico {nome}: criado "
                  f"(id={j.get('id') if isinstance(j, dict) else '?'})")
            criados += 1
            atual = {"assinantes": []}
        else:
            print(f"  topico {nome}: ja existe")

        nomes = {a.get("nome") for a in (atual.get("assinantes") or [])}
        for assinante in topico["assinantes"]:
            if assinante["nome"] in nomes:
                print(f"    assinante {assinante['nome']} ({assinante['tipo']}): ja existe")
                continue
            s, j = api("POST", f"/topicos/{nome}/assinantes", assinante)
            if s == 201:
                print(f"    assinante {assinante['nome']} ({assinante['tipo']}): criado "
                      f"(id={j.get('id') if isinstance(j, dict) else '?'})")
                criados += 1
            else:
                print(f"    assinante {assinante['nome']}: FALHOU HTTP {s} {j}")

    print(f"== bus-provisionar: topologia pronta em {BUS} ({criados} criado(s)) ==")


if __name__ == "__main__":
    main()
