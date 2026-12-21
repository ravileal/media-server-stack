#!/usr/bin/env python3
"""lan-domain-render.py — adiciona os nomes externos (LAN/VPN) a cada server_name.

As UIs sao roteadas por Host header (sonarr.localhost). O `.localhost` so' vale na propria
maquina: no celular ele resolve pro proprio aparelho. Este render acrescenta um nome por
dominio para cada rota — `sonarr.<dominio>` — entao `http://sonarr.<dominio>` cai no bloco
certo tanto pelo avahi/DNS da LAN quanto pelo DNS do NetBird (ex.: `internal`).

Sem isto o pedido do cliente chega no nginx e nao casa com nenhum `server_name`: cai no
servidor DEFAULT (no flavor jellyfin, o Jellyfin) e a UI errada abre.

Com dois ou mais dominios (LAN + VPN) o render tambem gera o composto
`<rotulo>.<dominio1>.<dominio2>` dos pares consecutivos — o nome que o
operador usa para o stack de teste (ex.: anideck.test.ravipc-cachy.local).

Sufixo por stack: quando `LAN_DOMAIN_SUFFIX` esta' no ambiente (ex.: 2), o par gerado
vira `sonarr2.<dominio>` em vez de `sonarr.<dominio>` — um segundo stack no mesmo
host/dominio nao briga pelo mesmo nome mDNS. O `X.localhost` continua intacto.

Nome explicito vence: se `<nome><sufixo>.<dominio>` ja' esta' declarado literalmente
em algum `server_name` do arquivo, o render nao gera esse nome de novo. Sem isso
`plex.localhost` derivaria `plex2.<dominio>` e roubaria o alias publicado do bloco
explicito `plex2.localhost` (e o mesmo nome apareceria em dois blocos).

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


def main(argv):
    if len(argv) < 4:
        print(__doc__)
        return 2
    src, dst = argv[1:3]
    dominios = [d.lower().lstrip(".") for d in argv[3:] if d and d != "-"]
    # sufixo por stack (`2`, `3`, ...): vazio = nomes base de sempre
    sufixo = os.environ.get("LAN_DOMAIN_SUFFIX", "").strip()

    linhas = pathlib.Path(src).read_text().splitlines()
    # nomes que o autor declarou a mao: o render nunca gera um deles de novo
    explicitos = set()
    for line in linhas:
        m = re.match(r"(\s*server_name\s+)([^;]+)(;.*)$", line)
        if m:
            explicitos.update(m.group(2).split())

    out = []
    for line in linhas:
        m = re.match(r"(\s*server_name\s+)([^;]+)(;.*)$", line)
        if m:
            nomes = m.group(2).split()
            # so' rotas .localhost ganham o par: `litefin-seerr` (alias interno) fica
            extra = [
                f"{n.split('.')[0]}{sufixo}.{dominio}"
                for dominio in dominios
                for n in nomes
                if n.endswith(".localhost")
            ]
            # Compostos consecutivos (Frente K): com LAN+VPN o nome que o
            # operador usa e' <rotulo>.<LAN>.<VPN> (ex.:
            # anideck.test.ravipc-cachy.local) — sem ele o pedido cai no
            # default_server por acidente, nao pelo nome do stack de teste.
            extra += [
                f"{n.split('.')[0]}{sufixo}.{dominios[i]}.{dominios[i + 1]}"
                for i in range(len(dominios) - 1)
                for n in nomes
                if n.endswith(".localhost")
            ]
            todos = nomes + [
                e for e in extra if e not in nomes and e not in explicitos
            ]
            line = m.group(1) + " ".join(todos) + m.group(3)
        out.append(line)

    pathlib.Path(dst).write_text("\n".join(out) + "\n")
    print(
        f"== lan-domain: {dst} gerado (dominios={','.join(dominios) or 'off'}"
        f"{', sufixo=' + sufixo if sufixo else ''})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
