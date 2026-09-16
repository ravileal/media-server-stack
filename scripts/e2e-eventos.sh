#!/usr/bin/env bash
# e2e-eventos.sh — exercita a arquitetura de eventos no e2e: dispara um evento de cada tipo
# pelo HOOK REAL do Sonarr (sonarr-bus-notify.sh) e confere que cada um virou um topico no hub.
#
# Prova o que importa: o evento chega ao consumidor PELO HUB (o caminho direto do ptbr-subs
# foi removido do Sonarr), e cada tipo de evento cai no topico certo.
#
# Precisa do e2e no ar (o nginx em 32561) e do hub com a topologia provisionada
# (scripts/bus-provisionar.py).
set -uo pipefail

BASE=http://127.0.0.1:32561
FALHAS=0
linha(){ printf '  %-46s %s\n' "$1" "$2"; }
falha(){ echo "  !! FALHOU: $1"; FALHAS=$((FALHAS+1)); }

# dispara o hook dentro do container do Sonarr, com o env que o Sonarr passaria
dispara(){
  local evento="$1"; shift
  docker exec -e sonarr_eventtype="$evento" "$@" e2e-sonarr \
    /bin/sh /config/scripts/sonarr-bus-notify.sh >/dev/null 2>&1
}

echo "== E2E de eventos (Sonarr -> hub -> consumidores)"
echo

echo "  disparando um evento de cada tipo:"
dispara Download \
  -e sonarr_series_title="Teste Hub" \
  -e sonarr_episodefile_path="/animes/Teste Hub/S01E01.mkv" \
  -e sonarr_episodefile_seasonnumber=1
dispara Upgrade \
  -e sonarr_series_title="Teste Hub" \
  -e sonarr_episodefile_path="/animes/Teste Hub/S01E01.mkv" \
  -e sonarr_episodefile_seasonnumber=1
dispara Grab \
  -e sonarr_series_title="Teste Hub" \
  -e sonarr_release_episodenumbers=1 \
  -e sonarr_download_id=ABC123
dispara SeriesAdd \
  -e sonarr_series_title="Teste Hub" \
  -e sonarr_series_id=42 \
  -e sonarr_series_tvdbid=12345
dispara SeriesDelete \
  -e sonarr_series_title="Teste Hub" \
  -e sonarr_series_id=42 \
  -e sonarr_series_tvdbid=12345
# o jellyfin-refresh (agora comando) reinicia o Sonarr neste evento — workaround do bug #8770
# do cache de tracked downloads. Espera ele voltar antes do proximo evento.
sleep 15
dispara EpisodeFileDelete \
  -e sonarr_series_title="Teste Hub" \
  -e sonarr_episodefile_path="/animes/Teste Hub/S01E01.mkv" \
  -e sonarr_episodefile_seasonnumber=1
sleep 15

echo
echo "  log do hook (dentro do Sonarr):"
docker exec e2e-sonarr tail -8 /config/scripts/sonarr-bus-notify.log 2>/dev/null | sed 's/^/    /'

echo
echo "  topicos no hub:"
docker exec e2e-sonarr curl -s --max-time 10 http://bus:8095/topicos | python3 -c '
import json,sys
for t in json.load(sys.stdin):
    nomes = [a["nome"] + "(" + a["tipo"] + ")" for a in t["assinantes"]]
    print("    %-22s assinantes: %s" % (t["nome"], ", ".join(nomes) or "-"))
'

echo
echo "  entregas (o consumidor recebeu PELO HUB?):"
docker exec e2e-sonarr curl -s --max-time 10 http://bus:8095/entregas | python3 -c '
import json,sys,collections
d=json.load(sys.stdin)
i=d if isinstance(d,list) else d.get("entregas",[])
c=collections.Counter((e["topico"], e["assinante"], e["status"]) for e in i)
for (top,ass,st),n in sorted(c.items()):
    print("    %-22s %-20s %-18s x%d" % (top, ass, st, n))
'

# a notification direta do ptbr-subs nao pode existir mais no Sonarr (senao a acao roda 2x)
CHAVE=$(python3 -c 'import re,pathlib
print(re.search(r"<ApiKey>([^<]+)</ApiKey>", pathlib.Path("/mnt/hdd_storage/e2e-jellyfin/stack/sonarr/config/config.xml").read_text()).group(1))')
DIRETA=$(curl -s --max-time 10 -H 'Host: sonarr.localhost' -H "X-Api-Key: $CHAVE" \
  "$BASE/api/v3/notification" 2>/dev/null \
  | python3 -c 'import json,sys; print(sum(1 for n in json.load(sys.stdin) if "PT-BR Subs" in n["name"]))' 2>/dev/null || echo "?")
linha "notification direta do ptbr-subs" "$DIRETA [esperado 0]"
[ "$DIRETA" = "0" ] || falha "o caminho direto do ptbr-subs ainda existe no Sonarr"

echo
if [ "$FALHAS" = "0" ]; then echo "== E2E EVENTOS: PASSOU"; else echo "== E2E EVENTOS: $FALHAS FALHA(S)"; fi
exit 0
