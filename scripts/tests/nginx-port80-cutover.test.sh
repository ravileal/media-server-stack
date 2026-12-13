#!/bin/bash
# ============================================================
# nginx-port80-cutover.test.sh — the real port swap of the port-80 cutover.
#
# After the route migration (T1) and the mDNS/health work (T2), the managed
# nginx (`anime2-nginx`) owns port 80 and the Plex nginx moves to 8091. The
# three production names whose app ports are NOT published on the host
# (sonarr 8989, seerr 5055, qbittorrent 8081) are chained through the Plex
# nginx on 8091 with the Host header preserved, instead of publishing those
# ports.
#
# Port 8091 on 0.0.0.0 is already taken by a local service (Hermes token
# proxy on 127.0.0.1:8091), so the Plex nginx publishes 8091 on the LAN IP
# only. The bind address is asserted explicitly: a plain `8091:80` would fail
# `docker compose up` with EADDRINUSE.
#
# Contract under test:
#   A. Plex nginx publishes 8091 (not 80) and keeps 32560
#   B. anime2 publishes 80 (not 8090) and keeps 32562
#   C. sonarr/seerr/qbittorrent are chained to the Plex nginx at
#      192.168.1.12:8091 with `proxy_set_header Host $host`; the unpublished
#      app ports are gone from the template
#   D. the deployed template copy equals the versioned template
#   E. the host plugin probes `http://127.0.0.1/health`
#   F. runtime (opt-in, CUTOVER_RUNTIME=1): 80 answers /health, 8090 is gone,
#      8091 and the alt ports answer, `nginx -t` passes in both containers,
#      the rendered conf carries no unpublished app port, the plugin reports
#      health ok, and the chain target is reachable from the anime2 container
#   G. the cutover window contract: the measured window (9.7s) is registered
#      and stays under the revised 15s requirement. Republishing the ports of
#      two containers is not atomic without a proxy/keepalived, so "no window"
#      became "short measured window < 15s".
#   H. rollback is ready: the backups the inverse-order rollback consumes are
#      present. The rollback itself is documented, not exercised here.
#
# Rollback, inverse order (documented in the spec and in the fix report):
#   1. restore `/opt/stacks/anime2/.env` (NGINX_HTTP_PORT=8090) and the anime2
#      template backup, so anime2 starts on 8090 and releases port 80;
#   2. `docker compose up -d --no-deps nginx` in `/opt/stacks/anime2`;
#   3. `docker compose up -d --no-deps nginx` in `/opt/stacks/plex` (back to
#      `80:80`, 32560 unchanged);
#   4. `nrv config reload` (health_url back to the 8090 endpoint) and
#      `nrv nginx apply` (regenerates the pre-cutover conf).
#
# Env:
#   PLEX_COMPOSE   default /opt/stacks/plex/docker-compose.yml
#   PLEX_CONF      default /opt/stacks/plex/nginx/nginx.conf
#   ANIME2_ENV     default /opt/stacks/anime2/.env
#   TEMPLATE_CONF  default <repo>/nginx/nginx.conf
#   HOST_TEMPLATE  default /opt/stacks/anime2/nginx/nginx.conf
#   HOST_EVENTS    default ~/.local/state/nervature/events.json
#   LAN_DOMAIN     default ravipc-cachy.local
#   HOST_IP        default 192.168.1.12
#   CHAIN_PORT     default 8091
#   CUTOVER_RUNTIME 1 to also check the live ports and the plugin (host live)
#   NERVATURE_TOKEN / NERVATURE_STATE  mesh token for the runtime section
#                  (default <dir of HOST_EVENTS>/mesh-token; never printed)
#
# Prints ok/FAIL per assertion and exits 1 when any case fails.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)

PLEX_COMPOSE=${PLEX_COMPOSE:-/opt/stacks/plex/docker-compose.yml}
PLEX_CONF=${PLEX_CONF:-/opt/stacks/plex/nginx/nginx.conf}
ANIME2_ENV=${ANIME2_ENV:-/opt/stacks/anime2/.env}
TEMPLATE_CONF=${TEMPLATE_CONF:-$REPO/nginx/nginx.conf}
HOST_TEMPLATE=${HOST_TEMPLATE:-/opt/stacks/anime2/nginx/nginx.conf}
HOST_EVENTS=${HOST_EVENTS:-$HOME/.local/state/nervature/events.json}
LAN_DOMAIN=${LAN_DOMAIN:-ravipc-cachy.local}
HOST_IP=${HOST_IP:-192.168.1.12}
CHAIN_PORT=${CHAIN_PORT:-8091}
CUTOVER_RUNTIME=${CUTOVER_RUNTIME:-0}

FAILS=0
CHECKS=0
ok() {
  CHECKS=$((CHECKS + 1))
  printf 'ok - %s\n' "$1"
}
fail() {
  CHECKS=$((CHECKS + 1))
  FAILS=$((FAILS + 1))
  printf 'FAIL - %s\n' "$1"
}
skip() { printf 'skip - %s\n' "$1"; }

for file in "$PLEX_COMPOSE" "$PLEX_CONF" "$ANIME2_ENV" "$TEMPLATE_CONF" \
            "$HOST_TEMPLATE" "$HOST_EVENTS"; do
  [ -f "$file" ] || {
    printf 'FAIL - %s missing\n' "$file"
    exit 1
  }
done

STATE=$(mktemp -d "${TMPDIR:-/tmp}/nginx-port80-cutover.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

# Published host ports of one compose service, one `host_ip:host_port:container_port`
# per line (`host_ip` empty when the binding is not IP-scoped). Handles the
# `ports:` short syntax only, which is what these stacks use.
service_ports() { # service_ports <compose> <service>
  python3 - "$1" "$2" <<'PY'
import re
import sys

src = open(sys.argv[1], encoding="utf-8").read().splitlines()
svc = sys.argv[2]
block = []
inside = False
for line in src:
    if not inside:
        if re.match(r"^  %s:\s*$" % re.escape(svc), line):
            inside = True
        continue
    if re.match(r"^  \S", line) and not line.startswith("    "):
        break
    block.append(line)

in_ports = False
for line in block:
    stripped = line.strip()
    if stripped.startswith("ports:"):
        in_ports = True
        continue
    if in_ports and not stripped.startswith("- "):
        if stripped and not stripped.startswith("#"):
            in_ports = False
        continue
    if in_ports and stripped.startswith("- "):
        value = stripped[2:].split("#", 1)[0].strip().strip('"').strip("'")
        parts = value.split(":")
        if len(parts) == 3:
            ip, host, cont = parts
            print("%s:%s:%s" % (ip, host, cont))
        elif len(parts) == 2:
            print("%s:%s" % (parts[0], parts[1]))
PY
}

# --- A. Plex nginx publishes 8091, keeps 32560, releases 80 -----------------
PLEX_PORTS=$(service_ports "$PLEX_COMPOSE" nginx | tr '\n' ' ')
if printf '%s' "$PLEX_PORTS" | grep -qE '(^| )([0-9.]+:)?'"$CHAIN_PORT"':80( |$)'; then
  ok "Plex nginx publishes $CHAIN_PORT->80"
else
  fail "Plex nginx does not publish $CHAIN_PORT->80 (ports: ${PLEX_PORTS:-none})"
fi
if printf '%s' "$PLEX_PORTS" | grep -qE '(^| )([0-9.]+:)?80:80( |$)'; then
  fail "Plex nginx still publishes host port 80"
else
  ok "Plex nginx no longer publishes host port 80"
fi
if printf '%s' "$PLEX_PORTS" | grep -qE '(^| )([0-9.]+:)?32560:80( |$)'; then
  ok "Plex nginx keeps 32560->80"
else
  fail "Plex nginx lost 32560->80 (ports: ${PLEX_PORTS:-none})"
fi
# 0.0.0.0:8091 is taken by a local service; publishing on the LAN IP is the
# only binding that starts, so it is part of the contract, not an accident.
if printf '%s' "$PLEX_PORTS" | grep -qE "(^| )$HOST_IP:$CHAIN_PORT:80( |$)"; then
  ok "Plex nginx binds $CHAIN_PORT on $HOST_IP (loopback $CHAIN_PORT is taken)"
else
  fail "Plex nginx does not bind $CHAIN_PORT on $HOST_IP (loopback $CHAIN_PORT is taken)"
fi

# --- B. anime2 publishes 80, keeps 32562, drops 8090 ------------------------
env_value() { # env_value <file> <key>
  sed -n "s/^$2=//p" "$1" | head -1
}
http_port=$(env_value "$ANIME2_ENV" NGINX_HTTP_PORT)
alt_port=$(env_value "$ANIME2_ENV" NGINX_ALT_PORT)
if [ "$http_port" = "80" ]; then
  ok "anime2 NGINX_HTTP_PORT is 80"
else
  fail "anime2 NGINX_HTTP_PORT is ${http_port:-unset} (wanted 80)"
fi
if [ "$alt_port" = "32562" ]; then
  ok "anime2 NGINX_ALT_PORT stays 32562"
else
  fail "anime2 NGINX_ALT_PORT is ${alt_port:-unset} (wanted 32562)"
fi
if grep -q '^NGINX_HTTP_PORT=8090$' "$ANIME2_ENV"; then
  fail "anime2 still publishes 8090"
else
  ok "anime2 no longer publishes 8090"
fi

# --- C. the unpublished app ports are chained through 8091 ----------------
# One line per chained name: "<name>\t<upstreams>\t<host_header yes|no>".
python3 - "$TEMPLATE_CONF" > "$STATE/chain.tsv" <<'PY'
import re
import sys

src = open(sys.argv[1], encoding="utf-8").read()
lines = [line.split("#", 1)[0] if line.lstrip().startswith("#") else line
         for line in src.splitlines()]
lines = [re.sub(r"\s+#.*$", "", line) for line in lines]

TARGETS = ("sonarr", "seerr", "qbittorrent")
blocks = []
names = []
ups = []
host_header = False
depth = 0
inside = False
collect_names = False
name_buf = []

for line in lines:
    if not inside:
        if re.match(r"^\s*server\s*\{", line):
            inside = True
            depth = 0
            names, ups, host_header = [], [], False
            collect_names = False
            name_buf = []
    if inside:
        stripped = line.strip()
        if collect_names:
            name_buf.append(stripped)
            if ";" in stripped:
                raw = " ".join(name_buf)
                raw = raw[: raw.index(";")]
                names.extend(raw.split())
                collect_names = False
                name_buf = []
        elif stripped.startswith("server_name"):
            rest = stripped[len("server_name"):].strip()
            if ";" in rest:
                names.extend(rest[: rest.index(";")].split())
            else:
                collect_names = True
                name_buf = [rest]

        match = re.match(r"set\s+\$\w+\s+([^\s;]+)\s*;", stripped)
        if match:
            ups.append(match.group(1))
        if re.match(r"proxy_set_header\s+Host\s+\$host\s*;", stripped):
            host_header = True

        depth += line.count("{") - line.count("}")
        if depth == 0:
            inside = False
            blocks.append((names, ups, host_header))

for target in TARGETS:
    found = next((b for b in blocks if target + ".localhost" in b[0]), None)
    if found is None:
        print("%s\t\tno" % target)
    else:
        print("%s\t%s\t%s" % (target, " ".join(found[1]),
                              "yes" if found[2] else "no"))
PY

while IFS=$'\t' read -r name upstreams host_header; do
  if printf '%s' "$upstreams" | grep -qF "$HOST_IP:$CHAIN_PORT"; then
    ok "$name.localhost is chained through $HOST_IP:$CHAIN_PORT"
  else
    fail "$name.localhost is not chained (upstreams: ${upstreams:-none})"
  fi
  if [ "$host_header" = "yes" ]; then
    ok "$name chain preserves the Host header"
  else
    fail "$name chain does not set proxy_set_header Host \$host"
  fi
done < "$STATE/chain.tsv"
if grep -qE 'set \$[a-z_]+_upstream 192\.168\.1\.12:(8989|5055|8081);' "$TEMPLATE_CONF"; then
  fail "template still points at an unpublished app port (8989/5055/8081)"
else
  ok "template no longer points at an unpublished app port"
fi

# --- D. deployed template copy matches the versioned one ------------------
repo_sum=$(sha256sum "$TEMPLATE_CONF" | cut -d' ' -f1)
host_sum=$(sha256sum "$HOST_TEMPLATE" | cut -d' ' -f1)
if [ "$repo_sum" = "$host_sum" ]; then
  ok "deployed template copy matches the versioned template"
else
  fail "deployed template copy diverges (repo $repo_sum, host $host_sum)"
fi

# --- E. the host plugin probes the port-80 health endpoint ----------------
health=$(python3 - "$HOST_EVENTS" <<'PY'
import json
import sys

doc = json.load(open(sys.argv[1], encoding="utf-8"))
for instance in (doc.get("nginx") or {}).get("instances") or []:
    if instance.get("name") == "anime2":
        print(instance.get("health_url", ""))
        break
PY
)
if [ "$health" = "http://127.0.0.1/health" ]; then
  ok "host nginx anime2 health_url is http://127.0.0.1/health"
else
  fail "host nginx anime2 health_url is ${health:-unset} (wanted http://127.0.0.1/health)"
fi

# --- F. runtime (opt-in) ---------------------------------------------------
if [ "$CUTOVER_RUNTIME" = "1" ]; then
  STATE_DIR=${NERVATURE_STATE:-$(dirname "$HOST_EVENTS")}
  if [ -z "${NERVATURE_TOKEN:-}" ] && [ -r "$STATE_DIR/mesh-token" ]; then
    NERVATURE_TOKEN=$(cat "$STATE_DIR/mesh-token")
  fi
  if [ -z "${NERVATURE_TOKEN:-}" ]; then
    fail "runtime: no mesh token (NERVATURE_TOKEN or $STATE_DIR/mesh-token)"
  else
    export NERVATURE_TOKEN
  fi

  code() { # code <url> [curl args...]
    local url=$1
    shift
    curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@" "$url" 2>/dev/null || true
  }

  c=$(code "http://127.0.0.1/health")
  if [ "$c" = "200" ]; then
    ok "port 80 serves /health with 200"
  else
    fail "port 80 /health answered ${c:-000} (wanted 200)"
  fi

  c=$(code "http://127.0.0.1:8090/health")
  if [ "$c" = "000" ]; then
    ok "port 8090 is closed (old anime2 publish)"
  else
    fail "port 8090 still answers with $c"
  fi

  c=$(code "http://$HOST_IP:$CHAIN_PORT/")
  if [ "$c" != "000" ]; then
    ok "Plex nginx answers on $HOST_IP:$CHAIN_PORT ($c)"
  else
    fail "Plex nginx does not answer on $HOST_IP:$CHAIN_PORT"
  fi

  for port in 32560 32562; do
    c=$(code "http://127.0.0.1:$port/")
    if [ "$c" != "000" ]; then
      ok "alt port $port answers ($c)"
    else
      fail "alt port $port does not answer"
    fi
  done

  for container in nginx anime2-nginx; do
    out=$(docker exec "$container" nginx -t 2>&1 | tail -2 | tr '\n' ' ')
    if printf '%s' "$out" | grep -q 'test is successful'; then
      ok "$container: nginx -t is successful"
    else
      fail "$container: nginx -t failed (${out:-no output})"
    fi
  done

  hits=$(docker exec anime2-nginx grep -cE '192\.168\.1\.12:(8989|5055|8081)' /etc/nginx/nginx.conf || true)
  if [ "${hits:-0}" = "0" ]; then
    ok "rendered conf carries no unpublished app port"
  else
    fail "rendered conf still carries $hits unpublished app port line(s)"
  fi

  if [ -n "${NERVATURE_TOKEN:-}" ]; then
    status=$(nrv nginx status 2>/dev/null || true)
    if printf '%s' "$status" | grep -q 'instance: anime2 .*health=ok'; then
      ok "nrv nginx status reports anime2 health=ok"
    else
      fail "nrv nginx status does not report health=ok ($(printf '%s' "$status" | head -2 | tr '\n' ' '))"
    fi
  fi

  chain=$(docker exec anime2-nginx curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$HOST_IP:$CHAIN_PORT/" 2>/dev/null || true)
  if [ "$chain" != "000" ]; then
    ok "chain target $HOST_IP:$CHAIN_PORT is reachable from anime2-nginx ($chain)"
  else
    fail "chain target $HOST_IP:$CHAIN_PORT is not reachable from anime2-nginx"
  fi
else
  skip "runtime checks off (CUTOVER_RUNTIME=1 to probe the live ports and plugin)"
fi

# --- G. cutover window contract ------------------------------------------
# The measurement is a host fact recorded when T3 ran (Plex answered until
# 11:17:11.852Z, anime2-nginx answered from 11:17:21.599Z); re-measuring it
# here would mean cutting the ports over again, which this wave must not do.
WINDOW_RECORD=${WINDOW_RECORD:-$HERE/nginx-port80-window.record}
if [ -f "$WINDOW_RECORD" ]; then
  measured=$(sed -n 's/^measured_window_seconds=//p' "$WINDOW_RECORD" | head -1)
  max=$(sed -n 's/^max_window_seconds=//p' "$WINDOW_RECORD" | head -1)
  if [ -n "$measured" ] && [ -n "$max" ] \
    && awk -v m="$measured" -v x="$max" 'BEGIN { exit (m + 0 < x + 0) ? 0 : 1 }'; then
    ok "cutover window ${measured}s is under the revised ${max}s requirement"
  else
    fail "cutover window ${measured:-unset}s is not under ${max:-unset}s"
  fi
else
  fail "window record $WINDOW_RECORD missing (measured cutover window unproven)"
fi

# --- H. rollback readiness -----------------------------------------------
# Only the inputs of the documented inverse-order rollback are checked: the
# rollback is not exercised in production (it would open a new window).
for pair in \
  "$PLEX_COMPOSE.bak-nginx-p80-*:plex compose backup" \
  "$ANIME2_ENV.bak-nginx-p80-*:anime2 env backup" \
  "$HOST_TEMPLATE.bak-t3-*:anime2 template backup"; do
  glob=${pair%%:*}
  label=${pair#*:}
  found=""
  for file in $glob; do
    if [ -s "$file" ]; then
      found=$file
      break
    fi
  done
  if [ -n "$found" ]; then
    ok "rollback input present: $label"
  else
    fail "rollback input missing: $label ($glob)"
  fi
done

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
