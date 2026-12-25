#!/usr/bin/env python3
"""events-render.py — filtra o events.json do hub pelos servicos que ESTE deploy roda.

O `scripts/events.json` versionado e' a matriz completa (validada no e2e, flavor jellyfin com o
translator): todo evento do Sonarr e' roteado e cada topico traz todos os subscribers que fazem
sentido existirem em algum deploy. Copiar isso cru para um flavor que nao tem o servico gera
delivery que nasce impossivel: no prod (plex, sem jellyfin e sem translator) o `media.imported`
tentava `http://translator:8080/events` e o command `jellyfin-refresh` morria em
`JELLYFIN_API_KEY nao definido` — 4 tentativas de retry por evento, so' ruido no log e no banco.

Este render remove o subscriber cujo servico nao existe no deploy e mantem route/topic/fields
intactos (o evento continua sendo gravado; o que sai e' a entrega que nao tem como funcionar).

O bloco `anime` do arquivo (topicos `download.*` + producer `transmission`) e' OPT-IN: so' entra
no output com `--anime`. Sem a flag ele e' descartado, entao um deploy que nao roda o
anime-tracker nao cita `download.*` nem o producer do hook do transmission — o resto do arquivo
sai byte a byte igual ao de antes do bloco existir.

O bloco `deploy` (topicos observaveis `pipeline.requested`/`pipeline.deployable`/
`pipeline.run.finished`, as pipelines comuns e as pipelines de release explicitas) segue a mesma
regra: e' OPT-IN com `--deploy` (DEPLOY_AUTO=1 no setup). Sem a flag ele e' descartado e o output
e' identico ao de antes do bloco existir (as pipelines de release nao vazam para flavors sem
--deploy). Com a flag as pipelines comuns e de release (publish/smoke/promote/prune) rodam no
motor do hub; os topicos existem so' para observabilidade, sem subscriber estatico — dois donos
da cadeia fariam capture/deploy rodarem duas vezes.

O bloco `translator` tambem e' OPT-IN e NUNCA vai cru para o output: ele guarda a declaracao
`ephemeral_services` do translator executor (namespace, target_url, idle/wake, health_path). So'
com o servico `translator` presente no flavor (`--with translator`, que o setup liga quando
ANIME=1 e PTBR_SUBS=1) a secao top-level `ephemeral_services` e' injetada, com `containers` e
`gate_port` resolvidos pelos args `--translator-container` (default `translator`) e
`--translator-gate-port` (default 8091). Sem o servico a secao e' omitida. Nenhum segredo entra
no JSON (o token do callback vive so' no .env/compose).

uso:
  scripts/events-render.py <in.json> <out.json> --stack plex|jellyfin|headless [--with translator]
                           [--translator-container NAME] [--translator-gate-port PORT]
                           [--anime] [--deploy] [--without sonarr]

example:
  scripts/events-render.py scripts/events.json ./events.json --stack plex
  scripts/events-render.py scripts/events.json ./events.json --stack jellyfin --with translator
  scripts/events-render.py scripts/events.json ./events.json --stack plex --anime
  scripts/events-render.py scripts/events.json ./events.json --stack plex --deploy
  scripts/events-render.py scripts/events.json ./events.json --stack plex --anime --without sonarr

`--without <servico>` tira um servico do flavor mesmo ele estando em BASE_SERVICES: e' o caso do
ANIME=1, que estaciona o Sonarr (profile `series`) — sem isso o render manteria license-br,
prioritize-episodes e progressive-import no events.json de um deploy onde o Sonarr nao existe, e o
executor declararia commands que so' falham (o mesmo delivery impossivel que este script combate).

Servico exigido por subscriber:
  - webhook  -> o host da url (http://translator:8080/events -> translator)
  - command  -> tabela COMMAND_SERVICE abaixo (jellyfin-refresh -> jellyfin, plex-refresh -> plex, e os
                commands que falam com o Sonarr -> sonarr)
  - sem exigencia conhecida -> mantido, com aviso (nunca dropa em silencio)

Depois do filtro por servico, duas regras cuidam da AGENDA (chave `activities`) e de quem a
aciona — sao o mesmo problema do flavor ANIME=1, que estaciona o Sonarr:

  1. Atividade `publish_event` cujo topico ficou sem subscriber sai. Publicar num topico sem
     ninguem e' trabalho sem efeito: o relogio bateria uma vez por minuto numa entrega inexistente.
     Topico vazio por desenho (ex.: `download.progress`) continua legitimo — a regra vale so' para
     atividade. Atividade `run_pipeline` nao publica e nao tem topico: sobrevive ao prune (o hub
     valida o slug da pipeline e o action no boot).
  2. Subscriber `webhook` que aponta para uma atividade ausente sai. A url e' parseada e casa
     `/activities/<slug>/(resume|run|pause)`; se `<slug>` nao esta' mais na agenda, o POST viraria
     404 + retry a cada grab. Sem atividade declarada nao ha' o que acionar.

Se a agenda ficar vazia, a chave `activities` e' removida do output: o arquivo base ja' declara o
que existe, e lista vazia so' confunde o reconcile do hub.
"""
import json
import pathlib
import re
import sys
from urllib.parse import urlsplit

# command do executor -> servico do stack que ele precisa alcancar.
COMMAND_SERVICE = {
    "jellyfin-refresh": "jellyfin",
    # mesmo papel do jellyfin-refresh no flavor plex: o render mantem UM dos
    # dois por deploy (o outro cai porque o servico nao existe la')
    "plex-refresh": "plex",
    "license-br": "sonarr",
    "prioritize-episodes": "sonarr",
    "progressive-import": "sonarr",
    # producer do anime (ANIME=1): o command fala com o proprio Transmission
    "transmission-add": "transmission",
    # mesmo cliente: aplica a selecao do pack e tira o torrent do arquivo excluido
    "transmission-select-files": "transmission",
    "transmission-remove": "transmission",
    # sampler de progresso: pergunta o retrato ao MESMO Transmission
    "anime-download-progress": "transmission",
    "echo": "",
}

# servicos que todo deploy do stack tem, qualquer flavor.
BASE_SERVICES = {"sonarr", "transmission", "nginx", "hub"}

# O que cada STACK acrescenta de media server. `headless` nao acrescenta nada e ainda TIRA o
# Sonarr: o flavor e' definido por nao ter media server nenhum (nem Plex, nem Jellyfin) nem o
# fluxo de serie que vive do Sonarr — o unico caminho de import que sobra e' o anime-tracker.
STACK_SERVICES = {
    "plex": {"plex"},
    "jellyfin": {"jellyfin"},
    "headless": set(),
}
HEADLESS_ABSENT = {"sonarr"}

# url que aciona uma atividade: POST /activities/<slug>/resume|run|pause. Casa o PATH inteiro —
# substring frouxa confundiria `/activities/x/resume` com qualquer url que cite "activities".
ACTIVITY_URL = re.compile(r"^/activities/(?P<slug>[^/]+)/(?:resume|run|pause)/?$")


def required_service(sub):
    """Servico que o subscriber precisa, ou None quando nao da' pra decidir."""
    if sub.get("kind") == "webhook":
        return urlsplit(sub.get("url", "")).hostname or None
    if sub.get("kind") == "command":
        cmd = sub.get("command", "")
        if cmd in COMMAND_SERVICE:
            return COMMAND_SERVICE[cmd]
        return None
    return None


def parse_args(argv):
    stack = ""
    extras = []
    absent = []
    positional = []
    anime = False
    deploy = False
    translator_container = "translator"
    translator_gate_port = 8091
    pipelines = ("anideck,media-stack,event-hub,anideck-release,translator-release,liveplay-release,nervature-release,nervature-packages-release")
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--stack":
            i += 1
            stack = argv[i] if i < len(argv) else ""
        elif arg in ("--with", "--without"):
            destino = extras if arg == "--with" else absent
            i += 1
            while i < len(argv) and not argv[i].startswith("--"):
                destino.append(argv[i])
                i += 1
            continue
        elif arg == "--anime":
            anime = True
        elif arg == "--deploy":
            deploy = True
        elif arg == "--translator-container":
            i += 1
            translator_container = argv[i] if i < len(argv) else translator_container
        elif arg.startswith("--translator-container="):
            translator_container = arg.split("=", 1)[1]
        elif arg == "--translator-gate-port":
            i += 1
            translator_gate_port = argv[i] if i < len(argv) else str(translator_gate_port)
        elif arg.startswith("--translator-gate-port="):
            translator_gate_port = arg.split("=", 1)[1]
        elif arg == "--pipelines":
            i += 1
            pipelines = argv[i] if i < len(argv) else pipelines
        elif arg.startswith("--pipelines="):
            pipelines = arg.split("=", 1)[1]
        else:
            positional.append(arg)
        i += 1
    try:
        translator_gate_port = int(translator_gate_port)
        if translator_gate_port <= 0 or translator_gate_port > 65535:
            raise ValueError
    except (TypeError, ValueError):
        print(f"ERRO: --translator-gate-port invalido: {translator_gate_port!r}")
        return None
    pipeline_list = [p.strip() for p in pipelines.split(",") if p.strip()]
    if not pipeline_list:
        pipeline_list = ["anideck", "media-stack", "event-hub",
                         "anideck-release", "translator-release",
                         "liveplay-release", "nervature-release",
                         "nervature-packages-release"]
    return (positional, stack, extras, absent, anime, deploy, pipeline_list,
            translator_container, translator_gate_port)


def merge_block(data, block, pipelines_filter=None):
    """Acrescenta topicos/producers/pipelines/activities de um bloco opt-in (`anime` ou `deploy`).

    `pipelines_filter`, quando nao for None, e' a lista de slugs de pipeline a manter (so' afeta
    o bloco `deploy`): pipelines fora da lista nao entram e atividades cujo campo `pipeline`
    nao aponte para um pipeline mantido tambem saem. Topicos e producers entram como antes.
    """
    topics = data.setdefault("topics", {})
    producers = data.setdefault("producers", {})
    for name, body in (block.get("topics") or {}).items():
        if name in topics:
            print(f"   AVISO: topico {name} existe nos dois blocos — mantido o do bloco base")
            continue
        topics[name] = body
    for name, body in (block.get("producers") or {}).items():
        if name in producers:
            print(f"   AVISO: producer {name} existe nos dois blocos — mantido o do bloco base")
            continue
        producers[name] = body
    allowed = set(pipelines_filter) if pipelines_filter is not None else None
    # Pipelines tem `slug` como identidade (o hub reconcilia a secao `pipelines` por slug), entao
    # entram como lista — o mesmo contrato de `EventsConfig.pipelines` no boot do hub.
    pipelines = block.get("pipelines") or []
    kept_slugs = set()
    if pipelines:
        destino = data.setdefault("pipelines", [])
        existentes = {p.get("slug") for p in destino}
        for pipeline in pipelines:
            slug = pipeline.get("slug")
            if allowed is not None and slug not in allowed:
                continue
            if slug in existentes:
                print(f"   AVISO: pipeline {slug} existe nos dois blocos — mantido o do bloco base")
                continue
            destino.append(pipeline)
            kept_slugs.add(slug)
    if allowed is None:
        kept_slugs = {p.get("slug") for p in (block.get("pipelines") or [])}
    # A agenda do bloco (o tick do sampler de progresso, o poll do pipeline) entra como qualquer
    # outra atividade: o hub reconcilia a chave `activities` no boot, nao no cliente.
    activities = block.get("activities") or []
    if activities:
        destino = data.setdefault("activities", [])
        existentes = {a.get("slug") for a in destino}
        for act in activities:
            pl = act.get("pipeline")
            if pl is not None and allowed is not None and pl not in allowed:
                continue
            if pl is not None and allowed is None and pl not in kept_slugs:
                continue
            if act.get("slug") in existentes:
                print(f"   AVISO: atividade {act.get('slug')} existe nos dois blocos — mantida a do bloco base")
                continue
            destino.append(act)


def prune_activities(data):
    """Regra 1: atividade `publish_event` cujo topico ficou sem subscriber sai da agenda.

    `run_pipeline` nao publica nada e nao declara topico: o prune nao tem o que verificar e a
    atividade fica (o hub valida `action`/`pipeline` no boot). Devolve o conjunto de slugs que
    sobraram (a regra 2 depende dele) e os rotulos das atividades podadas: quem chama reporta
    o prune no resumo final, porque uma linha solta antes dele (run 6 do hub 8097) lia-se
    como aviso de falha no meio do log do provision.
    """
    activities = data.get("activities") or []
    topics = data.get("topics") or {}
    kept = []
    pruned = []
    for act in activities:
        topic = act.get("topic")
        if act.get("action") == "run_pipeline" and not topic:
            kept.append(act)
            continue
        body = topics.get(topic)
        if body is not None and not (body.get("subscribers") or []):
            pruned.append(f"{act.get('slug')} (topico {topic} sem subscriber)")
            continue
        kept.append(act)
    if not kept:
        # agenda vazia nao vai para o output: o arquivo base ja' declara o que existe
        data.pop("activities", None)
    else:
        data["activities"] = kept
    return {act.get("slug") for act in kept}, pruned


def prune_activity_hooks(data, slugs, dropped):
    """Regra 2: webhook que aciona atividade ausente sai (viraria 404 + retry)."""
    for topic, body in (data.get("topics") or {}).items():
        kept = []
        for sub in body.get("subscribers") or []:
            alvo = None
            if sub.get("kind") == "webhook":
                m = ACTIVITY_URL.match(urlsplit(sub.get("url", "")).path)
                if m:
                    alvo = m.group("slug")
            if alvo is not None and alvo not in slugs:
                label = sub.get("name", "?")
                print(f"   {label} ({topic}) fora do flavor: atividade {alvo} nao existe aqui")
                dropped.append(f"{topic}/{label} (atividade {alvo} ausente)")
                continue
            kept.append(sub)
        body["subscribers"] = kept


def main(argv):
    parsed = parse_args(argv[1:])
    if parsed is None:
        return 2
    (positional, stack, extras, absent, anime_flag, deploy_flag, pipeline_list,
     translator_container, translator_gate_port) = parsed
    if len(positional) != 2 or stack not in STACK_SERVICES:
        print(__doc__)
        return 2
    src, dst = positional

    if stack == "headless":
        absent = sorted(set(absent) | HEADLESS_ABSENT)
    present = (set(BASE_SERVICES) | STACK_SERVICES[stack] | set(extras)) - set(absent)
    data = json.loads(pathlib.Path(src).read_text())

    # os blocos opt-in NUNCA vao crus para o output (o hub recusa config com secao unknown):
    # eles sao descartados e, com a flag, fundidos em topics/producers/activities.
    anime = data.pop("anime", None) or {}
    deploy = data.pop("deploy", None) or {}
    translator = data.pop("translator", None) or {}
    if "translator" in present:
        services = []
        for entry in translator.get("ephemeral_services") or []:
            svc = dict(entry)
            svc["containers"] = [translator_container]
            svc["gate_port"] = translator_gate_port
            services.append(svc)
        if not services:
            services = [{
                "name": "translator",
                "namespace": "anime2",
                "containers": [translator_container],
                "target_url": "http://translator:8080",
                "gate_port": translator_gate_port,
                "idle_after_seconds": 300,
                "wake_timeout_ms": 60000,
                "health_path": "/health",
            }]
        data["ephemeral_services"] = services
    if anime_flag:
        if anime:
            merge_block(data, anime)
        else:
            print("   AVISO: --anime sem bloco `anime` no arquivo de entrada")
    if deploy_flag:
        if deploy:
            merge_block(data, deploy, pipelines_filter=pipeline_list)
        else:
            print("   AVISO: --deploy sem bloco `deploy` no arquivo de entrada")

    dropped = []
    for topic, body in (data.get("topics") or {}).items():
        kept = []
        for sub in body.get("subscribers") or []:
            need = required_service(sub)
            label = sub.get("name", "?")
            if need is None:
                print(f"   AVISO: subscriber {label} ({topic}) sem servico conhecido — mantido")
                kept.append(sub)
            elif need == "" or need in present:
                kept.append(sub)
            else:
                dropped.append(f"{topic}/{label} (precisa {need})")
        body["subscribers"] = kept

    # A agenda vem DEPOIS do filtro por servico: e' o resultado dele que diz se a atividade ainda
    # tem quem a consuma e se o webhook de re-arme ainda tem o que acionar.
    slugs, pruned_activities = prune_activities(data)
    prune_activity_hooks(data, slugs, dropped)

    pathlib.Path(dst).write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
    print(f"== events: {dst} gerado (stack={stack}, servicos={' '.join(sorted(present))}"
          f"{', anime=1' if anime_flag else ''}{', deploy=1' if deploy_flag else ''})")
    if dropped:
        print(f"   {len(dropped)} subscriber(s) fora do flavor: " + ", ".join(dropped))
    else:
        print("   nenhum subscriber removido")
    if pruned_activities:
        print(f"   {len(pruned_activities)} atividade(s) fora do flavor: "
              + ", ".join(pruned_activities))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
