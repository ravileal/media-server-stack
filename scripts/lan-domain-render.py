#!/usr/bin/env python3
"""lan-domain-render.py — adiciona os nomes de LAN (mDNS) a cada server_name.

As UIs sao roteadas por Host header (sonarr.localhost). O `.localhost` so' vale na propria
maquina: no celular ele resolve pro proprio aparelho. Este render acrescenta um segundo nome
por rota — `sonarr.<dominio>` — que o avahi publica apontando pro host, entao o celular abre
`http://sonarr.<dominio>:<porta>` e cai no bloco certo.

Sem isto o pedido do celular chega no nginx e nao casa com nenhum `server_name`: cai no
servidor DEFAULT (no flavor jellyfin, o Jellyfin) e a UI errada abre.

uso:
  scripts/lan-domain-render.py <conf-in> <conf-out> <dominio>

example:
  scripts/lan-domain-render.py nginx/nginx.conf.jellyfin nginx/nginx.lan.conf ravipc-cachy.local

Idempotente: rodar de novo nao duplica os nomes.
"""
import pathlib
import re
import sys


def main(argv):
    if len(argv) != 4:
        print(__doc__)
        return 2
    src, dst, dominio = argv[1:4]
    dominio = dominio.lower().lstrip(".")

    out = []
    for line in pathlib.Path(src).read_text().splitlines():
        m = re.match(r"(\s*server_name\s+)([^;]+)(;.*)$", line)
        if m:
            nomes = m.group(2).split()
            # so' rotas .localhost ganham o par na LAN: `litefin-seerr` (alias interno) fica
            extra = [f"{n.split('.')[0]}.{dominio}" for n in nomes if n.endswith(".localhost")]
            todos = nomes + [e for e in extra if e not in nomes]
            line = m.group(1) + " ".join(todos) + m.group(3)
        out.append(line)

    pathlib.Path(dst).write_text("\n".join(out) + "\n")
    print(f"== lan-domain: {dst} gerado (dominio={dominio})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
