#!/usr/bin/env python3
"""headless-render-conf.py — acerta o `default_server` do nginx no flavor STACK=headless.

O conf base (flavor plex) marca `listen 80 default_server` no bloco do Plex: e' ele que responde
quando o pedido nao casa nenhum `server_name` — IP:porta sem Host, ou um Host que bloco nenhum
conhece. Num deploy headless nao existe Plex, entao esse default aponta para `plex:32400`, um
upstream que nunca vai resolver: o IP:porta devolveria 502 em vez da UI.

Este passo MOVE o `default_server` para o bloco do anime-tracker. E' um movimento, nao um acrescimo:
o arquivo continua com exatamente um `default_server`. Se um dos dois blocos nao existir (conf
inesperado, render anterior fora de ordem) o script sai != 0 em vez de gravar um conf com o default
errado — o sintoma seria 502 no primeiro acesso, longe daqui.

uso: scripts/headless-render-conf.py <in.conf> <out.conf>
"""
import pathlib
import re
import sys

PLEX_MARK = "plex:32400"
ANIME_MARK = "anime-tracker:8481"


def server_blocks(lines):
    """Spans (inicio, fim) dos blocos `server {` de dentro do http, por contagem de chaves."""
    depth = 0
    start = None
    found = []
    for i, line in enumerate(lines):
        if start is None and depth == 1 and re.match(r"\s*server\s*\{", line):
            start = i
        depth += line.count("{") - line.count("}")
        if start is not None and depth == 1:
            found.append((start, i))
            start = None
    return found


def main(argv):
    if len(argv) != 3:
        print(__doc__)
        return 2
    src, dst = argv[1], argv[2]
    lines = pathlib.Path(src).read_text().splitlines(keepends=True)
    spans = server_blocks(lines)
    if not spans:
        print(f"!! nenhum bloco `server` em {src}", file=sys.stderr)
        return 1

    plex = next((s for s in spans if any(PLEX_MARK in line for line in lines[s[0]:s[1] + 1])), None)
    anime = next((s for s in spans if any(ANIME_MARK in line for line in lines[s[0]:s[1] + 1])), None)
    if plex is None or anime is None:
        missing = "plex" if plex is None else "anime-tracker"
        print(f"!! bloco do {missing} ausente em {src} — nao sei onde por o default_server",
              file=sys.stderr)
        return 1

    for i in range(plex[0], plex[1] + 1):
        if re.match(r"\s*listen\s+80\s+default_server\s*;", lines[i]):
            lines[i] = re.sub(r"\s*default_server", "", lines[i], count=1)
            break
    else:
        print(f"!! bloco do plex em {src} nao tem `listen 80 default_server;`", file=sys.stderr)
        return 1

    for i in range(anime[0], anime[1] + 1):
        if re.match(r"\s*listen\s+80\s*;", lines[i]):
            lines[i] = re.sub(r"listen\s+80\s*;", "listen 80 default_server;", lines[i], count=1)
            break
    else:
        print(f"!! bloco do anime em {src} nao tem `listen 80;`", file=sys.stderr)
        return 1

    # o comentario do topo do conf base fala do default como "(Plex)"; com o default movido ele
    # mentiria no conf gerado (o leitor iria procurar o Plex justamente onde nao tem).
    for i, line in enumerate(lines):
        if line.lstrip().startswith("#") and "default_server (Plex)" in line:
            lines[i] = line.replace("default_server (Plex)", "default_server (anime-tracker)")

    out = "".join(lines)
    directive = re.compile(r"^\s*listen\s+80\s+default_server\s*;", re.M)
    if len(directive.findall(out)) != 1:
        print(f"!! conf ficou com {len(directive.findall(out))} `listen ... default_server` — "
              "nao gravado", file=sys.stderr)
        return 1
    anime_after = next((s for s in server_blocks(lines)
                        if any(ANIME_MARK in line for line in lines[s[0]:s[1] + 1])), None)
    if anime_after is None or not any("default_server" in lines[i]
                                      for i in range(anime_after[0], anime_after[1] + 1)):
        print("!! o default_server nao ficou no bloco do anime — conf nao gravado", file=sys.stderr)
        return 1
    pathlib.Path(dst).write_text(out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
