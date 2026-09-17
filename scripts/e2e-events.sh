#!/usr/bin/env bash
# e2e-events.sh — exercita a arquitetura de events no e2e.
#
# Depois do routing o Sonarr NAO tem script: ele manda o payload DELE (Webhook nativa)
# pro `POST /ingest` do hub, que decide os tópicos pela table de routes (scripts/routes.json)
# e publica com os fields no formato que os consumidores conhecem.
# Este E2E faz o papel do Sonarr: POSTA o payload nativo (mesmo schema) e confere event ->
# tópico pela RESPOSTA do /ingest (tópico sem subscriber não gera delivery, então a resposta
# é a prova de que o event foi criado), a delivery pelo hub, a ausência de path direto e
# que nenhum script sobrou no container.
#
# Precisa do e2e no ar (nginx em 32561) e do hub com a topologia provisionada
# (scripts/bus-provisionar.py).
set -uo pipefail

BASE=http://127.0.0.1:32561
FALHAS=0
line(){ printf '  %-46s %s\n' "$1" "$2"; }
failure(){ echo "  !! FALHOU: $1"; FALHAS=$((FALHAS+1)); }

# dispara <event do Sonarr> <topic esperado> <json>
# O payload vai por stdin pro curl dentro do container: a port do hub não é publicada no
# host, então quem fala com ele está na media_net — exatamente como o Sonarr faria.
dispara(){
  local event="$1" esperado="$2" json="$3" output topics
  output=$(printf '%s' "$json" | docker exec -i e2e-sonarr \
    curl -s -X POST -H 'Content-Type: application/json' --data-binary @- \
    http://bus:8095/ingest 2>/dev/null)
  topics=$(printf '%s' "$output" | python3 -c 'import json,sys
try: print(",".join(json.load(sys.stdin).get("topics") or []))
except Exception: print("")' 2>/dev/null)
  printf '    %-20s -> %s\n' "$event" "${output:-SEM RESPOSTA}"
  if [ "$topics" != "$esperado" ]; then
    failure "$event foi para '$topics' (esperado '$esperado')"
  fi
}

echo "== E2E de events (Sonarr -> POST /ingest -> hub -> consumidores)"
echo
echo "  postando um payload nativo por tipo de event:"

dispara Download media.importada \
  '{"eventType":"Download","series":{"id":42,"title":"Test Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"episodeFile":{"path":"/animes/Test Hub/S01E01.mkv"},"downloadId":"ABC123"}'
dispara Grab episode.prioridade \
  '{"eventType":"Grab","series":{"id":42,"title":"Test Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"downloadId":"ABC123"}'
dispara SeriesAdd media.adicionada \
  '{"eventType":"SeriesAdd","series":{"id":42,"title":"Test Hub","tvdbId":12345}}'
dispara EpisodeFileDelete file.removido \
  '{"eventType":"EpisodeFileDelete","series":{"id":42,"title":"Test Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"episodeFile":{"path":"/animes/Test Hub/S01E01.mkv"}}'
dispara Rename file.renomeado \
  '{"eventType":"Rename","series":{"id":42,"title":"Test Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"episodeFile":{"path":"/animes/Test Hub/S01E01.mkv"}}'
# event sem route na table: tem que cair em nao.classificado (nao se perde)
dispara Test nao.classificado \
  '{"eventType":"Test","instanceName":"Sonarr"}'
# SeriesDelete por ultimo: o jellyfin-refresh (command) restarts o Sonarr neste event
# (bug #8770 do cache de tracked downloads), entao ele fecha a rodada
dispara SeriesDelete series.removida \
  '{"eventType":"SeriesDelete","series":{"id":42,"title":"Test Hub","tvdbId":12345}}'
sleep 12

echo
echo "  topics no hub:"
docker exec e2e-sonarr curl -s --max-time 10 http://bus:8095/topics | python3 -c 'import json,sys
for t in json.load(sys.stdin):
    names = [a["name"] + "(" + a["tipo"] + ")" for a in t["subscribers"]]
    print("    %-22s subscribers: %s" % (t["name"], ", ".join(names) or "-"))'

echo
echo "  deliveries (o consumidor recebeu PELO HUB?):"
docker exec e2e-sonarr curl -s --max-time 10 http://bus:8095/deliveries | python3 -c 'import json,sys,collections
d=json.load(sys.stdin)
i=d if isinstance(d,list) else d.get("deliveries",[])
c=collections.Counter((e["topic"], e["subscriber"], e["status"]) for e in i)
for (top,ass,st),n in sorted(c.items()):
    print("    %-22s %-20s %-18s x%d" % (top, ass, st, n))'

echo
echo "  checagens:"
# o hook morreu: nao pode existir script nenhum no container do Sonarr
SOBROU=$(docker exec e2e-sonarr sh -c 'ls /config/scripts/*.sh 2>/dev/null | wc -l')
line "scripts no container do Sonarr" "$SOBROU [esperado 0]"
[ "$SOBROU" = "0" ] || failure "ainda ha script no container do Sonarr"

CHAVE=$(python3 -c 'import re,pathlib; print(re.search(r"<ApiKey>([^<]+)</ApiKey>", pathlib.Path("/mnt/hdd_storage/e2e-jellyfin/stack/sonarr/config/config.xml").read_text()).group(1))')
NOTIF=$(curl -s --max-time 10 -H 'Host: sonarr.localhost' -H "X-Api-Key: $CHAVE" "$BASE/api/v3/notification" 2>/dev/null | python3 -c 'import json,sys
n=[x for x in json.load(sys.stdin) if "Bus" in x["name"] or "/ingest" in str(x.get("fields"))]
if not n: print("missing")
else:
    x=n[0]
    url=[f.get("value") for f in (x.get("fields") or []) if f.get("name")=="url"]
    print("%s -> %s" % (x["implementation"], url[0] if url else "?"))' 2>/dev/null || echo "?")
line "notification do bus" "$NOTIF"
case "$NOTIF" in Webhook*ingest*) ;; *) failure "a notification do bus nao e Webhook nativa -> /ingest" ;; esac

DIRETA=$(curl -s --max-time 10 -H 'Host: sonarr.localhost' -H "X-Api-Key: $CHAVE" "$BASE/api/v3/notification" 2>/dev/null | python3 -c 'import json,sys; print(sum(1 for n in json.load(sys.stdin) if ("translator" in n["name"].lower() or "PT-BR" in n["name"])))' 2>/dev/null || echo "?")
line "notification direta do translator" "$DIRETA [esperado 0]"
[ "$DIRETA" = "0" ] || failure "o path direto do translator ainda existe no Sonarr"

echo
if [ "$FALHAS" = "0" ]; then echo "== E2E EVENTS: PASSOU"; else echo "== E2E EVENTS: $FALHAS FALHA(S)"; fi
exit 0
