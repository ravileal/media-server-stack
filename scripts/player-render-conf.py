#!/usr/bin/env python3
"""player-render-conf.py — acrescenta a rota do player ao conf do nginx.

O player (opt-in PLAYER=1) nao publica porta: o unico caminho para ele e' o ingress do stack,
por Host header. Este render insere o bloco `server` de `player.localhost` -> `player:8080`
antes do fecho do `http {}`, entao as rotas do flavor ficam intactas.

Roda na cadeia do passo 5b ANTES do lan-domain-render: e' ele que acrescenta
`player.<LAN_DOMAIN>` (e `player.<VPN_DOMAIN>`) a cada `server_name` terminado em `.localhost`.
O nome `player` entra na lista de nomes `.local` do hub nervature (bloco `mdns` de
# `scripts/events.json`), que e' a fonte unica da publicacao. Fora da cadeia (a rota mais
# tarde) o bloco ficaria sem o nome de LAN.

Upstream por VARIAVEL de proposito, como as outras rotas: o nginx sobe mesmo sem o container do
player (o resolver 127.0.0.11 resolve em runtime) e a rota responde 502 em vez de derrubar o
ingress.

uso:
  scripts/player-render-conf.py <conf-in> <conf-out>

example:
  scripts/player-render-conf.py nginx/nginx.lan.conf nginx/nginx.player.conf

Idempotente: se o conf de entrada ja' tem a rota, a saida e' igual a entrada.
"""
import pathlib
import sys

BLOCO = """    # PLAYER (opt-in PLAYER=1) — GERADO por scripts/player-render-conf.py (nao editar a mao).
    # O servico nao publica porta: esta rota e' o unico caminho para a UI e para o HLS.
    # Sem buffer no HLS: playlist .m3u8 e segmento .ts precisam sair na hora, senao o player
    # espera o buffer inteiro antes do primeiro frame.
    server {
        listen 80;
        server_name player.localhost;

        client_max_body_size 0;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;

        location / {
            set $player_upstream player:8080;
            proxy_pass http://$player_upstream;

            proxy_set_header Host $host;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header X-Forwarded-Proto $scheme;

            proxy_http_version 1.1;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection "upgrade";
        }
    }

"""


def main(argv):
    if len(argv) < 3:
        print(__doc__)
        return 2
    src, dst = argv[1:3]
    linhas = pathlib.Path(src).read_text().splitlines()
    if any("server_name player.localhost;" in linha for linha in linhas):
        pathlib.Path(dst).write_text("\n".join(linhas) + "\n")
        print(f"== player: {dst} gerado (rota ja' existia no conf de entrada)")
        return 0
    # Ultimo `}` sozinho = fecho do http {} (o conf do flavor tem um unico bloco http).
    fecho = None
    for i in range(len(linhas) - 1, -1, -1):
        if linhas[i].rstrip() == "}":
            fecho = i
            break
    if fecho is None:
        sys.stderr.write(f"ERRO: {src} sem fecho de http {{}} — conf inesperado\n")
        return 1
    novo = linhas[:fecho] + BLOCO.rstrip("\n").splitlines() + [""] + linhas[fecho:]
    pathlib.Path(dst).write_text("\n".join(novo) + "\n")
    print(f"== player: {dst} gerado (rota player.localhost -> player:8080)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
