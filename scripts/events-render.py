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

uso:
  scripts/events-render.py <in.json> <out.json> --stack plex|jellyfin [--with translator]

example:
  scripts/events-render.py scripts/events.json ./events.json --stack plex
  scripts/events-render.py scripts/events.json ./events.json --stack jellyfin --with translator

Servico exigido por subscriber:
  - webhook  -> o host da url (http://translator:8080/events -> translator)
  - command  -> tabela COMMAND_SERVICE abaixo (jellyfin-refresh -> jellyfin, e os commands que
                falam com o Sonarr -> sonarr)
  - sem exigencia conhecida -> mantido, com aviso (nunca dropa em silencio)
"""
import json
import pathlib
import sys
from urllib.parse import urlsplit

# command do executor -> servico do stack que ele precisa alcancar.
COMMAND_SERVICE = {
    "jellyfin-refresh": "jellyfin",
    "license-br": "sonarr",
    "prioritize-episodes": "sonarr",
    "progressive-import": "sonarr",
    "echo": "",
}

# servicos que todo deploy do stack tem, qualquer flavor.
BASE_SERVICES = {"sonarr", "transmission", "nginx", "hub"}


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
    positional = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--stack":
            i += 1
            stack = argv[i] if i < len(argv) else ""
        elif arg == "--with":
            i += 1
            while i < len(argv) and not argv[i].startswith("--"):
                extras.append(argv[i])
                i += 1
            continue
        else:
            positional.append(arg)
        i += 1
    return positional, stack, extras


def main(argv):
    positional, stack, extras = parse_args(argv[1:])
    if len(positional) != 2 or stack not in ("plex", "jellyfin"):
        print(__doc__)
        return 2
    src, dst = positional

    present = set(BASE_SERVICES) | {stack} | set(extras)
    data = json.loads(pathlib.Path(src).read_text())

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

    pathlib.Path(dst).write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
    print(f"== events: {dst} gerado (stack={stack}, servicos={' '.join(sorted(present))})")
    if dropped:
        print(f"   {len(dropped)} subscriber(s) fora do flavor: " + ", ".join(dropped))
    else:
        print("   nenhum subscriber removido")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
