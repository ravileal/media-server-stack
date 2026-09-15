#!/usr/bin/env python3
"""sablier-render-conf.py — gera o nginx.conf com Sablier a partir do conf padrao.

O bloco `wasm {}` e a diretiva `proxy_wasm` NAO existem no nginx oficial, entao o conf
com Sablier e SEMPRE um arquivo gerado (nunca editado a mao) e o conf padrao fica intacto
— com SABLIER=0 nao ha wasm{} nenhum e o `nginx:latest` continua valendo.

uso:
  scripts/sablier-render-conf.py <conf-entrada> <conf-saida> <grupo> <sessao> <server_name>...

exemplo (flavor jellyfin):
  scripts/sablier-render-conf.py nginx/nginx.conf.jellyfin nginx/nginx.sablier.conf \\
      jellyseerr 1m jellyseerr.localhost litefin-seerr

Gera: bloco `wasm {}` no topo + uma diretiva `proxy_wasm` dentro de cada bloco `server`
cujo `server_name` esteja na lista (o contexto de `server` cobre todas as locations dele,
que foi o que o teste no e2e validou — nao precisa repetir por location).
"""
import pathlib
import re
import sys

CABECALHO = (
    "    # Sablier — GERADO por scripts/sablier-render-conf.py (nao editar a mao).\n"
    "    # Exige a imagem nginx-wasm/Dockerfile: o nginx oficial nao carrega WASM.\n"
    "    wasm {\n"
    "        module proxywasm_sablier_plugin /wasm/sablierproxywasm.wasm;\n"
    "    }\n\n"
)

DIRETIVA = (
    "\n        # Sablier — GERADO (grupo '%(g)s', sessao %(d)s): acorda no request e para por inatividade.\n"
    "        proxy_wasm  proxywasm_sablier_plugin "
    "'{\"sablier_url\":\"sablier:10000\",\"group\":\"%(g)s\",\"session_duration\":\"%(d)s\","
    "\"dynamic\":{\"display_name\":\"%(g)s\",\"theme\":\"hacker-terminal\"}}';\n"
)


def main(argv):
    if len(argv) < 6:
        print(__doc__)
        return 2
    entrada, saida, grupo, sessao = argv[1:5]
    servers = argv[5:]

    txt = pathlib.Path(entrada).read_text()
    if "proxywasm_sablier_plugin" not in txt:
        txt = CABECALHO + txt

    out = []
    for linha in txt.splitlines():
        out.append(linha)
        m = re.match(r"\s*server_name\s+([^;]+);", linha)
        if m and any(s in m.group(1).split() for s in servers):
            out.append(DIRETIVA % {"g": grupo, "d": sessao})

    pathlib.Path(saida).write_text("\n".join(out) + "\n")
    print(f"== sablier: {saida} gerado (grupo={grupo} sessao={sessao} rotas={' '.join(servers)})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
