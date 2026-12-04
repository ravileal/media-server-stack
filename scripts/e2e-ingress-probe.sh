#!/usr/bin/env bash
# e2e-ingress-probe.sh — atravessa o INGRESS pelo NOME e devolve os dois codigos HTTP.
#
# A bateria do E2E tem rotas que mandam `Host: anime.localhost` na mao para a porta publicada: isso
# prova o vhost, mas nada ali resolve o NOME. Este probe faz a mesma pergunta do jeito que um cliente
# real faz, nos dois caminhos da stack:
#
#   host        --resolve anime.localhost:<porta>:127.0.0.1 — o nome vira endereco e o Host sai da
#               URL (sem /etc/hosts, sem header manual);
#   rede do run docker exec <prefixo>transmission curl -H 'Host: anime.localhost' http://nginx:80
#               — o nome do servico do ingress dentro da media_net, o mesmo par que a jornada usa.
#
# Quebrado o vhost (server_name sem anime.localhost), as duas caem no default_server, que neste
# flavor aponta para um Plex que nao esta' de pe' -> 502. O probe entao reprova, e a bateria nomeia.
#
# Uso: e2e-ingress-probe.sh <base-url http://127.0.0.1:PORT> <prefixo dos containers>
# Saida: "host=<code> net=<code>" em stdout; exit 0 so' quando os DOIS sao 200.
set -uo pipefail

BASE="${1:?informe a base do run (http://127.0.0.1:<porta>)}"
PRE="${2:?informe o prefixo dos containers do run}"
PORT="${BASE##*:}"

HOST_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 \
  --resolve "anime.localhost:${PORT}:127.0.0.1" "http://anime.localhost:${PORT}/health" 2>/dev/null || true)"
NET_CODE="$(docker exec "${PRE}transmission" \
  curl -s -o /dev/null -w '%{http_code}' --max-time 15 -H 'Host: anime.localhost' http://nginx:80/health 2>/dev/null || true)"

echo "host=${HOST_CODE:-000} net=${NET_CODE:-000}"
[ "${HOST_CODE:-000}" = 200 ] && [ "${NET_CODE:-000}" = 200 ]
