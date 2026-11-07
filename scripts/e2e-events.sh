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

# Parametrizado pra rodar em qualquer projeto (o harness usa e2e-rerun-*): antes os nomes,
# a porta e o caminho do config eram chumbados no e2e-* de 32561, entao o script so' valia
# no stack "de casa".
BASE="${BASE:-http://127.0.0.1:${NGINX_ALT_PORT:-32561}}"
PRE="${NAME_PREFIX:-e2e-}"
SONARR_CT="${PRE}sonarr"
# O caminho do config e' resolvido a partir do DIRETORIO DO SCRIPT, nao do cwd de quem chamou.
#
# BUG que isto corrige (custou horas de diagnostico): era `sonarr/config/config.xml` relativo.
# O `e2e-rerun.sh` chama este E2E de um CLONE TEMPORARIO, e quem o chama pode estar em qualquer
# cwd. Com o caminho relativo, o `python3` que extrai a ApiKey levantava FileNotFoundError; como
# o script roda com `set -uo pipefail` (sem `-e`), a falha NAO abortava — a `KEY` ficava VAZIA e
# as duas ultimas checagens mediam uma requisicao sem autenticacao, reportando `?`. O `?` ainda
# escondia o motivo, entao parecia que o problema era o Sonarr/rede.
#
# Agora o default e' absoluto (derivado de $0), entao vale de qualquer cwd; `CONFIG_XML` no
# ambiente continua tendo prioridade para quem quiser apontar outro arquivo.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_XML="${CONFIG_XML:-$SCRIPT_DIR/../sonarr/config/config.xml}"
FAILURES=0
line(){ printf '  %-46s %s\n' "$1" "$2"; }
failure(){ echo "  !! FALHOU: $1"; FAILURES=$((FAILURES+1)); }

# dispara <event do Sonarr> <topic esperado> <json>
# O payload vai por stdin pro curl dentro do container: a port do hub não é publicada no
# host, então quem fala com ele está na media_net — exatamente como o Sonarr faria.
dispara(){
  local event="$1" esperado="$2" json="$3" output topics
  output=$(printf '%s' "$json" | docker exec -i "$SONARR_CT" \
    curl -s -X POST -H 'Content-Type: application/json' --data-binary @- \
    'http://hub:8095/ingest?origem=sonarr' 2>/dev/null)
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

# Espera o nginx da borda responder antes de testar.
#
# Por que isto existe: este E2E faz 2 checagens QUE PASSAM PELO NGINX (a notification do hub e o
# path do translator, ambas via `-H 'Host: sonarr.localhost'`). Quando o `e2e-rerun.sh` o chama
# logo depois do RUN 1/2 (que recriam os containers), o nginx ainda esta' subindo e as duas
# checagens leem `?` — o E2E falhava com "a notification do hub nao e Webhook nativa -> /ingest"
# mesmo com a config CORRETA (medido: rodando isolado com o stack estavel, passa; dentro do rerun
# logo apos o setup, falha). Nao era o sistema: era a corrida.
#
# Espera ate' 60s, e nao falha se nao subir: quem decide isso sao as checagens abaixo (elas
# reportam o que viram). Esperar aqui e' so' dar tempo de o stack assentar.
#
# NAO basta ser != "000": 502/503/504 tambem sao diferentes de 000 e acontecem justamente
# quando o upstream esta fora (o container fica Up, quem reinicia e' o PROCESSO do Sonarr).
# Considerar 5xx "pronto" fazia o loop sair cedo e as duas checagens via nginx medirem 502.
# Pronto = o app RESPONDEU (2xx/3xx/401/403); segue esperando em 000 e em 5xx.
SONARR_PRONTO=0
for _ in $(seq 1 60); do
  CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 -H 'Host: sonarr.localhost' \
        "$BASE/api/v3/system/status" 2>/dev/null)
  case "$CODE" in
    2*|3*|401|403) SONARR_PRONTO=1; break ;;
  esac
  sleep 1
done
if [ "$SONARR_PRONTO" != "1" ]; then
  echo "  (o Sonarr nao assentou em ~60s: ultimo HTTP ${CODE:-000} — as checagens abaixo decidem)"
fi

# Linha de base: entregas sao historicas (ficam no banco pra sempre). Sem isso, falhas de
# rodadas anteriores — de antes de um fix, por exemplo — seriam contadas como desta rodada e o
# teste falharia pra sempre num stack que ja' rodou.
BASE_ID="$(docker exec "$SONARR_CT" curl -s --max-time 10 http://hub:8095/deliveries 2>/dev/null \
  | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin); i = d if isinstance(d, list) else d.get("deliveries", [])
    print(max([e.get("id", 0) for e in i] or [0]))
except Exception: print(0)' 2>/dev/null || echo 0)"
echo "  (entregas anteriores: id <= $BASE_ID — ignoradas)"
echo
echo "  postando um payload nativo por tipo de event:"

dispara Download media.imported \
  '{"eventType":"Download","series":{"id":42,"title":"Test Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"episodeFile":{"path":"/animes/Test Hub/S01E01.mkv"},"downloadId":"ABC123"}'
dispara Grab episode.grabbed \
  '{"eventType":"Grab","series":{"id":42,"title":"Test Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"downloadId":"ABC123"}'
dispara SeriesAdd media.added \
  '{"eventType":"SeriesAdd","series":{"id":42,"title":"Test Hub","tvdbId":12345}}'
dispara EpisodeFileDelete file.removed \
  '{"eventType":"EpisodeFileDelete","series":{"id":42,"title":"Test Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"episodeFile":{"path":"/animes/Test Hub/S01E01.mkv"}}'
dispara Rename file.renamed \
  '{"eventType":"Rename","series":{"id":42,"title":"Test Hub","tvdbId":12345},"episodes":[{"seasonNumber":1,"episodeNumber":1}],"episodeFile":{"path":"/animes/Test Hub/S01E01.mkv"}}'
# event sem route na table: tem que cair em unclassified (nao se perde)
dispara Test unclassified \
  '{"eventType":"Test","instanceName":"Sonarr"}'
# SeriesDelete por ultimo: o jellyfin-refresh (command) restarts o Sonarr neste event
# (bug #8770 do cache de tracked downloads), entao ele fecha a rodada
dispara SeriesDelete series.removed \
  '{"eventType":"SeriesDelete","series":{"id":42,"title":"Test Hub","tvdbId":12345}}'
sleep 12

echo
echo "  topics no hub:"
docker exec "$SONARR_CT" curl -s --max-time 10 http://hub:8095/topics | python3 -c 'import json,sys
for t in json.load(sys.stdin):
    names = [a["name"] + "(" + a.get("kind", "?") + ")" for a in t["subscribers"]]
    print("    %-22s subscribers: %s" % (t["name"], ", ".join(names) or "-"))'

echo
echo "  deliveries (o consumidor recebeu PELO HUB?):"
docker exec "$SONARR_CT" curl -s --max-time 10 http://hub:8095/deliveries | python3 -c 'import json,sys,collections
d=json.load(sys.stdin)
i=d if isinstance(d,list) else d.get("deliveries",[])
c=collections.Counter((e["topic"], e["subscriber"], e["status"]) for e in i)
for (top,ass,st),n in sorted(c.items()):
    print("    %-22s %-20s %-18s x%d" % (top, ass, st, n))
ruins = [e for e in i if e["status"] not in ("delivered", "pending", "delivering")]
if ruins:
    print()
    print("  motivo das entregas que nao assentaram (last_error do hub):")
    for e in ruins:
        err = (e.get("last_error") or "-").replace("\n", " ")[:240]
        print("    !! %-18s %-20s %-16s %s" % (e["topic"], e["subscriber"], e["status"], err))'

echo
echo "  aguardando as entregas assentarem (executor roda um container por command):"
ACABOU=0
for _ in $(seq 1 40); do
  docker exec "$SONARR_CT" curl -s --max-time 10 http://hub:8095/deliveries > /tmp/.ev-deliv.json 2>/dev/null || true
  ACABOU=$(BASE_ID="$BASE_ID" python3 - <<'PY' 2>/dev/null || echo 0
import json, os
try:
    d = json.load(open("/tmp/.ev-deliv.json"))
except Exception:
    print(0); raise SystemExit
i = d if isinstance(d, list) else d.get("deliveries", [])
base = int(os.environ.get("BASE_ID") or 0)
if base:
    i = [e for e in i if e.get("id", 0) > base]
print(sum(1 for e in i if e.get("status") in ("pending", "delivering")))
PY
)
  [ "$ACABOU" = "0" ] && break
  sleep 5
done
[ "$ACABOU" = "0" ] && echo "    todas assentaram" || echo "    ainda $ACABOU em voo apos ~3min"

# A prova de que o executor CONSEGUIU rodar: as entregas por `command` tem que terminar em
# `delivered`. Sem isso o teste so' mostrava o status: as 4 falhavam com "SONARR_API_KEY nao
# definido" (a chave nunca chegava ao hub) e o RUN 4 passava sorrindo.
NOVAIS="$(BASE_ID="$BASE_ID" python3 - <<'PY' 2>/dev/null || echo "?"
import json, collections, os
try:
    d = json.load(open("/tmp/.ev-deliv.json"))
except Exception:
    print("?"); raise SystemExit
i = d if isinstance(d, list) else d.get("deliveries", [])
base = int(os.environ.get("BASE_ID") or 0)
if base:
    i = [e for e in i if e.get("id", 0) > base]
c = collections.Counter(e.get("status") for e in i)
print(" ".join("%s=%d" % kv for kv in sorted(c.items())))
PY
)"
line "status das entregas" "$NOVAIS"
PERM=$(BASE_ID="$BASE_ID" python3 - <<'PY' 2>/dev/null || echo 0
import json, os
try:
    d = json.load(open("/tmp/.ev-deliv.json"))
except Exception:
    print(0); raise SystemExit
i = d if isinstance(d, list) else d.get("deliveries", [])
base = int(os.environ.get("BASE_ID") or 0)
if base:
    i = [e for e in i if e.get("id", 0) > base]
print(sum(1 for e in i if e.get("status") == "permanent_failure"))
PY
)
[ "$PERM" = "0" ] || failure "$PERM entrega(s) em permanent_failure (o executor nao rodou — ApiKey/rede do hub?)"
CMD_FALHA=$(BASE_ID="$BASE_ID" python3 - <<'PY' 2>/dev/null || echo 0
import json, os
try:
    d = json.load(open("/tmp/.ev-deliv.json"))
except Exception:
    print(0); raise SystemExit
i = d if isinstance(d, list) else d.get("deliveries", [])
base = int(os.environ.get("BASE_ID") or 0)
if base:
    i = [e for e in i if e.get("id", 0) > base]
# subscriber de `command` que nao chegou em delivered (exclui os temporarios em retry)
print(sum(1 for e in i if e.get("kind") == "command"
          and e.get("status") not in ("delivered", "pending", "delivering")))
PY
)
[ "$CMD_FALHA" = "0" ] || failure "$CMD_FALHA entrega(s) por command nao chegaram em delivered"

echo
echo "  checagens:"
# o hook morreu: nao pode existir script nenhum no container do Sonarr
SOBROU=$(docker exec "$SONARR_CT" sh -c 'ls /config/scripts/*.sh 2>/dev/null | wc -l')
line "scripts no container do Sonarr" "$SOBROU [esperado 0]"
[ "$SOBROU" = "0" ] || failure "ainda ha script no container do Sonarr"

KEY=$(python3 -c "import re,pathlib,sys; print(re.search(r'<ApiKey>([^<]+)</ApiKey>', pathlib.Path(sys.argv[1]).read_text()).group(1))" "$CONFIG_XML")

# As duas checagens abaixo passam pelo nginx. O `|| echo "?"` original ESCONDIA o motivo da
# falha: `?` tanto faz se o nginx devolveu 502 (upstream ainda subindo) quanto se o curl nao
# alcancou a porta. Foi assim que o RUN 4 falhou duas vezes sem eu saber POR QUE — mesmo problema
# de instrumento que apareceu no E13 (janela do `?limite=`) e no E14 (status da delivery que nao
# e' o estado atual). Agora o codigo HTTP e' reportado junto: `?` nunca mais esconde um 502.
http_code() { # http_code <url> — COM a key, senao o proprio diagnostico mede 401 e mente
  local url="$1"
  curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H 'Host: sonarr.localhost' \
    -H "X-Api-Key: $KEY" "$url" 2>/dev/null
}

# Um restart do processo do Sonarr pode devolver 502 transitorio nas duas leituras abaixo.
# O criterio NAO muda: so' a medicao vira resiliente. Se a tentativa devolver `?` (nao veio
# JSON valido — tipicamente corpo de 5xx), tenta de novo ate' 5x com 3s entre elas e usa o
# ULTIMO resultado. Se persistir, o FAIL sai como antes, com o HTTP no lugar do `?`.
tenta_notif(){ # tenta_notif <funcao> — insiste em `?` por ate' 5 tentativas
  local out=""
  for tentativa in $(seq 1 5); do
    out="$("$@" 2>/dev/null)"
    [ "$out" != "?" ] && break
    [ "$tentativa" = "5" ] && break
    sleep 3
  done
  printf '%s' "$out"
}
notif_hub(){ curl -s --max-time 10 -H 'Host: sonarr.localhost' -H "X-Api-Key: $KEY" "$BASE/api/v3/notification" 2>/dev/null | python3 -c 'import json,sys
n=[x for x in json.load(sys.stdin) if "Hub" in x["name"] or "/ingest" in str(x.get("fields"))]
if not n: print("missing")
else:
    x=n[0]
    url=[f.get("value") for f in (x.get("fields") or []) if f.get("name")=="url"]
    print("%s -> %s" % (x["implementation"], url[0] if url else "?"))' 2>/dev/null || echo "?"; }
notif_direta(){ curl -s --max-time 10 -H 'Host: sonarr.localhost' -H "X-Api-Key: $KEY" "$BASE/api/v3/notification" 2>/dev/null | python3 -c 'import json,sys; print(sum(1 for n in json.load(sys.stdin) if ("translator" in n["name"].lower() or "PT-BR" in n["name"])))' 2>/dev/null || echo "?"; }

NOTIF=$(tenta_notif notif_hub)
if [ "$NOTIF" = "?" ]; then
  # o `?` sozinho nao diz nada: registra o que o nginx devolveu para o diagnostico ser possivel
  NOTIF="? (HTTP $(http_code "$BASE/api/v3/notification"))"
fi
line "notification do hub" "$NOTIF"
case "$NOTIF" in Webhook*ingest*) ;; *) failure "a notification do hub nao e Webhook nativa -> /ingest" ;; esac

DIRETA=$(tenta_notif notif_direta)
if [ "$DIRETA" = "?" ]; then
  DIRETA="? (HTTP $(http_code "$BASE/api/v3/notification"))"
fi
line "notification direta do translator" "$DIRETA [esperado 0]"
[ "$DIRETA" = "0" ] || failure "o path direto do translator ainda existe no Sonarr"

echo
if [ "$FAILURES" = "0" ]; then
  echo "== E2E EVENTS: PASSOU"
  exit 0
fi
echo "== E2E EVENTS: $FAILURES FALHA(S)"
exit 1
