#!/bin/bash
# ============================================================
# nginx-port80-mdns.test.sh — mDNS names and health_url for the port-80 cutover.
#
# The managed nginx (`anime2-nginx`) takes over port 80, so every LAN alias the
# template authors (`<label>.ravipc-cachy.local`) must be published by the host
# mDNS block — otherwise the name resolves nowhere even though nginx serves it.
# The host nginx plugin must also probe the new port: `health_url` has to be
# `http://127.0.0.1/health`, or `nrv nginx apply` rolls back for a healthy
# server (probe on the dead 8090).
#
# Contract under test:
#   A. every LAN alias authored in the template has its label in the host
#      `mdns.names` (the list the running hub reconciles)
#   B. the same label is declared in the versioned source `mdns.names`, so the
#      next deploy declares the same set
#   C. neither list carries a duplicate, and both keep mDNS enabled
#   D. the host `nginx` instance `anime2` probes `http://127.0.0.1/health`
#      (a versioned `nginx` block, when present, must match)
#   E. runtime (opt-in, MDNS_RUNTIME=1): each name resolves via `avahi-resolve`
#      and the hub reports it on `GET /mdns/address`
#
# Env:
#   TEMPLATE_CONF  default <repo>/nginx/nginx.conf
#   HOST_EVENTS    default ~/.local/state/nervature/events.json
#   SRC_EVENTS     default <repo>/scripts/events.json
#   LAN_DOMAIN     default ravipc-cachy.local
#   HEALTH_URL     default http://127.0.0.1/health
#   MDNS_RUNTIME   1 to also check avahi + /mdns/address (host must be live)
#   NERVATURE_TOKEN / NERVATURE_STATE  mesh token for the runtime section
#                  (default <dir of HOST_EVENTS>/mesh-token; never printed)
#
# Prints ok/FAIL per assertion and exits 1 when any case fails.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)

TEMPLATE_CONF=${TEMPLATE_CONF:-$REPO/nginx/nginx.conf}
HOST_EVENTS=${HOST_EVENTS:-$HOME/.local/state/nervature/events.json}
SRC_EVENTS=${SRC_EVENTS:-$REPO/scripts/events.json}
LAN_DOMAIN=${LAN_DOMAIN:-ravipc-cachy.local}
HEALTH_URL=${HEALTH_URL:-http://127.0.0.1/health}
MDNS_RUNTIME=${MDNS_RUNTIME:-0}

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

for file in "$TEMPLATE_CONF" "$HOST_EVENTS" "$SRC_EVENTS"; do
  [ -f "$file" ] || {
    printf 'FAIL - %s missing\n' "$file"
    exit 1
  }
done

# LAN labels authored literally in the template: `server_name a.localhost
# a.<LAN_DOMAIN> a.vpn` can span several lines, so join directives by `;`.
lan_labels() { # lan_labels <conf> <domain>
  python3 - "$1" "$2" <<'PY'
import re
import sys

src = open(sys.argv[1], encoding="utf-8").read()
suffix = "." + sys.argv[2]
# Drop whole-line comments only; these configs carry no `#` inside quotes.
src = "\n".join(line for line in src.splitlines()
                if not line.lstrip().startswith("#"))
labels = []
for directive in re.findall(r"server_name\s+([^;]+);", src):
    for name in directive.split():
        if name.endswith(suffix):
            label = name[: -len(suffix)]
            if label not in labels:
                labels.append(label)
print("\n".join(sorted(labels)))
PY
}

# One name per line; `__DISABLED__`/`__ERROR__` markers make the failure explicit.
mdns_names() { # mdns_names <events.json>
  python3 - "$1" <<'PY'
import json
import sys

try:
    doc = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception as exc:  # noqa: BLE001 - the harness wants the reason printed
    print("__ERROR__ " + str(exc))
    raise SystemExit(0)
block = doc.get("mdns")
if not block:
    print("__MISSING__")
    raise SystemExit(0)
if not block.get("enabled"):
    print("__DISABLED__")
for name in block.get("names") or []:
    print(name)
PY
}

nginx_health_url() { # nginx_health_url <events.json> <instance>
  python3 - "$1" "$2" <<'PY'
import json
import sys

doc = json.load(open(sys.argv[1], encoding="utf-8"))
block = doc.get("nginx")
if block is None:
    print("__MISSING__")
    raise SystemExit(0)
for instance in block.get("instances") or []:
    if instance.get("name") == sys.argv[2]:
        print(instance.get("health_url", "__NO_HEALTH_URL__"))
        raise SystemExit(0)
print("__NO_INSTANCE__")
PY
}

contains() { # contains <needle> <haystack...>
  local needle=$1
  shift
  local item
  for item in "$@"; do
    [ "$item" = "$needle" ] && return 0
  done
  return 1
}

has_duplicates() { # has_duplicates <list...>
  printf '%s\n' "$@" | sort | uniq -d | head -1
}

mapfile -t LABELS < <(lan_labels "$TEMPLATE_CONF" "$LAN_DOMAIN")
if [ "${#LABELS[@]}" -eq 0 ]; then
  fail "template authors no .$LAN_DOMAIN alias"
fi

mapfile -t HOST_NAMES < <(mdns_names "$HOST_EVENTS")
mapfile -t SRC_NAMES < <(mdns_names "$SRC_EVENTS")

# --- A/B. every authored alias is published (host runtime + versioned source) ---
for label in "${LABELS[@]+"${LABELS[@]}"}"; do
  if contains "$label" "${HOST_NAMES[@]+"${HOST_NAMES[@]}"}"; then
    ok "host mdns publishes $label.$LAN_DOMAIN"
  else
    fail "host mdns is missing $label.$LAN_DOMAIN"
  fi
  if contains "$label" "${SRC_NAMES[@]+"${SRC_NAMES[@]}"}"; then
    ok "source mdns declares $label.$LAN_DOMAIN"
  else
    fail "source mdns is missing $label.$LAN_DOMAIN"
  fi
done

# --- C. enabled + no duplicate labels -------------------------------------
if contains "__DISABLED__" "${HOST_NAMES[@]+"${HOST_NAMES[@]}"}"; then
  fail "host mdns block is disabled"
elif contains "__MISSING__" "${HOST_NAMES[@]+"${HOST_NAMES[@]}"}"; then
  fail "host events.json has no mdns block"
else
  ok "host mdns block is enabled"
fi
if contains "__DISABLED__" "${SRC_NAMES[@]+"${SRC_NAMES[@]}"}"; then
  fail "source mdns block is disabled"
elif contains "__MISSING__" "${SRC_NAMES[@]+"${SRC_NAMES[@]}"}"; then
  fail "source events.json has no mdns block"
else
  ok "source mdns block is enabled"
fi

dup=$(has_duplicates "${HOST_NAMES[@]+"${HOST_NAMES[@]}"}" || true)
if [ -z "$dup" ]; then
  ok "host mdns names have no duplicate"
else
  fail "host mdns names repeat: $dup"
fi
dup=$(has_duplicates "${SRC_NAMES[@]+"${SRC_NAMES[@]}"}" || true)
if [ -z "$dup" ]; then
  ok "source mdns names have no duplicate"
else
  fail "source mdns names repeat: $dup"
fi

# --- D. the host plugin probes the port-80 health endpoint ----------------
host_health=$(nginx_health_url "$HOST_EVENTS" anime2)
case "$host_health" in
  "$HEALTH_URL") ok "host nginx anime2 health_url is $HEALTH_URL" ;;
  __MISSING__) fail "host events.json has no nginx block" ;;
  __NO_INSTANCE__) fail "host nginx block has no anime2 instance" ;;
  *) fail "host nginx anime2 health_url is $host_health (wanted $HEALTH_URL)" ;;
esac

# The versioned template deliberately declares no `nginx` block: the render
# copies unknown sections into the stack's events.json, and a plugin owned by
# the anime2 hub would fight the host over the same generated conf. The host
# is the single owner, so only a file that already declares the block is held
# to the same value.
src_health=$(nginx_health_url "$SRC_EVENTS" anime2)
case "$src_health" in
  __MISSING__)
    skip "source declares no nginx block (host owns the plugin)"
    ;;
  "$HEALTH_URL") ok "source nginx anime2 health_url is $HEALTH_URL" ;;
  *) fail "source nginx anime2 health_url is $src_health (wanted $HEALTH_URL)" ;;
esac

# --- E. runtime publication (opt-in) -------------------------------------
if [ "$MDNS_RUNTIME" = "1" ]; then
  STATE_DIR=${NERVATURE_STATE:-$(dirname "$HOST_EVENTS")}
  if [ -z "${NERVATURE_TOKEN:-}" ] && [ -r "$STATE_DIR/mesh-token" ]; then
    NERVATURE_TOKEN=$(cat "$STATE_DIR/mesh-token")
  fi
  if [ -z "${NERVATURE_TOKEN:-}" ]; then
    fail "runtime: no mesh token (NERVATURE_TOKEN or $STATE_DIR/mesh-token)"
  else
    export NERVATURE_TOKEN
    for label in "${LABELS[@]+"${LABELS[@]}"}"; do
      fqdn="$label.$LAN_DOMAIN"
      resolved=""
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        resolved=$(avahi-resolve -4 -n "$fqdn" 2>/dev/null | awk '{print $2}' || true)
        [ -n "$resolved" ] && break
        sleep 1
      done
      if [ -n "$resolved" ]; then
        ok "avahi resolves $fqdn -> $resolved"
      else
        fail "avahi does not resolve $fqdn"
      fi
      address=$(nrv mdns address "$label" --json 2>/dev/null | python3 -c '
import json
import sys
try:
    doc = json.load(sys.stdin)
except Exception:
    print("")
else:
    print(doc.get("address", ""))
' || true)
      if [ -n "$address" ]; then
        ok "/mdns/address reports $label -> $address"
      else
        fail "/mdns/address does not report $label"
      fi
    done
  fi
else
  skip "runtime checks off (MDNS_RUNTIME=1 to resolve avahi + /mdns/address)"
fi

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
