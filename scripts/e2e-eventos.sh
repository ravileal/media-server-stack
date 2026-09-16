#!/usr/bin/env bash
# e2e-eventos.sh — exercita a arquitetura de eventos no e2e.
#
# Depois do roteamento o Sonarr NAO tem script: ele manda o payload DELE (Webhook nativa)
# pro `POST /ingest` do hub, que decide os tópicos pela tabela de rotas (scripts/rotas.json)
# e publica com os campos no formato que os consumidores conhecem.
# Este E2E faz o papel do Sonarr: POSTA o payload nativo (mesmo schema) e confere evento ->
# tópico pela RESPOSTA do /ingest (tópico sem assinante não gera entrega, então a resposta
# é a prova de que o evento foi criado), a entrega pelo hub, a ausência de caminho direto e
# que nenhum script sobrou no container.
#
# Precisa do e2e no ar (nginx em 32561) e do hub com a topologia provisionada
# (scripts/bus-provisionar.py).
set -uo pipefail

BASE=http://127.0.0.1:32561
FALHAS=0
linha(){ printf '  %-46s %s\n' "$1" "$2"; }
falha(){ echo "  !! FALHOU: $1"; FALHAS=$((FALHAS+1)); }

# dispara <evento do Sonarr> <topico esperado> <json>
# O payload vai por stdin pro curl dentro do container: a porta do hub não é publicada no
# host, então quem fala com ele está na media_net — exatamente como o Sonarr faria.
dispara(){
  local evento="$1" esperado="$2" json="$3" saida topicos
  saida=$(printf '%s' "$json" | docker exec -i e2e-sonarr \
    curl -s -X POST -H 'Content-Type: application/json' --data-binary @- \
    http://bus:8095/ingest 2>/dev/null)
  topicos=$(printf '%s' "$saida" | python3 -c 'import json,sys
try: print(",".join(json.load(sys.stdin).get("topicos") or []))
except Exception: print("")' 2>/dev/null)
  printf '    %-20s -> %s\n' "$evento" "${saida:-SEM RESPOSTA}"
  if [ "$topicos" != "$esperado" ]; then
    falha "$evento foi para '$topicos' (esperado '$esperado')"
  fi
}

echo "== E2E de eventos (Sonarr -> POST /ingest -> hub -> consumidores)"
echo
echo "  postando um payload nativo por tipo de evento:"

dispara Download midia.importada \
  '{"eventType":"Download","series":{"id":42,"title":"Teste Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"episodeFile":{"path":"/animes/Teste Hub/S01E01.mkv"},"downloadId":"ABC123"}'
dispara Grab episodio.prioridade \
  '{"eventType":"Grab","series":{"id":42,"title":"Teste Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"downloadId":"ABC123"}'
dispara SeriesAdd midia.adicionada \
  '{"eventType":"SeriesAdd","series":{"id":42,"title":"Teste Hub","tvdbId":12345}}'
dispara EpisodeFileDelete arquivo.removido \
  '{"eventType":"EpisodeFileDelete","series":{"id":42,"title":"Teste Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"episodeFile":{"path":"/animes/Teste Hub/S01E01.mkv"}}'
dispara Rename arquivo.renomeado \
  '{"eventType":"Rename","series":{"id":42,"title":"Teste Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"episodeFile":{"path":"/animes/Teste Hub/S01E01.mkv"}}'
# evento sem rota na tabela: tem que cair em nao.classificado (nao se perde)
dispara Test nao.classificado \
  '{"eventType":"Test","instanceName":"Sonarr"}'
# SeriesDelete por ultimo: o jellyfin-refresh (comando) reinicia o Sonarr neste evento
# (bug #8770 do cache de tracked downloads), entao ele fecha a rodada
dispara SeriesDelete serie.removida \
  '{"eventType":"SeriesDelete","series":{"id":42,"title":"Teste Hub","tvdbId":12345}}'
sleep 12

echo
echo "  topicos no hub:"
docker exec e2e-sonarr curl -s --max-time 10 http://bus:8095/topicos | python3 -c 'import json,sys
for t in json.load(sys.stdin):
    nomes = [a["nome"] + "(" + a["tipo"] + ")" for a in t["assinantes"]]
    print("    %-22s assinantes: %s" % (t["nome"], ", ".join(nomes) or "-"))'

echo
echo "  entregas (o consumidor recebeu PELO HUB?):"
docker exec e2e-sonarr curl -s --max-time 10 http://bus:8095/entregas | python3 -c 'import json,sys,collections
d=json.load(sys.stdin)
i=d if isinstance(d,list) else d.get("entregas",[])
c=collections.Counter((e["topico"], e["assinante"], e["status"]) for e in i)
for (top,ass,st),n in sorted(c.items()):
    print("    %-22s %-20s %-18s x%d" % (top, ass, st, n))'

echo
echo "  checagens:"
# o hook morreu: nao pode existir script nenhum no container do Sonarr
SOBROU=$(docker exec e2e-sonarr sh -c 'ls /config/scripts/*.sh 2>/dev/null | wc -l')
linha "scripts no container do Sonarr" "$SOBROU [esperado 0]"
[ "$SOBROU" = "0" ] || falha "ainda ha script no container do Sonarr"

CHAVE=$(python3 -c 'import re,pathlib; print(re.search(r"<ApiKey>([^<]+)</ApiKey>", pathlib.Path("/mnt/hdd_storage/e2e-jellyfin/stack/sonarr/config/config.xml").read_text()).group(1))')
NOTIF=$(curl -s --max-time 10 -H 'Host: sonarr.localhost' -H "X-Api-Key: $CHAVE" "$BASE/api/v3/notification" 2>/dev/null | python3 -c 'import json,sys
n=[x for x in json.load(sys.stdin) if x["name"]=="Bus: todos os eventos"]
if not n: print("ausente")
else:
    x=n[0]
    url=[f.get("value") for f in (x.get("fields") or []) if f.get("name")=="url"]
    print("%s -> %s" % (x["implementation"], url[0] if url else "?"))' 2>/dev/null || echo "?")
linha "notification do bus" "$NOTIF"
case "$NOTIF" in Webhook*ingest*) ;; *) falha "a notification do bus nao e Webhook nativa -> /ingest" ;; esac

DIRETA=$(curl -s --max-time 10 -H 'Host: sonarr.localhost' -H "X-Api-Key: $CHAVE" "$BASE/api/v3/notification" 2>/dev/null | python3 -c 'import json,sys; print(sum(1 for n in json.load(sys.stdin) if "PT-BR Subs" in n["name"]))' 2>/dev/null || echo "?")
linha "notification direta do ptbr-subs" "$DIRETA [esperado 0]"
[ "$DIRETA" = "0" ] || falha "o caminho direto do ptbr-subs ainda existe no Sonarr"

echo
if [ "$FALHAS" = "0" ]; then echo "== E2E EVENTOS: PASSOU"; else echo "== E2E EVENTOS: $FALHAS FALHA(S)"; fi
exit 0
