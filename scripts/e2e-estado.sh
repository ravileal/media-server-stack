#!/usr/bin/env bash
# e2e-estado.sh — assercoes de ESTADO do stack (o que o sistema E', nao o que o log diz).
#
# O harness principal checava so' o log do setup (grep por FALHOU/ERRO). Isso deixa passar
# stack que sobe torto mas sem essas strings — foi assim que o seerr ficou em 502, o hub
# em crash-loop e o nome de LAN caiu no servidor default (abrindo o Jellyfin) sem o E2E ver.
# Aqui as checagens sao no comportamento observado:
#
#   1. cada rota pelo nome de LAN chega no SERVICO CERTO (nao no servidor default)
#   2. o conf gerado tem os ajustes ativos (LAN, Sablier, upstream da vpn)
#   3. o transmission esta' na netns da vpn e o egress NAO e' o IP do host
#   4. o hub nao tem entrega em falha permanente (o executor consegue rodar os commands)
#   5. o stack vivo na mesma maquina nao foi tocado
#
# Uso: cd <stack> && scripts/e2e-estado.sh
# Env: NGINX_ALT_PORT, NAME_PREFIX, LAN_DOMAIN, STACK, SABLIER, NETNS, PROD_PROJECT
set -uo pipefail

PORT="${NGINX_ALT_PORT:-32561}"
PRE="${NAME_PREFIX:-}"
DOM="${LAN_DOMAIN:-}"
STACK="${STACK:-plex}"
SABLIER="${SABLIER:-0}"
NETNS="${NETNS:-}"
PROD_PROJECT="${PROD_PROJECT:-plex}"
# Entregas sao HISTORICAS: num stack que ja' rodou, falhas antigas (de antes de um fix) ficam
# no banco pra sempre e fariam a checagem falhar em toda rodada. Com a linha de base so' as
# entregas novas contam — o harness captura o maior id antes do RUN 4 e passa aqui.
MIN_ID="${E2E_DELIVERY_MIN_ID:-0}"
FAILURES=0

line()    { printf '  %-44s %s\n' "$1" "$2"; }
failure() { echo "  !! FALHOU: $1"; FAILURES=$((FAILURES+1)); }

# host da rota: com LAN_DOMAIN o nome de LAN; sem ele, o .localhost
rota() { # rota <servico>
  if [ -n "$DOM" ]; then echo "${1}.${DOM}"; else echo "${1}.localhost"; fi
}

# codigo HTTP + Location de um Host header
resp() { # resp <host>
  curl -sI -m 15 -H "Host: $1" "http://127.0.0.1:${PORT}/" 2>/dev/null \
    | tr -d '\r' | awk 'tolower($1)=="http/1.1"{c=$2} tolower($1)=="location:"{l=$2} END{print c" "l}'
}

echo "== E2E de estado (STACK=$STACK, porta=$PORT, LAN=${DOM:-off})"
echo

# ---------------------------------------------------------------- 1. rotas
echo "  1) rota pelo nome de LAN chega no servico certo:"
H_SONARR="$(rota sonarr)"; R_SONARR="$(resp "$H_SONARR")"
C_SONARR="${R_SONARR%% *}"
line "sonarr ($H_SONARR)" "HTTP $C_SONARR ${R_SONARR#* }"
# a assinatura do servico: o Sonarr pede auth (401). 302 para web/ = caiu no default (Jellyfin)
case "$C_SONARR" in
  401|200) ;;
  *) failure "sonarr respondeu $C_SONARR (esperado 401; 302 web/ = caiu no servidor default)" ;;
esac
case "${R_SONARR#* }" in
  *web/*) failure "sonarr redirecionou para web/ — esta' caindo no Jellyfin (servidor default)" ;;
esac

if [ "$STACK" = "jellyfin" ]; then
  H_JF="$(rota jellyfin)"; R_JF="$(resp "$H_JF")"
  C_JF="${R_JF%% *}"
  line "jellyfin ($H_JF)" "HTTP $C_JF ${R_JF#* }"
  case "$C_JF" in 200|302) ;; *) failure "jellyfin respondeu $C_JF" ;; esac
fi

H_JS="$(rota seerr)"; R_JS="$(resp "$H_JS")"
C_JS="${R_JS%% *}"
line "seerr ($H_JS)" "HTTP $C_JS ${R_JS#* }"
case "$C_JS" in
  200|307) ;;  # 200 = pagina de espera do Sablier; 307 = app (login/setup)
  *) failure "seerr respondeu $C_JS (502 = conf sem a diretiva do Sablier)" ;;
esac

H_TR="$(rota transmission)"; R_TR="$(resp "$H_TR")"
C_TR="${R_TR%% *}"
line "transmission ($H_TR)" "HTTP $C_TR ${R_TR#* }"
case "$C_TR" in
  301|200|501) ;;
  *) failure "transmission respondeu $C_TR" ;;
esac

# ---------------------------------------------------------------- 2. conf gerado
echo
echo "  2) conf gerado do nginx:"
CONF="nginx/nginx.generated.conf"
if [ -f "$CONF" ]; then
  if [ -n "$DOM" ]; then
    N=$(grep -c "\.${DOM}" "$CONF" || true)
    line "nomes de LAN no conf" "$N linhas [esperado >= 4]"
    [ "$N" -ge 4 ] || failure "conf sem os nomes de LAN (o celular cai no default)"
  fi
  if [ "$SABLIER" = "1" ]; then
    W=$(grep -c "proxywasm_sablier_plugin /wasm" "$CONF" || true)
    P=$(grep -c "proxy_wasm " "$CONF" || true)
    line "wasm do Sablier no conf" "module=$W diretivas=$P [esperado 1 e >=1]"
    [ "$W" -ge 1 ] || failure "conf sem o modulo WASM (nginx oficial nao carrega)"
    [ "$P" -ge 1 ] || failure "conf sem diretiva proxy_wasm (o alvo dormindo devolve 502)"
  fi
  if [ -n "$NETNS" ]; then
    V=$(grep -c "vpn:9091" "$CONF" || true)
    line "upstream da vpn no conf" "$V [esperado >= 1]"
    [ "$V" -ge 1 ] || failure "conf sem o upstream da vpn (transmission fora do tunel)"
  fi
else
  failure "conf gerado ($CONF) nao existe"
fi

# ---------------------------------------------------------------- 3. netns
echo
echo "  3) netns do transmission:"
if [ -n "$NETNS" ]; then
  MODE=$(docker inspect "${PRE}transmission" --format '{{.HostConfig.NetworkMode}}' 2>/dev/null || echo missing)
  case "$MODE" in
    container:*) line "network_mode" "container:... (na netns da vpn)" ;;
    *) failure "transmission fora da netns (network_mode=$MODE)" ;;
  esac
  IP_VPN=$(docker inspect "${PRE}vpn" --format '{{.Id}}' 2>/dev/null | cut -c1-16)
  case "$MODE" in
    "container:${IP_VPN}"*) ;;
    *) failure "a netns nao e' a do ${PRE}vpn (id ${IP_VPN})" ;;
  esac
  # egress: o IP publico do container TEM que diferir do IP publico do host
  EGRESS=$(docker exec "${PRE}transmission" sh -c 'wget -q -T 12 -O - https://api.ipify.org 2>/dev/null' || true)
  HOST_IP=$(curl -s -m 12 https://api.ipify.org 2>/dev/null || true)
  line "egress do transmission" "${EGRESS:-sem resposta}"
  line "IP publico do host" "${HOST_IP:-sem resposta}"
  if [ -n "$EGRESS" ] && [ "$EGRESS" = "$HOST_IP" ]; then
    failure "o transmission sai pelo IP do host — o tunel NAO esta' sendo usado"
  elif [ -z "$EGRESS" ]; then
    failure "transmission sem egress (tunel caiu? fail-closed)"
  fi
else
  line "netns" "desligado (sem VPN)"
fi

# ---------------------------------------------------------------- 4. hub
echo
echo "  4) entregas do hub:"
if [ "${HUB:-0}" = "1" ]; then
  # A imagem do executor nao e' service do compose: se ela faltar, o hub sobe normal e
  # descobre na hora da entrega — todo command vira permanent_failure e o event ja' foi
  # consumido. Checagem de estado, nao de log.
  IMG_EXEC="$(sed -n 's/^HUB_EXECUTOR_IMAGE=//p' .env 2>/dev/null | head -1)"
  IMG_EXEC="${IMG_EXEC:-hub-executor:local}"
  if docker image inspect "$IMG_EXEC" >/dev/null 2>&1; then
    line "image do executor" "$IMG_EXEC"
  else
    failure "image '$IMG_EXEC' nao existe — nenhum command do hub roda (docker build -t $IMG_EXEC ./executor)"
  fi
  # A imagem nao carrega command nenhum: a allowlist e' o DIRETORIO que o hub monta em /scripts.
  # Diretorio ausente ou vazio = toda entrega por `command` morre em exit 64 com o hub "healthy".
  SCRIPTS_DIR="$(sed -n 's/^HUB_SCRIPTS_DIR=//p' .env 2>/dev/null | head -1)"
  if [ -n "$SCRIPTS_DIR" ]; then
    if [ -d "$SCRIPTS_DIR" ]; then
      line "diretorio de commands" "$SCRIPTS_DIR"
    else
      failure "HUB_SCRIPTS_DIR='$SCRIPTS_DIR' nao existe — nenhum command do hub roda (rode o setup)"
    fi
  fi
  docker exec "${PRE}sonarr" curl -s --max-time 15 http://hub:8095/deliveries > /tmp/.e2e-deliv.json 2>/dev/null || true
  if [ -s /tmp/.e2e-deliv.json ]; then
    E2E_DELIVERY_MIN_ID="$MIN_ID" python3 - <<'PY' || failure "entregas em falha permanente"
import json, collections, os, sys
d = json.load(open("/tmp/.e2e-deliv.json"))
i = d if isinstance(d, list) else d.get("deliveries", [])
min_id = int(os.environ.get("E2E_DELIVERY_MIN_ID") or 0)
# so' as entregas novas (id > MIN_ID); sem baseline considera todas
novas = [e for e in i if e.get("id", 0) > min_id]
if min_id:
    print("    (considerando %d entrega(s) com id > %d de %d no total)" % (len(novas), min_id, len(i)))
i = novas
if not i and min_id:
    print("    (nenhuma entrega nova desde a linha de base — rode scripts/e2e-events.sh)")
c = collections.Counter((e["topic"], e["subscriber"], e["status"]) for e in i)
for (t, s, st), n in sorted(c.items()):
    print("    %-22s %-20s %-18s x%d" % (t, s, st, n))
perm = [k for k in c if k[2] == "permanent_failure"]
if perm:
    print("  !! FALHOU: %d subscriber(s) em permanent_failure: %s"
          % (len(perm), ", ".join(k[1] for k in perm)))
    print("     (o executor nao conseguiu rodar — ApiKey/rede do hub?)")
    sys.exit(1)
if not i and not min_id:
    print("    (nenhuma entrega — rode scripts/e2e-events.sh p/ exercitar)")
PY
  else
    line "hub" "sem resposta em /deliveries"
    failure "o hub nao respondeu (crash-loop? events.json?)"
  fi
else
  line "hub" "desligado (HUB=0)"
fi

# ---------------------------------------------------------------- 5. stack vivo intacto
echo
echo "  5) stack vivo na mesma maquina:"
VIVO=$(docker ps --filter "label=com.docker.compose.project=${PROD_PROJECT}" --format '{{.Names}}' 2>/dev/null | tr '\n' ' ')
if [ -n "$VIVO" ]; then
  line "projeto '$PROD_PROJECT'" "$VIVO"
  N_VIVO=$(echo "$VIVO" | wc -w)
  [ "$N_VIVO" -ge 1 ] || failure "o projeto '$PROD_PROJECT' perdeu containers"
else
  line "projeto '$PROD_PROJECT'" "(ausente — nada a proteger)"
fi
# nenhum container do teste pode ter nome sem prefixo (colidiria com o stack vivo)
SEM_PRE=$(docker ps --filter "label=com.docker.compose.project=$(basename "$PWD")" \
  --format '{{.Names}}' 2>/dev/null | grep -vc "^${PRE}" || true)
line "containers do teste com prefixo" "$SEM_PRE sem prefixo [esperado 0]"
[ "$SEM_PRE" = "0" ] || failure "ha container do teste sem NAME_PREFIX (risco de colisao)"

echo
if [ "$FAILURES" = "0" ]; then
  echo "== E2E ESTADO: PASSOU"
  exit 0
fi
echo "== E2E ESTADO: $FAILURES FALHA(S)"
exit 1
