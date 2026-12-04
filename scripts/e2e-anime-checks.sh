#!/usr/bin/env bash
# e2e-anime-checks.sh — a bateria de checagens do flavor ANIME=1 (33 asserts), SEM ciclo de vida.
#
# Nao sobe e nao derruba nada: recebe do driver (scripts/e2e-tc.mjs) o stack que ele subiu por
# Testcontainers e mede o MESMO contrato de antes — os 32 asserts de sempre mais o do ingress
# pelo nome, com as mesmas mensagens.
# O driver e' quem copia o repo para /tmp/e2e-<id>, roda o setup, sobe/derruba os containers e
# garante o teardown; aqui ficou so' o que prova comportamento:
#
#   RUN 1  log do setup do zero (hook do transmission + guards do Sonarr + "== Pronto ==")
#   RUN 2  log do re-run idempotente (flags herdadas do .env) + o .env resultante
#   RUN 3  estado: containers, Sonarr/seerr estacionados, rotas do nginx, events.json, hook,
#          hub com download.completed, DB do tracker, gate ANIME_API_URL
#   RUN 4  fluxo real: release -> queue -> download.queued -> transmission-add -> torrent
#          completo -> script-torrent-done -> hub download.completed -> importer -> arquivo na
#          biblioteca -> media.imported -> command jellyfin-refresh
#
# Env (o driver exporta tudo; nenhum default aponta para um stack vivo):
#   E2E_WORK_DIR      /tmp/e2e-<id>            (fixtures e arquivos temporarios do RUN 4)
#   E2E_STACK_DIR     <work>/stack             (clone do repo que o setup provisionou)
#   E2E_MEDIA_DIR     <work>/animes            (biblioteca DESTA execucao)
#   E2E_DOWNLOAD_DIR  <work>/dl                (downloads DESTA execucao)
#   E2E_PREFIX        <projeto>-               (NAME_PREFIX dos containers)
#   E2E_STACK         jellyfin                 (flavor testado)
#   E2E_BASE_URL      http://127.0.0.1:<porta> (nginx publicado da execucao)
#   E2E_RUN1_LOG / E2E_RUN2_LOG                (logs dos dois setup)
#   E2E_RUN1_EXIT / E2E_RUN2_EXIT              (exit code de cada setup)
set -uo pipefail

for _v in E2E_WORK_DIR E2E_STACK_DIR E2E_MEDIA_DIR E2E_DOWNLOAD_DIR E2E_PREFIX E2E_STACK \
          E2E_BASE_URL E2E_RUN1_LOG E2E_RUN2_LOG E2E_RUN1_EXIT E2E_RUN2_EXIT; do
  if [ -z "${!_v:-}" ]; then
    echo "ERRO: $_v nao definido — esta bateria nao sobe stack; rode pelo driver (node scripts/e2e-tc.mjs)." >&2
    exit 2
  fi
done

WORK="$E2E_WORK_DIR"
STACK_DIR="$E2E_STACK_DIR"
MEDIA_DIR="$E2E_MEDIA_DIR"
DOWNLOAD_DIR="$E2E_DOWNLOAD_DIR"
NAME_PREFIX="$E2E_PREFIX"
STACK="$E2E_STACK"
BASE="$E2E_BASE_URL"
RUN1_LOG="$E2E_RUN1_LOG"
RUN2_LOG="$E2E_RUN2_LOG"
RUN1_EXIT="$E2E_RUN1_EXIT"
RUN2_EXIT="$E2E_RUN2_EXIT"

PASS=0
FAIL=0
line() { printf '  %-52s %s\n' "$1" "$2"; }
ok() { line "$1" "ok"; PASS=$((PASS + 1)); }
failure() { echo "  !! FALHOU: $1"; FAIL=$((FAIL + 1)); }

# --- RUN 1: deploy do zero -----------------------------------------------------------
# O ciclo de vida e' do driver; o assert continua sendo o do log do setup: chegou em
# "== Pronto ==" e as tres provas de FIACAO que so' o setup produz (e que podem sumir em silencio).
if [ "$RUN1_EXIT" = "0" ]; then
  falta1=""
  grep -q "transmission: script-torrent-done -> /config/on-torrent-done.sh" "$RUN1_LOG" \
    || falta1="hook-transmission"
  grep -q "secao 9/10 (espera + customize) pulada" "$RUN1_LOG" || falta1="$falta1 secao-sonarr"
  grep -q "SONARR_API_KEY nao se aplica" "$RUN1_LOG" || falta1="$falta1 apikey-sonarr"
  if [ -z "$falta1" ]; then
    ok "RUN 1 (setup do zero -> Pronto, hook + guards do Sonarr no log)"
  else
    failure "RUN 1 sem os marcos esperados (faltou:$falta1)"
  fi
else
  failure "RUN 1 (setup do zero com ANIME=1)"
fi

# --- RUN 2: re-run, flags so' do .env ------------------------------------------------
if [ "$RUN2_EXIT" = "0" ]; then
  falta2=""
  grep -q "biblioteca 'Animes' ja existe" "$RUN2_LOG" || falta2="biblioteca-jellyfin"
  grep -q "ANIME=1" "$STACK_DIR/.env" || falta2="$falta2 env-anime"
  grep -q "^ANIME_IMAGE=" "$STACK_DIR/.env" || falta2="$falta2 env-anime-image"
  if [ -z "$falta2" ]; then
    ok "RUN 2 (re-run idempotente: flags herdadas do .env, biblioteca 'ja existe')"
  else
    failure "RUN 2 sem os marcos de idempotencia (faltou:$falta2)"
  fi
else
  failure "RUN 2 (re-run com ANIME=1)"
fi

# --- RUN 3: estado -----------------------------------------------------------------
echo ""
echo "########## RUN 3 (estado) ##########"
cd "$STACK_DIR" || exit 1
PRE="$NAME_PREFIX"

# 3a. Sonarr/seerr estacionados: o compose nem os lista, e nenhum container deles existe.
# O .env do clone ja carrega o COMPOSE_FILE deste deploy, entao `docker compose` sem -f usa
# exatamente o que o setup gravou (mesmo caminho de quem digita `docker compose ps` no stack).
SERVICOS="$(docker compose config --services 2>/dev/null | sort | tr '\n' ' ')"
case " $SERVICOS " in
  *" sonarr "*) failure "sonarr ainda no modelo do compose com ANIME=1 ($SERVICOS)" ;;
  *" seerr "*) failure "seerr ainda no modelo do compose com ANIME=1 ($SERVICOS)" ;;
  *" anime-tracker "*) ok "compose do flavor: $SERVICOS" ;;
  *) failure "anime-tracker ausente do modelo do compose ($SERVICOS)" ;;
esac
for ct in sonarr seerr; do
  if docker inspect "${PRE}${ct}" >/dev/null 2>&1; then
    failure "container ${PRE}${ct} existe (deveria estar estacionado)"
  fi
done
# O escape hatch tem de continuar funcionando: o mesmo par volta com --profile series.
# Comparacao por `case` e nao `printf | grep -q`: o script roda com pipefail e o grep -q fecha o
# pipe antes do printf terminar (SIGPIPE = 141), o que fazia a checagem reprovar um config correto.
SERIES="$(docker compose --profile series config --services 2>/dev/null | sort | tr '\n' ' ')"
falta_series=""
case " $SERIES " in *" sonarr "*) ;; *) falta_series="sonarr" ;; esac
case " $SERIES " in *" seerr "*) ;; *) falta_series="$falta_series seerr" ;; esac
if [ -z "$falta_series" ]; then
  ok "--profile series devolve sonarr + seerr"
else
  failure "--profile series nao devolve:$falta_series ($SERIES)"
fi

# 3b. Containers do flavor de pe.
for ct in anime-tracker hub transmission nginx "$STACK"; do
  st="$(docker inspect -f '{{.State.Status}}' "${PRE}${ct}" 2>/dev/null || true)"
  [ "$st" = running ] && ok "container ${PRE}${ct} running" || failure "container ${PRE}${ct} nao esta' running (estado: '${st:-ausente}')"
done
ARQ_ST="$(docker inspect -f '{{.State.Health.Status}}' "${PRE}anime-tracker" 2>/dev/null || true)"
[ "$ARQ_ST" = healthy ] && ok "anime-tracker healthy" || failure "anime-tracker sem healthcheck ok (estado: '${ARQ_ST:-?}')"
# Diagnostico da api: com ela fora do ar, o estado (restarting/unhealthy) nao diz POR QUE, e a unica
# prova mora no log do container — que este script nunca imprimiu, e por isso a lane passou uma
# rodada inteira sem dizer que o SQLite nao abria o bind (SQLITE_CANTOPEN). Sai so' no caso ruim: o
# caminho verde continua com a mesma saida de antes.
if [ "$ARQ_ST" != healthy ]; then
  echo "  --- ${PRE}anime-tracker: estado + logs (o 'por que' da falha) ---"
  docker inspect -f '    status={{.State.Status}} exit={{.State.ExitCode}} restarts={{.RestartCount}} started={{.State.StartedAt}}' \
    "${PRE}anime-tracker" 2>/dev/null || true
  docker inspect -f '{{range .Mounts}}    mount {{.Source}} -> {{.Destination}}{{println}}{{end}}' \
    "${PRE}anime-tracker" 2>/dev/null || true
  ls -lnd anime-data 2>/dev/null | sed 's/^/    dono do bind: /' || true
  docker logs --tail 40 "${PRE}anime-tracker" 2>&1 | sed 's/^/    | /' || true
fi

# 3c. Rotas: o tracker atende, e as duas rotas estacionadas dao 502 (servico fora do projeto).
code_rota() { curl -s -o /dev/null -w '%{http_code}' --max-time 20 -H "Host: $1" "$BASE/"; }
C_ANIME="$(code_rota anime.localhost)"
[ "$C_ANIME" = 200 ] && ok "rota anime.localhost -> 200" || failure "anime.localhost respondeu $C_ANIME (esperado 200)"
C_SON="$(code_rota sonarr.localhost)"
[ "$C_SON" = 502 ] && ok "rota sonarr.localhost -> 502 (estacionado)" || failure "sonarr.localhost respondeu $C_SON (esperado 502)"
C_SEERR="$(code_rota seerr.localhost)"
[ "$C_SEERR" = 502 ] && ok "rota seerr.localhost -> 502 (estacionado)" || failure "seerr.localhost respondeu $C_SEERR (esperado 502)"

# 3c2. O INGRESS PELO NOME. As rotas acima mandam o Host na mao para a porta publicada, o que prova o
# vhost mas nao o nome: nada la' resolve `anime.localhost`. Aqui a requisicao e' feita pelo NOME, nos
# dois caminhos que a stack real usa — host (`--resolve anime.localhost:<porta>:127.0.0.1`, o Host sai
# da URL) e rede do run (`http://nginx:80`, o nome do servico do ingress, com Host: anime.localhost).
# O probe e' um script proprio: a prova de que ele denuncia um vhost quebrado roda ELE, nao uma copia.
INGRESS_OUT="$(bash "$(dirname "${BASH_SOURCE[0]}")/e2e-ingress-probe.sh" "$BASE" "$PRE" 2>&1)"
INGRESS_RC=$?
if [ "$INGRESS_RC" -eq 0 ]; then
  ok "ingress por nome: anime.localhost:${BASE##*:} e http://nginx/health -> 200"
else
  failure "ingress por nome falhou ($INGRESS_OUT; esperado host=200 net=200)"
fi

# 3d. events.json do deploy: download.* dentro, commands do Sonarr fora.
EV_CHECK="$(python3 - ./events.json <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
subs = {}
for topic, body in (data.get("topics") or {}).items():
    for sub in body.get("subscribers") or []:
        subs.setdefault(topic, []).append(sub.get("command") or sub.get("url") or "")
falhas = []
if "download.completed" not in subs:
    falhas.append("sem download.completed")
elif not any("anime-tracker" in s for s in subs["download.completed"]):
    falhas.append("download.completed sem o webhook do tracker")
if "torrent.watchdog.tick" not in subs:
    falhas.append("sem torrent.watchdog.tick")
for topico, lista in subs.items():
    for nome in ("license-br", "prioritize-episodes", "progressive-import"):
        if nome in lista:
            falhas.append(f"{nome} em {topico}")
if "transmission" not in (data.get("producers") or {}):
    falhas.append("sem producer transmission")
print("|".join(falhas))
PY
)"
[ -z "$EV_CHECK" ] && ok "events.json do flavor (download.* dentro, commands do Sonarr fora)" || failure "events.json: $EV_CHECK"

# 3e. Hook do transmission no settings.json do clone.
python3 - transmission/config/settings.json <<'PY' && ok "transmission: script-torrent-done ligado em /config/on-torrent-done.sh" || failure "settings.json sem script-torrent-done-enabled/true + filename"
import json, sys
cfg = json.load(open(sys.argv[1]))
sys.exit(0 if cfg.get("script-torrent-done-enabled") is True
         and cfg.get("script-torrent-done-filename") == "/config/on-torrent-done.sh" else 1)
PY

# 3f. Hub: de pe e com o topico do fluxo; e o DB do tracker existe (o bind foi criado pelo setup).
HUB_TOPICS="$(docker exec "${PRE}transmission" curl -s --max-time 15 http://hub:8095/topics 2>/dev/null || true)"
case "$HUB_TOPICS" in
  *download.completed*) ok "hub: /topics tem download.completed" ;;
  *) failure "hub: /topics sem download.completed ($(printf '%s' "$HUB_TOPICS" | head -c 120))" ;;
esac
if [ -f anime-data/anime-tracker.db ]; then
  ok "anime-data/anime-tracker.db criado (bind do ./anime-data)"
else
  failure "anime-data/anime-tracker.db nao existe"
fi

# 3g. Gate da linha cancelada (T31.2-A): o `transmission-add` so' consegue perguntar o estado
# da linha quando recebe a URL da api, e o contrato inteiro mora num arquivo so': a FLAG no
# docker-compose.hub.yml (`--executor-env ANIME_API_URL`, porque `command` de override REPLACE a
# lista do base) e o DEFAULT do valor no MESMO file, colado na flag. Faltando qualquer um, o gate
# nasce desligado e silencioso em TODO deploy: e' o tipo de buraco que nao aparece em log nenhum,
# por isso o e2e olha o estado do container, nao a intencao do arquivo.
HUB_CMD="$(docker inspect -f '{{json .Config.Cmd}}' "${PRE}hub" 2>/dev/null || true)"
HUB_ENV="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${PRE}hub" 2>/dev/null || true)"
case "$HUB_CMD" in
  *'"ANIME_API_URL"'*) ok "hub: --executor-env ANIME_API_URL no command" ;;
  *) failure "hub sem --executor-env ANIME_API_URL no command ($(printf '%s' "$HUB_CMD" | head -c 120))" ;;
esac
case "$HUB_ENV" in
  *"ANIME_API_URL=http://anime-tracker:8481"*) ok "hub: ANIME_API_URL=http://anime-tracker:8481 (gate do transmission-add ligado)" ;;
  *) failure "hub sem ANIME_API_URL do anime-tracker — gate da linha cancelada fica desligado" ;;
esac

# --- RUN 4: fluxo real -------------------------------------------------------------
# Um release de verdade atravessa o stack inteiro:
#   serie+release -> POST /api/v1/queue -> download.queued -> command transmission-add ->
#   torrent 100% -> script-torrent-done -> hub download.completed -> importer do tracker ->
#   arquivo na biblioteca -> media.imported -> command do refresh do media server
#
# O fixture e' um MKV de 2s (video + audio + legenda EN), construido com ffmpeg e conferido a
# 100% pelo proprio Transmission: nenhum peer, nenhum tracker externo, bytes estaveis. A serie
# entra com autoDownload=false de proposito — com o default o POST dispara busca no indexer e o
# stack comeca a baixar um release real (medido: 582 MB no meio de uma rodada).
echo ""
echo "########## RUN 4 (fluxo: release -> import -> refresh) ##########"
HUB_DB="$STACK_DIR/hub-data/event-hub.db"
ANIME_DB="$STACK_DIR/anime-data/anime-tracker.db"
TR="${PRE}transmission"
DL="$DOWNLOAD_DIR/anime"
LIB="$MEDIA_DIR"
FIXTURE_NAME='[E2E] Yagate Kimi ni Naru - S01E01 (1080p) [E2E0001].mkv'
RELEASE_GUID='e2e:stack:fixture'
ANILIST_ID=101573
hub_get() { docker exec "$TR" curl -s --max-time 15 "http://hub:8095$1"; }
tracker_get() { curl -s -H 'Host: anime.localhost' "$BASE$1"; }

# 4a. fixture (MKV de 2s) + torrent com infohash estavel
mkdir -p "$DL" "$LIB"
if [ ! -s "$DL/$FIXTURE_NAME" ]; then
  cat > "$WORK/fixture-en.srt" <<'EOF'
1
00:00:00,000 --> 00:00:00,500
Where are you going now?

2
00:00:00,500 --> 00:00:01,000
I am not ready yet.
EOF
  ffmpeg -hide_banner -loglevel error -y \
    -f lavfi -i 'testsrc=size=320x240:rate=10:duration=2' \
    -f lavfi -i 'anullsrc=channel_layout=mono:sample_rate=48000' \
    -i "$WORK/fixture-en.srt" \
    -map 0:v:0 -map 1:a:0 -map 2:s:0 -t 2 \
    -c:v libx264 -preset veryfast -crf 30 -pix_fmt yuv420p -threads 1 \
    -c:a aac -b:a 32k -ac 1 -ar 48000 -c:s srt \
    -metadata:s:v:0 language=und -metadata:s:a:0 language=und \
    -metadata:s:s:0 language=eng -metadata:s:s:0 title='English' \
    -map_metadata -1 -fflags +bitexact -flags +bitexact -f matroska "$DL/$FIXTURE_NAME"
fi
FIXTURE_BYTES="$(stat -c %s "$DL/$FIXTURE_NAME" 2>/dev/null || echo 0)"
FIXTURE_SHA="$(sha256sum "$DL/$FIXTURE_NAME" | cut -d' ' -f1)"
if [ "$FIXTURE_BYTES" -gt 1000 ] && [ "$FIXTURE_BYTES" -lt 409600 ]; then
  ok "fixture ($FIXTURE_BYTES bytes, sha ${FIXTURE_SHA:0:12}…)"
else
  failure "fixture invalida ($FIXTURE_BYTES bytes, cap 409600)"
fi
docker exec "$TR" transmission-create -o /tmp/anime-fixture.torrent \
  -t "http://127.0.0.1:9091/announce" "/downloads/anime/$FIXTURE_NAME" >/dev/null 2>&1 || true
INFO_HASH="$(docker exec "$TR" transmission-show /tmp/anime-fixture.torrent 2>/dev/null \
  | sed -n 's/^ *Hash v1: *//p' | tr -d '\r' | head -1)"
case "$INFO_HASH" in
  [0-9a-fA-F][0-9a-fA-F]*) ok "torrent criado (hash ${INFO_HASH:0:12}…)" ;;
  *) failure "transmission-create nao produziu infohash ('$INFO_HASH')" ;;
esac

# 4b. serie + release (a release nao tem endpoint de criacao: vem da busca no indexer; aqui a
# linha entra no SQLite do tracker como o proprio sandbox do anime-tracker faz)
SC="$(curl -sS -o /dev/null -w '%{http_code}' -X POST -H 'Host: anime.localhost' \
  -H 'content-type: application/json' \
  -d "{\"anilistId\":$ANILIST_ID,\"autoDownload\":false}" "$BASE/api/v1/series")"
case "$SC" in
  201|409) ok "serie seedada via API (POST /api/v1/series -> $SC)" ;;
  *) failure "POST /api/v1/series -> $SC" ;;
esac
SERIES_ID="$(tracker_get /api/v1/series | python3 -c "
import json,sys
try: rows = json.load(sys.stdin)
except Exception: rows = []
print(next((r['id'] for r in rows if int(r.get('anilistId', 0)) == $ANILIST_ID), ''))" 2>/dev/null)"
if [ -n "$SERIES_ID" ]; then
  ok "serie $SERIES_ID (anilist $ANILIST_ID)"
  curl -sS -o /dev/null -X PATCH -H 'Host: anime.localhost' -H 'content-type: application/json' \
    -d '{"autoDownload":false}' "$BASE/api/v1/series/$SERIES_ID" || true
else
  failure "serie nao apareceu em /api/v1/series"
fi
sqlite3 "$ANIME_DB" <<SQL >/dev/null 2>&1 || true
.bail on
.timeout 5000
INSERT INTO releases (series_id, indexer, title, guid, info_hash, size, seeders, category, parsed, score, verdict, rejected_reason, reasons, fetched_at)
SELECT $SERIES_ID, 'nyaa', '$FIXTURE_NAME', '$RELEASE_GUID', lower('$INFO_HASH'), $FIXTURE_BYTES, 5, '1_2',
       '{"season":1,"episodes":[1],"resolution":"1080p","group":"E2E"}', 90, 'accepted', NULL, '[]',
       strftime('%Y-%m-%dT%H:%M:%fZ','now')
WHERE NOT EXISTS (SELECT 1 FROM releases WHERE guid = '$RELEASE_GUID');
UPDATE releases SET series_id = $SERIES_ID, title = '$FIXTURE_NAME', info_hash = lower('$INFO_HASH'),
       size = $FIXTURE_BYTES, verdict = 'accepted', rejected_reason = NULL WHERE guid = '$RELEASE_GUID';
DELETE FROM blocklist WHERE info_hash = lower('$INFO_HASH');
SQL
RELEASE_ID="$(sqlite3 "$ANIME_DB" "SELECT id FROM releases WHERE guid = '$RELEASE_GUID';" 2>/dev/null)"
[ -n "$RELEASE_ID" ] && ok "release $RELEASE_ID seedada no SQLite do tracker" \
  || failure "release sem id (seed SQL falhou)"

# 4c. queue -> download.queued -> transmission-add (o estado da delivery e' a prova de que o
# command rodou; o torrent em si entra como magnet e pode demorar a aparecer na lista)
BASELINE="$(sqlite3 "file:$HUB_DB?mode=ro" "SELECT coalesce(max(id),0) FROM events;" 2>/dev/null || echo 0)"
QC="$(curl -sS -o "$WORK/queue.json" -w '%{http_code}' -X POST -H 'Host: anime.localhost' \
  -H 'content-type: application/json' -d "{\"releaseId\":$RELEASE_ID}" "$BASE/api/v1/queue")"
QUEUE_ID="$(python3 -c "import json;print(json.load(open('$WORK/queue.json')).get('id',''))" 2>/dev/null)"
case "$QC" in
  202|200) ok "queue item $QUEUE_ID (POST /api/v1/queue -> $QC)" ;;
  *) failure "POST /api/v1/queue -> $QC: $(head -c 200 "$WORK/queue.json")" ;;
esac
deadline=$((SECONDS+90)); add_deliv=""
while [ "$SECONDS" -lt "$deadline" ]; do
  add_deliv="$(hub_get "/deliveries?topic=download.queued" | python3 -c "
import json,sys
try: rows = json.load(sys.stdin)
except Exception: rows = []
print('yes' if any(r.get('subscriber') == 'transmission-add' and r.get('status') == 'delivered'
                  and r.get('exit_code') == 0 and not r.get('last_error') for r in rows) else '')" 2>/dev/null)"
  [ -n "$add_deliv" ] && break
  sleep 2
done
[ -n "$add_deliv" ] && ok "download.queued entregue ao transmission-add (exit 0)" \
  || failure "download.queued nao foi entregue ao transmission-add"

# 4d. torrent 100% -> hook -> download.completed
# O magnet que o transmission-add cria nao tem metainfo (nenhum peer). Re-adicionar o MESMO
# infohash como .torrent sobre os bytes que ja' estao em /downloads/anime faz o proprio
# Transmission verificar a 100% e disparar script-torrent-done de verdade.
docker exec "$TR" transmission-remote 127.0.0.1:9091 -t "$INFO_HASH" -r >/dev/null 2>&1 || true
sleep 1
docker exec "$TR" transmission-remote 127.0.0.1:9091 -a /tmp/anime-fixture.torrent \
  -w /downloads/anime >/dev/null 2>&1 || true
deadline=$((SECONDS+120)); done100=""
while [ "$SECONDS" -lt "$deadline" ]; do
  # `docker exec ... | grep -q` cai no mesmo SIGPIPE do resto do script (pipefail): o grep sai no
  # primeiro match, o transmission-remote leva SIGPIPE e o pipeline volta != 0 — reprovou um
  # torrent que estava a 100% (medido). Le a info inteira e decide sem pipe.
  tr_info="$(docker exec "$TR" transmission-remote 127.0.0.1:9091 -t "$INFO_HASH" -i 2>/dev/null || true)"
  case "$tr_info" in *"Percent Done: 100%"*) done100=yes ;; esac
  [ -n "$done100" ] && break
  sleep 2
done
[ -n "$done100" ] && ok "torrent 100% (hook script-torrent-done disparado)" \
  || failure "torrent nao chegou a 100% em 120s"

deadline=$((SECONDS+90)); COMPLETED=""
while [ "$SECONDS" -lt "$deadline" ]; do
  COMPLETED="$(python3 - "$HUB_DB" "$BASELINE" "$INFO_HASH" <<'PY' 2>/dev/null || true
import json, sqlite3, sys
c = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
rows = c.execute("SELECT e.id, e.payload FROM events e JOIN topics t ON t.id = e.topic_id "
                 "WHERE t.name = 'download.completed' AND e.id > ? ORDER BY e.id", (int(sys.argv[2]),)).fetchall()
for eid, payload in rows:
    try: data = json.loads(payload)
    except Exception: continue
    if str(data.get("info_hash", "")).lower() == sys.argv[3].lower():
        print(eid); break
PY
)"
  [ -n "$COMPLETED" ] && break
  sleep 2
done
[ -n "$COMPLETED" ] && ok "hub: download.completed evento $COMPLETED (hook do transmission)" \
  || failure "hub nao recebeu download.completed (o hook nao disparou)"

# 4e. importer: fila -> imported -> arquivo na biblioteca
deadline=$((SECONDS+120)); state=""
while [ "$SECONDS" -lt "$deadline" ]; do
  state="$(tracker_get "/api/v1/queue/$QUEUE_ID" | python3 -c "
import json,sys
try: print(json.load(sys.stdin).get('state',''))
except Exception: print('')" 2>/dev/null)"
  [ "$state" = imported ] && break
  [ "$state" = failed ] && {
    failure "queue item $QUEUE_ID failed: $(tracker_get "/api/v1/queue/$QUEUE_ID" | head -c 220)"
    break
  }
  sleep 2
done
[ "$state" = imported ] && ok "queue item -> imported" || [ "$state" = failed ] \
  || failure "queue item parou em '$state' (esperado imported)"

IMPORTED="$(find "$LIB" -type f -name '*.mkv' 2>/dev/null | while read -r f; do
  [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$FIXTURE_SHA" ] && { echo "$f"; break; }
done)"
[ -n "$IMPORTED" ] && ok "arquivo na biblioteca: ${IMPORTED#$LIB/}" \
  || failure "nenhum .mkv com o sha da fixture em $LIB"

# 4f. media.imported do NOSSO arquivo (o payload traz o path: pegar "o ultimo media.imported"
# dava falso positivo com import de outra release) e a entrega ao refresh do media server
IMPORTED_REL="${IMPORTED#$LIB/}"
deadline=$((SECONDS+60)); DYN=""; IDELIV=""
while [ "$SECONDS" -lt "$deadline" ]; do
  DYN="$(python3 - "$HUB_DB" "$BASELINE" "/animes/$IMPORTED_REL" <<'PY' 2>/dev/null || true
import json, sqlite3, sys
c = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
rows = c.execute("SELECT e.id, e.payload FROM events e JOIN topics t ON t.id = e.topic_id "
                 "WHERE t.name = 'media.imported' AND e.id > ? ORDER BY e.id", (int(sys.argv[2]),)).fetchall()
for eid, payload in rows:
    try: data = json.loads(payload)
    except Exception: continue
    if data.get("path") == sys.argv[3]:
        print(eid); break
PY
)"
  [ -n "$DYN" ] || { sleep 2; continue; }
  IDELIV="$(hub_get "/deliveries?topic=media.imported" | python3 -c "
import json,sys
try: rows = json.load(sys.stdin)
except Exception: rows = []
print('yes' if any(r.get('event_id') == $DYN and r.get('status') == 'delivered'
                  and not r.get('last_error') for r in rows) else '')" 2>/dev/null)"
  [ -n "$IDELIV" ] && break
  sleep 2
done
[ -n "$DYN" ] && ok "hub: media.imported evento $DYN (path da fixture)" \
  || failure "hub sem media.imported para /animes/$IMPORTED_REL"
[ -n "$IDELIV" ] && ok "media.imported entregue ao refresh do media server" \
  || failure "media.imported sem delivery 'delivered'"

echo ""
echo "== RESULTADO E2E ANIME: $PASS passaram, $FAIL falharam =="
[ "$FAIL" -eq 0 ]
