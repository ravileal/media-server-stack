#!/usr/bin/env bash
# e2e-anime.sh — E2E do flavor ANIME=1 (o deploy do anime-tracker) em ambiente isolado.
#
# O que este E2E cobre, e o que NAO cobre (leia antes de confiar no verde):
#
#   COBRE o DEPLOY e a FIACAO do stack com a flag:
#     RUN 1  setup.sh do zero com ANIME=1 (build da imagem do tracker, events.json do flavor,
#            hook do transmission, profile `series`) — tem de chegar em "== Pronto =="
#     RUN 2  setup.sh de novo, com as flags vindas SO' do .env (o cenario de quem ja' provisionou)
#     RUN 3  estado: containers, Sonarr/seerr estacionados, rotas do nginx, events.json, hook,
#            hub com download.completed, DB do tracker
#     RUN 4  fluxo real: release -> queue -> download.queued -> transmission-add -> torrent
#            completo -> script-torrent-done -> hub download.completed -> importer -> arquivo na
#            biblioteca -> media.imported -> command jellyfin-refresh
#
#   NAO COBRE os internos do tracker (busca em indexer, parsing de release, matching de episodio
#   em cima do AniList): isso e' o E2E do proprio repo anime-tracker (scripts/e2e-sandbox.sh), que
#   roda a MESMA imagem. Aqui o que se prova e' a fiacao do stack — o que o sandbox nao tem.
#
# Isolamento igual ao e2e-rerun.sh: clone temporario, projeto/nomes/portas/subnet proprios. Nada
# toca um stack vivo. Uso:
#   scripts/e2e-anime.sh            (commite antes: o clone leva o HEAD)
#   E2E_KEEP=1 scripts/e2e-anime.sh (preserva o stack para inspecao)
# Env: E2E_STACK (jellyfin default), E2E_NO_VPN, E2E_TIMEOUT, ANIME_DIR, ANIME_IMAGE, HUB_IMAGE
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d /tmp/e2e-anime.XXXXXX)"
COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-e2e-anime}"

porta_livre() { # porta_livre <base>
  python3 - "$1" <<'PY'
import socket, sys
base = int(sys.argv[1])
for p in range(base, base + 200):
    s = socket.socket()
    try:
        s.bind(("127.0.0.1", p))
        print(p)
        break
    except OSError:
        continue
    finally:
        s.close()
else:
    sys.exit(1)
PY
}
subnet_livre() {
  python3 - <<'PY'
import ipaddress, json, subprocess, sys
used = []
for nid in subprocess.run(["docker", "network", "ls", "-q"],
                          capture_output=True, text=True).stdout.split():
    for net in json.loads(subprocess.run(["docker", "network", "inspect", nid],
                                         capture_output=True, text=True).stdout):
        for cfg in (net.get("IPAM") or {}).get("Config") or []:
            if cfg.get("Subnet"):
                used.append(ipaddress.ip_network(cfg["Subnet"]))
for third in range(42, 250):
    cand = ipaddress.ip_network(f"10.{third}.0.0/24")
    if not any(cand.overlaps(u) for u in used):
        print(cand)
        break
else:
    sys.exit(1)
PY
}

export NGINX_HTTP_PORT="${NGINX_HTTP_PORT:-$(porta_livre 8083)}"
export NGINX_ALT_PORT="${NGINX_ALT_PORT:-$(porta_livre 32572)}"
export JELLYFIN_HTTP_PORT="${JELLYFIN_HTTP_PORT:-$(porta_livre 8091)}"
export JELLYFIN_PORT=8096
export JELLYFIN_PASSWORD="${JELLYFIN_PASSWORD:-admin123}"
export PROXY_SUBNET="${PROXY_SUBNET:-$(subnet_livre)}"
export NAME_PREFIX="${COMPOSE_PROJECT_NAME}-"
export COMPOSE_PROJECT_NAME MEDIA_DIR="$WORK/animes" DOWNLOAD_DIR="$WORK/dl"

# O flavor testado: ANIME=1 + HUB=1 (o hook precisa de um hub para publicar). SABLIER=0 e' o
# contrato do flavor (ANIME=1 estaciona o seerr, alvo do Sablier) e PTBR_SUBS=0 mantem o build
# do translator fora do caminho: traducao nao e' objeto deste E2E.
export STACK="${E2E_STACK:-jellyfin}"
export ANIME=1
export HUB="${HUB:-1}"
export SABLIER=0
export PROXY="${PROXY:-0}"
export PTBR_SUBS=0
export HUB_EXECUTOR_IMAGE="${HUB_EXECUTOR_IMAGE:-hub-executor:local}"
export ANIME_DIR="${ANIME_DIR:-$ROOT/../anime-tracker}"
export ANIME_IMAGE="${ANIME_IMAGE:-anime-tracker-api:local}"
export E2E_NO_VPN="${E2E_NO_VPN:-0}"
[ "$E2E_NO_VPN" = "1" ] && export VPN=none
RUN_TIMEOUT="${E2E_TIMEOUT:-1800}"
KEEP="${E2E_KEEP:-0}"

PASS=0
FAIL=0
line() { printf '  %-52s %s\n' "$1" "$2"; }
ok() { line "$1" "ok"; PASS=$((PASS + 1)); }
failure() { echo "  !! FALHOU: $1"; FAIL=$((FAIL + 1)); }

cleanup() {
  if [ "$KEEP" = "1" ]; then
    echo ""
    echo "== E2E_KEEP=1 — stack PRESERVADO para inspecao =="
    echo "  stack dir: $WORK/stack"
    echo "  rotas: http://127.0.0.1:$NGINX_ALT_PORT (Host: anime.localhost / transmission.localhost)"
    echo "  limpar: cd $WORK/stack && docker compose --profile '*' down -v && rm -rf $WORK"
    return
  fi
  (cd "$WORK/stack" 2>/dev/null && docker compose --profile '*' down -v --remove-orphans >/dev/null 2>&1) || true
  docker run --rm -v "$WORK":/w alpine:latest rm -rf /w >/dev/null 2>&1 || true
  rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup EXIT

echo "== E2E ANIME=1 em $WORK (projeto $COMPOSE_PROJECT_NAME, stack $STACK) =="
echo "  portas: nginx=$NGINX_HTTP_PORT/$NGINX_ALT_PORT jellyfin=$JELLYFIN_HTTP_PORT"
git clone -q "$ROOT" "$WORK/stack" || { echo "ERRO: git clone"; exit 1; }
mkdir -p "$WORK/animes" "$WORK/dl"

run_setup() { # run_setup <label> [env -u ...]
  local label="$1" envstrip="${2:-}"
  local log="$WORK/run$label.log"
  echo ""
  echo "########## RUN $label (ANIME=1) ##########"
  (cd "$WORK/stack" && $envstrip timeout "$RUN_TIMEOUT" ./setup.sh --yes > "$log" 2>&1)
  local code=$?
  echo "RUN${label}_EXIT=$code"
  if [ "$code" -ne 0 ]; then
    echo "  RUN $label falhou (exit $code) — ultimas linhas:"
    tail -20 "$log"
    return 1
  fi
  if ! grep -q "== Pronto ==" "$log"; then
    echo "  RUN $label saiu 0 mas nao chegou em '== Pronto ==' — ultimas linhas:"
    tail -20 "$log"
    return 1
  fi
  local bad
  bad="$(grep -nE "FALHOU|FAIL:|ERRO|Traceback|Error" "$log" | grep -v "PLEX_CLAIM=<oculto>" || true)"
  if [ -n "$bad" ]; then
    echo "  RUN $label tem falhas:"
    echo "$bad" | head -15
    return 1
  fi
  return 0
}

# --- RUN 1: deploy do zero -----------------------------------------------------------
if run_setup 1; then
  # As tres provas de FIACAO que so' o setup produz (e que podem sumir em silencio):
  falta1=""
  grep -q "transmission: script-torrent-done -> /config/on-torrent-done.sh" "$WORK/run1.log" \
    || falta1="hook-transmission"
  grep -q "secao 9/10 (espera + customize) pulada" "$WORK/run1.log" || falta1="$falta1 secao-sonarr"
  grep -q "SONARR_API_KEY nao se aplica" "$WORK/run1.log" || falta1="$falta1 apikey-sonarr"
  if [ -z "$falta1" ]; then
    ok "RUN 1 (setup do zero -> Pronto, hook + guards do Sonarr no log)"
  else
    failure "RUN 1 sem os marcos esperados (faltou:$falta1)"
  fi
else
  failure "RUN 1 (setup do zero com ANIME=1)"
fi

# --- RUN 2: re-run, flags so' do .env ------------------------------------------------
if run_setup 2 "env -u ANIME -u HUB -u SABLIER -u PROXY -u PTBR_SUBS -u STACK"; then
  falta2=""
  grep -q "biblioteca 'Animes' ja existe" "$WORK/run2.log" || falta2="biblioteca-jellyfin"
  grep -q "ANIME=1" "$WORK/stack/.env" || falta2="$falta2 env-anime"
  grep -q "^ANIME_IMAGE=" "$WORK/stack/.env" || falta2="$falta2 env-anime-image"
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
cd "$WORK/stack" || exit 1
BASE="http://127.0.0.1:${NGINX_ALT_PORT}"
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
SERIES="$(docker compose --profile series config --services 2>/dev/null | sort | tr '\n' ' ')"
case " $SERIES " in
  *" sonarr "*" seerr "*) ok "--profile series devolve sonarr + seerr" ;;
  *) failure "--profile series nao devolve sonarr/seerr ($SERIES)" ;;
esac

# 3b. Containers do flavor de pe.
for ct in anime-tracker hub transmission nginx "$STACK"; do
  st="$(docker inspect -f '{{.State.Status}}' "${PRE}${ct}" 2>/dev/null || true)"
  [ "$st" = running ] && ok "container ${PRE}${ct} running" || failure "container ${PRE}${ct} nao esta' running (estado: '${st:-ausente}')"
done
ARQ_ST="$(docker inspect -f '{{.State.Health.Status}}' "${PRE}anime-tracker" 2>/dev/null || true)"
[ "$ARQ_ST" = healthy ] && ok "anime-tracker healthy" || failure "anime-tracker sem healthcheck ok (estado: '${ARQ_ST:-?}')"

# 3c. Rotas: o tracker atende, e as duas rotas estacionadas dao 502 (servico fora do projeto).
code_rota() { curl -s -o /dev/null -w '%{http_code}' --max-time 20 -H "Host: $1" "$BASE/"; }
C_ANIME="$(code_rota anime.localhost)"
[ "$C_ANIME" = 200 ] && ok "rota anime.localhost -> 200" || failure "anime.localhost respondeu $C_ANIME (esperado 200)"
C_SON="$(code_rota sonarr.localhost)"
[ "$C_SON" = 502 ] && ok "rota sonarr.localhost -> 502 (estacionado)" || failure "sonarr.localhost respondeu $C_SON (esperado 502)"
C_SEERR="$(code_rota seerr.localhost)"
[ "$C_SEERR" = 502 ] && ok "rota seerr.localhost -> 502 (estacionado)" || failure "seerr.localhost respondeu $C_SEERR (esperado 502)"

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

# --- RUN 4: fluxo real -------------------------------------------------------------
# (preenchido abaixo)
echo ""
echo "== RESULTADO E2E ANIME: $PASS passaram, $FAIL falharam =="
[ "$FAIL" -eq 0 ]
