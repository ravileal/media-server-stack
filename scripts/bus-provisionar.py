#!/usr/bin/env python3
"""bus-provisionar.py — a topologia do hub (webhook-bus) num lugar so.

Idempotente: cria TODOS os topicos e os assinantes ATIVOS. Os assinantes que
ainda nao estao ligados ficam documentados (comentados) na tabela abaixo, sem
serem criados:

    topico               assinante           tipo     destino
    midia.importada      ptbr-subs           webhook  http://ptbr-subs:8080/eventos (4 tent./5s)
    midia.importada      import-progressivo  comando  import-progressivo (300000 ms)
    midia.importada      jellyfin-refresh    comando  jellyfin-refresh (120000 ms)
    episodio.prioridade  prioriza-eps        comando  prioriza-eps (120000 ms)
    midia.adicionada     licenca-br          comando  licenca-br (120000 ms)
    serie.removida       jellyfin-refresh    comando  jellyfin-refresh (120000 ms)
    arquivo.removido     jellyfin-refresh    comando  jellyfin-refresh (120000 ms)

    O MESMO comando jellyfin-refresh assina midia.importada, serie.removida e
    arquivo.removido; ele decide pelo campo `evento` do JSON. Era um CustomScript
    direto no Sonarr com 4 eventos; agora o fan-out e do hub.

Os TOPICOS existem antes de qualquer produtor publicar (topico inexistente ->
HTTP 404 e o evento se perde, porque o produtor e fire-and-forget).

Uso (repo root):  python3 scripts/bus-provisionar.py
Env: BUS_URL (default http://bus:8095) — entre containers o nome e `bus`.
"""
import json
import os
import urllib.request
from typing import Any
from urllib.error import HTTPError, URLError

BUS = os.environ.get("BUS_URL", "http://bus:8095").rstrip("/")

# Tópicos criados agora + assinantes ATIVOS (o que o script cria de fato).
# Cada comentário marca o assinante planejado que ainda NÃO é criado.
TOPOLOGIA = [
    {
        "nome": "midia.importada",
        "descricao": "Midia importada no Sonarr (Download/Upgrade)",
        "assinantes": [
            {"nome": "ptbr-subs", "tipo": "webhook",
             "url": "http://ptbr-subs:8080/eventos",
             "max_tentativas": 4, "backoff_ms": 5000},
            # import-progressivo espera o pack terminar de baixar (polling
            # sincrono) — teto maior que o dos outros comandos.
            {"nome": "import-progressivo", "tipo": "comando",
             "comando": "import-progressivo", "timeout_ms": 300000},
            # jellyfin-refresh: refresh da lib quando o arquivo foi importado
            # (Download/Upgrade). Decide pelo campo `evento` do JSON.
            {"nome": "jellyfin-refresh", "tipo": "comando",
             "comando": "jellyfin-refresh", "timeout_ms": 120000},
        ],
    },
    # episodio.prioridade -> prioriza-eps (comando): script na allowlist do
    # executor (executor/scripts/prioriza-eps.sh).
    {
        "nome": "episodio.prioridade",
        "descricao": "Episodio ganhou prioridade na fila (Grab)",
        "assinantes": [
            {"nome": "prioriza-eps", "tipo": "comando",
             "comando": "prioriza-eps", "timeout_ms": 120000},
        ],
    },
    # midia.adicionada -> licenca-br (comando): script na allowlist do executor
    # (executor/scripts/licenca-br.sh).
    {
        "nome": "midia.adicionada",
        "descricao": "Serie adicionada no Sonarr (SeriesAdd)",
        "assinantes": [
            {"nome": "licenca-br", "tipo": "comando",
             "comando": "licenca-br", "timeout_ms": 120000},
        ],
    },
    # serie.removida -> jellyfin-refresh (comando): apaga o item no Jellyfin
    # (match por tvdb_id) e reinicia o Sonarr (bug #8770). O mesmo script
    # (executor/scripts/jellyfin-refresh.sh) assina os tres topicos.
    {
        "nome": "serie.removida",
        "descricao": "Serie removida do Sonarr (SeriesDelete)",
        "assinantes": [
            {"nome": "jellyfin-refresh", "tipo": "comando",
             "comando": "jellyfin-refresh", "timeout_ms": 120000},
        ],
    },
    # arquivo.removido -> jellyfin-refresh (comando): apaga o item Episode
    # (match por caminho). Mesmo comando dos outros dois topicos.
    {
        "nome": "arquivo.removido",
        "descricao": "Arquivo de episodio removido (EpisodeFileDelete)",
        "assinantes": [
            {"nome": "jellyfin-refresh", "tipo": "comando",
             "comando": "jellyfin-refresh", "timeout_ms": 120000},
        ],
    },
    # legenda.status: ainda sem assinante.
    {
        "nome": "legenda.status",
        "descricao": "Resultado da traducao de legenda (ptbr-subs)",
        "assinantes": [],
    },
    # arquivo.renomeado: o Sonarr emite Rename e o /ingest roteia pra ca. Sem assinante
    # (o evento fica guardado) — mas o topico PRECISA existir: topico inexistente
    # derruba o evento na publicacao.
    {
        "nome": "arquivo.renomeado",
        "descricao": "Arquivo renomeado pelo Sonarr (Rename)",
        "assinantes": [],
    },
    # nao.classificado: destino dos eventos que nao casam com nenhuma rota do /ingest.
    {
        "nome": "nao.classificado",
        "descricao": "Evento recebido no /ingest sem rota na tabela",
        "assinantes": [],
    },
]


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
    for topico in TOPOLOGIA:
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
