#!/usr/bin/env bash
# e2e-rerun.sh — E2E seguro do fluxo completo (com VPN) em ambiente isolado.
#
# Sobe o stack NUM CLONE TEMPORARIO com names/portas/network renomeados — NADA toca um stack
# vivo na mesma maquina — e roda:
#
#   RUN 1  setup.sh do zero
#   RUN 2  setup.sh de novo (re-run: o cenario de quem ja' provisionou; flags so' do .env)
#   RUN 2b customize a mao (fallback sem flags: nao pode apagar o gatilho do hub, nem
#          apontar pro nginx do PROD — SONARR_BASE sai do .env do clone)
#   RUN 3  funcional (e2e-functional.py: health, auth da UI, regression da corrida do
#          monitor=future, plex claimado se E2E_PLEX_CLAIM; a licenca BR nao e' mais testada
#          aqui — virou o command license-br, coberto pelo RUN 4)
#   RUN 4  events (e2e-events.sh: Sonarr -> /ingest -> hub -> consumidores)
#   RUN 5  sablier (e2e-sablier.sh: escala para zero com cold start e expiracao)
#   RUN 6  estado (e2e-estado.sh: rotas de LAN, conf gerado, netns, hub sem falha
#          permanente, stack vivo intacto)
#
# Roda a configuracao de casa por default: STACK=jellyfin, HUB=1, PROXY=1, SABLIER=1, PTBR_SUBS=1.
# E2E_STACK=plex volta pro flavor Plex (exige E2E_PLEX_CLAIM).
#
# Inclui a vpn de verdade (transmission espera vpn healthy via depends_on) —
# cobre o atraso real de startup que o customize resolve com retry.
#
# Uso: scripts/e2e-rerun.sh          (commite suas mudancas antes — testa o HEAD)
#      E2E_KEEP=1 scripts/e2e-rerun.sh   (preserva o stack no fim p/ inspecao)
# Env: E2E_TIMEOUT (default 1200s p/ cada run) / E2E_STACK / HUB / PROXY / SABLIER / PTBR_SUBS
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d /tmp/e2e-rerun.XXXXXX)"
# override por ambiente: rodar com outro projeto evita colidir com um stack e2e que ja
# esteja de pe (o cleanup deste harness faz `down -v` no projeto dele).
# Default project is deliberately NOT `e2e`: that is the name a live e2e stack uses, and
# this harness ends with `down -v` on its own project — targeting it would wipe that stack.
COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-e2e-rerun}"

# Portas LIVRES: os defaults (8080/32561/32401) sao exatamente os de um e2e vivo na mesma
# maquina. Com o stack de casa de pe' o nginx do clone nao conseguia bindar ("Bind for
# 0.0.0.0:8080 failed: port is already allocated") e, pior, as checagens dos RUN 4/5/6 liam o
# stack VIVO pela mesma porta — dando falso negativo (chave de um, Sonarr do outro) e falso
# positivo (passava sem o clone ter subido). Agora o harness escolhe porta livre.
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
export NGINX_HTTP_PORT="${NGINX_HTTP_PORT:-$(porta_livre 8081)}"
export NGINX_ALT_PORT="${NGINX_ALT_PORT:-$(porta_livre 32562)}"
export PLEX_PORT="${PLEX_PORT:-$(porta_livre 32402)}"

# Subnet LIVRE: o setup cria a proxy_net com subnet FIXA (o IP estatico do hub exige subnet) e o
# default 10.42.0.0/24 e' exatamente o de um e2e vivo — o RUN 1 morria em "Pool overlaps with other
# one on this address space" e os RUNs 2-6 falhavam em cascata (nenhum container do clone nascia).
# Mesmo espirito das portas: o harness deriva a subnet das redes que o docker ja' tem. O setup
# deriva o IP do hub e o ip_range a partir dela.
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
PROXY_SUBNET="${PROXY_SUBNET:-$(subnet_livre)}"
if [ -z "$PROXY_SUBNET" ]; then
  echo "  AVISO: nenhuma subnet /24 livre entre 10.42-10.249 — usando o default 10.42.0.0/24" >&2
  PROXY_SUBNET="10.42.0.0/24"
fi
export PROXY_SUBNET

# Container names come from the project name: an inherited NAME_PREFIX would leak into the clone
# and collide with a running e2e (or, if empty, with production). Deriving it makes the harness
# own its isolation.
export NAME_PREFIX="${COMPOSE_PROJECT_NAME}-"
export COMPOSE_PROJECT_NAME SONARR_BASE="${SONARR_BASE:-http://127.0.0.1:${NGINX_ALT_PORT}}" \
       PLEX_CONTAINER="${NAME_PREFIX}plex" \
       HUB_EXECUTOR_IMAGE="${HUB_EXECUTOR_IMAGE:-hub-executor:local}" \
       MEDIA_DIR="$WORK/animes" DOWNLOAD_DIR="$WORK/dl"
RUN_TIMEOUT="${E2E_TIMEOUT:-1200}"
KEEP="${E2E_KEEP:-0}"
export E2E_NO_VPN="${E2E_NO_VPN:-0}"
# sem VPN: o harness tira o servico do compose, entao o setup nao pode acrescentar a
# variante do gluetun de volta
[ "$E2E_NO_VPN" = "1" ] && export VPN=none
PASS=0
FAIL=0

cleanup() {
  if [ "$KEEP" = "1" ]; then
    echo ""
    echo "== E2E_KEEP=1 — stack PRESERVADO p/ inspecao =="
    echo "  stack dir: $WORK/stack"
    echo "  UIs (nginx :32561, Host header): sonarr.localhost / transmission.localhost"
    echo "  Plex: http://localhost:32401/web (primeiro acesso pede claim)"
    echo "  logs: cd $WORK/stack && docker compose logs -f"
    echo "  limpar depois: cd $WORK/stack && docker compose --profile '*' down -v && rm -rf $WORK"
    return
  fi
  # O translator nao tem mais profile: e' um overlay (docker-compose.translator.yml) e so' entra no
  # COMPOSE_FILE com PTBR_SUBS=1 — num re-run sem a flag ele sai do file set e `down` deixaria o
  # container de pe. `--profile '*'` ativa todos os profiles de flavor (compose >= 2.20) e o
  # --remove-orphans fecha o resto, senao o e2e vaza container.
  (cd "$WORK/stack" 2>/dev/null && docker compose --profile '*' down -v --remove-orphans >/dev/null 2>&1) || true
  # seerr escreve arquivos de root dentro do work dir: o rm do usuario falha neles
  docker run --rm -v "$WORK":/w alpine:latest rm -rf /w >/dev/null 2>&1 || true
  rm -rf "$WORK" 2>/dev/null || true
}
trap cleanup EXIT

# Isolamento do e2e: nomes e portas vem do repo (antes o compose era reescrito a mao
# aqui, e qualquer sincronizacao do repo apagava a isolação).

# O harness rodava SEM flavor (default plex) e SEM os opt-ins: hub, sablier e tradutor ficavam
# fora do teste — foi assim que o hub em crash-loop (events.json nao copiado), as entregas por
# command em permanent_failure (ApiKey nao chegava ao executor) e o 502 do seerr passaram.
# Agora roda a MESMA configuracao que o stack de casa usa. E2E_STACK=plex volta pro flavor Plex.
export STACK="${E2E_STACK:-jellyfin}"
export HUB="${HUB:-1}"
export PROXY="${PROXY:-1}"
export SABLIER="${SABLIER:-1}"
export PTBR_SUBS="${PTBR_SUBS:-1}"
export JELLYFIN_HTTP_PORT="${JELLYFIN_HTTP_PORT:-$(porta_livre 8097)}"
export JELLYFIN_PORT=8096
export JELLYFIN_PASSWORD="${JELLYFIN_PASSWORD:-admin123}"

echo "== E2E re-run (vpn inclusa) em $WORK =="
echo "  portas: nginx=$NGINX_HTTP_PORT/$NGINX_ALT_PORT plex=$PLEX_PORT jellyfin=$JELLYFIN_HTTP_PORT(host)/$JELLYFIN_PORT(interno)"
echo "  proxy_net: $PROXY_SUBNET (livre — nao colide com um e2e vivo)"
git clone -q "$ROOT" "$WORK/stack" || { echo "ERRO: git clone"; exit 1; }
mkdir -p "$WORK/animes" "$WORK/dl"

# E2E_NO_VPN=1 roda sem VPN: com VPN=none o setup nao passa o arquivo do provedor, entao o
# servico de VPN simplesmente nao existe no compose (nem o depends_on do transmission).
python3 - "$WORK/stack/docker-compose.yml" <<'PY'
import os
import sys
p = sys.argv[1]
src = open(p).read()
def rep(old, new, label):
    global src
    assert old in src, f"anchor: {label}"
    src = src.replace(old, new, 1)
if os.environ.get("E2E_NO_VPN") == "1":
    print("E2E_NO_VPN=1: vpn removido do compose")
open(p, "w").write(src)
PY
if [ "$E2E_NO_VPN" = "1" ]; then
  sed -i '/proxy_url/d' "$WORK/stack/transmission/settings.template.json"
fi

# Despeja estado + logs dos servicos do e2e. Sem isso, uma falha no CI mostra apenas QUAL
# assercao caiu e o motivo fica no runner, perdido. Os nomes vem de NAME_PREFIX (definido acima).
dump_logs() { # dump_logs <motivo legivel>
  echo "  --- estado dos containers e logs dos servicos ($1) ---"
  docker ps -a --filter "name=${NAME_PREFIX}" --format '    {{.Names}} {{.Status}}' 2>&1 | sort
  for ct in hub sonarr jellyfin nginx; do
    local name="${NAME_PREFIX}${ct}"
    if docker inspect "$name" >/dev/null 2>&1; then
      echo "  ### $name (ultimas 25 linhas):"
      docker logs --tail 25 "$name" 2>&1 | sed 's/^/     /'
    fi
  done
  # o executor e' descartavel (um container por command): os que sobraram sao justamente os que falharam
  local ex
  ex="$(docker ps -a --filter "name=${NAME_PREFIX}exec" --format '{{.Names}}' 2>/dev/null | head -5)"
  if [ -n "$ex" ]; then
    echo "  ### containers do executor que sobraram:"
    echo "$ex" | sed 's/^/     /'
    for n in $ex; do docker logs --tail 20 "$n" 2>&1 | sed 's/^/       /'; done
  fi
}

run_setup() { # run_setup <label> [env -u ...]
  local label="$1" envstrip="${2:-}"
  local log="$WORK/run$label.log"
  echo ""
  echo "########## RUN $label ##########"
  (cd "$WORK/stack" && $envstrip timeout "$RUN_TIMEOUT" ./setup.sh --yes > "$log" 2>&1)
  local code=$?
  echo "RUN${label}_EXIT=$code"
  if [ "$code" -ne 0 ]; then
    echo "  RUN $label falhou (exit $code) — ultimas lines:"
    tail -15 "$log"
    dump_logs "RUN $label"
    return 1
  fi
  local bad
  bad="$(grep -nE "FALHOU|FAIL:|ERRO|Traceback|Error" "$log" | grep -v "PLEX_CLAIM=<oculto>" || true)"
  if [ -n "$bad" ]; then
    echo "  RUN $label tem falhas:"
    echo "$bad" | head -15
    return 1
  fi
  echo "  RUN $label: sem FALHOU/ERRO/Traceback ✓"
}

# RUN 1: setup do zero — espera-se "criado" + "test de conexao OK"
echo ""
echo "== verificando vpn (registro na Cloudflare pode demorar) =="
if run_setup 1; then
  grep -q "Download client Transmission: criado" "$WORK/run1.log" \
    && grep -q "test de conexao OK" "$WORK/run1.log" \
    && PASS=$((PASS+1)) || { echo "  RUN 1 sem criacao/test OK esperados"; FAIL=$((FAIL+1)); }
else
  FAIL=$((FAIL+1))
fi

# RUN 2: re-run — espera-se tudo "ja existe", zero falhas (cenario do user).
# As flags vem SO' do .env (nao do ambiente): e' o cenario real de quem ja' provisionou.
# Com as flags exportadas no ambiente o harness mascarava justamente o caminho do .env.
# SONARR_BASE entra na mesma lista: a linha 99 a exporta pro script inteiro, entao sem tira-la
# o setup a acha no ambiente e a leitura do .env (o fix 637d0f9) nunca roda nesta rodada.
if run_setup 2 "env -u HUB -u PROXY -u SABLIER -u PTBR_SUBS -u SONARR_BASE"; then
  # A prova de idempotencia do media server depende do flavor: no Plex e' a biblioteca criada
  # por plex-library.py; no Jellyfin e' a do wizard (jellyfin-setup.py). O "ja existe (id=1)"
  # era do Plex apenas — com STACK=jellyfin o RUN 2 nunca podia passar, mesmo com o setup
  # perfeitamente idempotente.
  falta2=""
  grep -q "Download client Transmission: ja existe" "$WORK/run2.log" || falta2="download client"
  grep -q "Indexer Nyaa: ja existe" "$WORK/run2.log" || falta2="$falta2 indexer"
  if [ "$STACK" = "plex" ]; then
    grep -q "ja existe (id=" "$WORK/run2.log" || falta2="$falta2 biblioteca-plex"
  else
    grep -q "biblioteca 'Animes' ja existe" "$WORK/run2.log" || falta2="$falta2 biblioteca-jellyfin"
  fi
  if [ -z "$falta2" ]; then
    PASS=$((PASS+1))
  else
    echo "  RUN 2 sem os 'ja existe' esperados (faltou:$falta2)"
    FAIL=$((FAIL+1))
  fi
else
  FAIL=$((FAIL+1))
fi

# RUN 2b: o fallback que o proprio setup imprime ("rode manualmente:
# python3 scripts/sonarr-customize.py") NAO pode apagar o gatilho do hub, nem trocar de stack.
# Antes, rodar o customize sem HUB no ambiente deletava a webhook -> /ingest e nao recriava;
# agora o script resolve a flag do .env do stack. O estado (notification do hub = Webhook ->
# /ingest) e' conferido pelo RUN 4.
# `-u SONARR_BASE` e' o que da' sentido ao teste depois do 637d0f9: a linha 99 exporta
# SONARR_BASE pro script inteiro, entao com ela no ambiente o customize a acha no ambiente e o
# caminho novo (le' o .env) fica sem teste — codigo velho e novo davam o mesmo resultado aqui.
# Fora do ambiente, o script so' tem o .env do clone: e' exatamente a armadilha que o fix fecha
# (sem o fix o `GET /system/status` ia pro nginx do PROD, 32560, com a ApiKey do clone -> 401).
if [ "$HUB" = "1" ]; then
  echo ""
  echo "########## RUN 2b (customize a mao, sem flags) ##########"
  (cd "$WORK/stack" && env -u HUB -u PROXY -u SABLIER -u PTBR_SUBS -u SONARR_BASE \
     timeout 300 python3 scripts/sonarr-customize.py > "$WORK/run2b.log" 2>&1)
  rc=$?
  echo "RUN2B_EXIT=$rc"
  if [ "$rc" -eq 0 ] && grep -q "Sonarr base: http://127.0.0.1:${NGINX_ALT_PORT}" "$WORK/run2b.log"; then
    echo "  RUN 2b: customize standalone OK ✓"
    PASS=$((PASS+1))
  else
    echo "  RUN 2b falhou — log:"
    tail -20 "$WORK/run2b.log"
    FAIL=$((FAIL+1))
  fi
fi

# RUN 3: validacoes funcionais (health, auth UI, script de license com mock,
# regression da corrida do monitor=future, plex claimado se E2E_PLEX_CLAIM)
echo ""
echo "########## RUN 3 (funcional) ##########"
(cd "$WORK/stack" && timeout "$RUN_TIMEOUT" python3 scripts/e2e-functional.py > "$WORK/run3.log" 2>&1)
rc=$?
echo "RUN3_EXIT=$rc"
if [ "$rc" -eq 0 ]; then
  echo "  RUN 3: funcional OK ✓"
  PASS=$((PASS+1))
else
  echo "  RUN 3 falhou — log:"
  tail -25 "$WORK/run3.log"
  dump_logs "RUN 3"
  FAIL=$((FAIL+1))
fi

# Linha de base das entregas: o RUN 6 so' considera o que nasceu depois daqui, pra uma falha
# antiga (de antes de um fix) nao derrubar a rodada pra sempre.
E2E_DELIVERY_MIN_ID="0"
if [ "$HUB" = "1" ]; then
  E2E_DELIVERY_MIN_ID="$(docker exec "${NAME_PREFIX}sonarr" curl -s --max-time 15 \
    http://hub:8095/deliveries 2>/dev/null | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin); i = d if isinstance(d, list) else d.get("deliveries", [])
    print(max([e.get("id", 0) for e in i] or [0]))
except Exception: print(0)' 2>/dev/null || echo 0)"
  echo "  linha de base das entregas: id <= $E2E_DELIVERY_MIN_ID (ignoradas)"
fi
export E2E_DELIVERY_MIN_ID

# RUN 4: events (Sonarr -> /ingest -> hub -> consumidores). So' faz sentido com o hub ligado.
if [ "$HUB" = "1" ]; then
  echo ""
  echo "########## RUN 4 (events) ##########"
  (cd "$WORK/stack" && timeout "$RUN_TIMEOUT" bash scripts/e2e-events.sh > "$WORK/run4.log" 2>&1)
  rc=$?
  echo "RUN4_EXIT=$rc"
  if [ "$rc" -eq 0 ]; then
    echo "  RUN 4: events OK"
    PASS=$((PASS+1))
  else
    echo "  RUN 4 falhou — log:"
    tail -25 "$WORK/run4.log"
    dump_logs "RUN 4"
    FAIL=$((FAIL+1))
  fi
else
  echo ""
  echo "########## RUN 4 (events): PULADO (HUB=0) ##########"
fi

# RUN 5: Sablier (escala para zero). O ciclo tem cold start + expiracao de session (~2min).
if [ "$SABLIER" = "1" ]; then
  echo ""
  echo "########## RUN 5 (sablier) ##########"
  (cd "$WORK/stack" && timeout "$RUN_TIMEOUT" bash scripts/e2e-sablier.sh > "$WORK/run5.log" 2>&1)
  rc=$?
  echo "RUN5_EXIT=$rc"
  if [ "$rc" -eq 0 ]; then
    echo "  RUN 5: sablier OK"
    PASS=$((PASS+1))
  else
    echo "  RUN 5 falhou — log:"
    tail -25 "$WORK/run5.log"
    dump_logs "RUN 5"
    FAIL=$((FAIL+1))
  fi
else
  echo ""
  echo "########## RUN 5 (sablier): PULADO (SABLIER=0) ##########"
fi

# RUN 6: estado (rotas de LAN, conf gerado, netns, hub sem falha permanente, stack vivo intacto)
echo ""
echo "########## RUN 6 (estado) ##########"
(cd "$WORK/stack" && timeout "$RUN_TIMEOUT" bash scripts/e2e-estado.sh > "$WORK/run6.log" 2>&1)
rc=$?
echo "RUN6_EXIT=$rc"
if [ "$rc" -eq 0 ]; then
  echo "  RUN 6: estado OK"
  PASS=$((PASS+1))
else
  echo "  RUN 6 falhou — log:"
  tail -30 "$WORK/run6.log"
  dump_logs "RUN 6"
  FAIL=$((FAIL+1))
fi

echo ""
echo "== RESULTADO E2E: $PASS passaram, $FAIL falharam =="
[ "$FAIL" -eq 0 ]
