#!/usr/bin/env python3
"""lan-domain-render.py — adiciona os nomes externos (LAN/VPN) a cada server_name.

As UIs sao roteadas por Host header (sonarr.localhost). O `.localhost` so' vale na propria
maquina: no celular ele resolve pro proprio aparelho. Este render acrescenta um nome por
dominio para cada rota — `sonarr.<dominio>` — entao `http://sonarr.<dominio>` cai no bloco
certo tanto pelo avahi/DNS da LAN quanto pelo DNS do NetBird (ex.: `internal`).

Sem isto o pedido do cliente chega no nginx e nao casa com nenhum `server_name`: cai no
servidor DEFAULT (no flavor jellyfin, o Jellyfin) e a UI errada abre.

Sufixo por stack: quando `LAN_DOMAIN_SUFFIX` esta' no ambiente (ex.: 2), o par gerado
vira `sonarr2.<dominio>` em vez de `sonarr.<dominio>` — um segundo stack no mesmo
host/dominio nao briga pelo mesmo nome mDNS. O `X.localhost` continua intacto.

O arquivo e' lido como uma sequencia de diretivas logicas, nao de linhas fisicas: um
`server_name` quebrado em varias linhas (lista longa de rotas) tem as linhas seguintes
acumuladas ate o `;` e e' renderizado inteiro. A diretiva renderizada sai como UMA linha
so', com a indentacao original preservada; nenhuma outra diretiva e' reformatada.

uso:
  LAN_DOMAIN_SUFFIX=2 scripts/lan-domain-render.py <conf-in> <conf-out> <dominio> [dominio...]

example:
  scripts/lan-domain-render.py nginx/nginx.conf.jellyfin nginx/nginx.lan.conf \\
      example-host.lan example-host.internal
  LAN_DOMAIN_SUFFIX=2 scripts/lan-domain-render.py nginx/nginx.conf nginx/nginx.lan.conf \\
      example-host.local

Idempotente: rodar de novo nao duplica os nomes.
"""
import os
import pathlib
import re
import sys

# inicio de uma diretiva server_name: indentacao + a palavra, e o resto da linha
INICIO_SERVER_NAME = re.compile(r"(\s*server_name\s+)(.*)$")


def render(prefixo, corpo, dominios, sufixo):
    """Reescreve uma diretiva inteira. `corpo` = tudo depois de `server_name`."""
    nomes_txt, sep, resto = corpo.partition(";")
    nomes = nomes_txt.split()
    todos = list(nomes)
    for dominio in dominios:
        for n in nomes:
            # so' rotas .localhost ganham o par: `litefin-seerr` (alias interno) fica
            if not n.endswith(".localhost"):
                continue
            extra = f"{n.split('.')[0]}{sufixo}.{dominio}"
            if extra not in todos:
                todos.append(extra)
    return f"{prefixo}{' '.join(todos)}{sep}{resto}"


def main(argv):
    if len(argv) < 4:
        print(__doc__)
        return 2
    src, dst = argv[1:3]
    # dict.fromkeys: mantem a ordem e ignora dominio repetido na linha de comando
    dominios = list(
        dict.fromkeys(d.lower().lstrip(".") for d in argv[3:] if d and d != "-")
    )
    # sufixo por stack (`2`, `3`, ...): vazio = nomes base de sempre
    sufixo = os.environ.get("LAN_DOMAIN_SUFFIX", "").strip()

    linhas = pathlib.Path(src).read_text().splitlines()
    out = []
    i = 0
    while i < len(linhas):
        m = INICIO_SERVER_NAME.match(linhas[i])
        if not m:
            out.append(linhas[i])
            i += 1
            continue

        prefixo, corpo = m.group(1), m.group(2)
        # diretiva quebrada em varias linhas fisicas: acumula ate' o `;`
        bloco = [linhas[i]]
        while ";" not in corpo and i + 1 < len(linhas):
            i += 1
            bloco.append(linhas[i])
            corpo = f"{corpo} {linhas[i].strip()}"

        if ";" not in corpo:
            # server_name sem `;` no resto do arquivo: config malformada, nao mexe
            out.extend(bloco)
        else:
            out.append(render(prefixo, corpo, dominios, sufixo))
        i += 1

    pathlib.Path(dst).write_text("\n".join(out) + "\n")
    print(
        f"== lan-domain: {dst} gerado (dominios={','.join(dominios) or 'off'}"
        f"{', sufixo=' + sufixo if sufixo else ''})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
