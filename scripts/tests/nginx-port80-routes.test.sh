#!/bin/bash
# ============================================================
# nginx-port80-routes.test.sh — contract of the port-80 cutover routes.
#
# The managed nginx (`anime2-nginx`, rendered from nginx/nginx.conf) takes over
# port 80, so every route served today by the Plex nginx must exist in the
# template and production names must point at the host (192.168.1.12:<real
# port>), never at a sandbox container of the anime2 stack.
#
# Source of truth for the route list: the live Plex config
# (PLEX_CONF, default /opt/stacks/plex/nginx/nginx.conf). Template:
# TEMPLATE_CONF, default <repo>/nginx/nginx.conf.
#
# Contract under test:
#   A. every `.localhost` name of the Plex config exists in the template
#   B. the template adds no `.localhost` name the Plex does not serve
#   C. each route points at the decided destination (spec 2026-12-13)
#   D. production names resolve to 192.168.1.12:<port>, never a container
#   E. exactly one `default_server`, on the Plex block the headless render
#      swaps to the AniDeck block; render markers keep `nrv nginx apply` alive
#   F. the `anime2.localhost` gate (:9381) is gone
#   G. the rendered conf (player -> LAN/VPN aliases with suffix 2 -> headless)
#      declares no `server_name` twice, and the explicit `plex2`/`transmission2`/
#      `hub2` blocks keep their published `<nome>.<dominio>` aliases: the render
#      must not derive `plex2.<dominio>` from `plex.localhost` (explicit wins)
#
# Prints ok/FAIL per assertion and exits 1 when any case fails.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)

PLEX_CONF=${PLEX_CONF:-/opt/stacks/plex/nginx/nginx.conf}
TEMPLATE_CONF=${TEMPLATE_CONF:-$REPO/nginx/nginx.conf}
LAN_DOMAIN=${LAN_DOMAIN:-ravipc-cachy.local}
VPN_DOMAIN=${VPN_DOMAIN:-ravipc-cachy.internal}
HOST_IP=${HOST_IP:-192.168.1.12}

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

for file in "$PLEX_CONF" "$TEMPLATE_CONF"; do
  [ -f "$file" ] || {
    printf 'FAIL - %s missing\n' "$file"
    exit 1
  }
done

STATE=$(mktemp -d "${TMPDIR:-/tmp}/nginx-port80-routes.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

# Dump one line per `server` block: "<server_names>\t<upstream values>".
# Comments and multi-line `server_name` lists are handled; a block without an
# upstream prints an empty second field.
parse_blocks() { # parse_blocks <conf> <out-file>
  python3 - "$1" "$2" <<'PY'
import re
import sys

src = open(sys.argv[1], encoding="utf-8").read()
lines = [line.split("#", 1)[0] if line.lstrip().startswith("#") else line
         for line in src.splitlines()]
# Strip trailing comments only when they follow code, keeping `#` inside quotes
# out of scope: this config carries no quotes.
lines = [re.sub(r"\s+#.*$", "", line) for line in lines]

blocks = []
names = []
ups = []
depth = 0
inside = False
collect_names = False
name_buf = []

for line in lines:
    if not inside:
        if re.match(r"^\s*server\s*\{", line):
            inside = True
            depth = 0
            names, ups = [], []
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

        depth += line.count("{") - line.count("}")
        if depth == 0:
            inside = False
            blocks.append((names, ups))

with open(sys.argv[2], "w", encoding="utf-8") as out:
    for names, ups in blocks:
        out.write("{}\t{}\n".format(" ".join(names), " ".join(ups)))
PY
}

parse_blocks "$PLEX_CONF" "$STATE/plex.tsv"
parse_blocks "$TEMPLATE_CONF" "$STATE/template.tsv"

declare -A NAME_BLOCK=()
declare -A BLOCK_UPS=()
TEMPLATE_LOCALHOST=()

block_index=0
while IFS=$'\t' read -r names ups; do
  block_index=$((block_index + 1))
  BLOCK_UPS[$block_index]="$ups"
  for name in $names; do
    if [ -z "${NAME_BLOCK[$name]+set}" ]; then
      NAME_BLOCK[$name]=$block_index
    else
      # A name declared by two blocks is silently ignored by nginx (first wins),
      # so the old map-first-hit behaviour would hide the regression.
      fail "duplicate server_name in template: $name"
    fi
    case "$name" in
      *.localhost) TEMPLATE_LOCALHOST+=("$name") ;;
    esac
  done
done <"$STATE/template.tsv"

if [ "$block_index" -eq 0 ]; then
  fail "template has no server block"
fi

# --- A. every route the Plex serves exists in the template -----------------
# One assertion per Plex server block, printing every missing name.
missing_total=0
while IFS=$'\t' read -r names ups; do
  [ -n "$names" ] || continue
  label=""
  missing=""
  for name in $names; do
    case "$name" in
      *.localhost)
        [ -n "$label" ] || label=$name
        if [ -z "${NAME_BLOCK[$name]+set}" ]; then
          missing="$missing $name"
        fi
        ;;
    esac
  done
  [ -n "$label" ] || continue
  if [ -z "$missing" ]; then
    ok "route present: $label"
  else
    fail "route missing from template:$missing (from $label)"
    missing_total=$((missing_total + 1))
  fi
done <"$STATE/plex.tsv"

# --- B. no `.localhost` name the Plex does not serve ----------------------
declare -A PLEX_LOCALHOST=()
while IFS=$'\t' read -r names ups; do
  for name in $names; do
    case "$name" in
      *.localhost) PLEX_LOCALHOST[$name]=1 ;;
    esac
  done
done <"$STATE/plex.tsv"

extra=""
for name in "${TEMPLATE_LOCALHOST[@]+"${TEMPLATE_LOCALHOST[@]}"}"; do
  # anideck.localhost e' alias declarado da Frente K (nome do servico no
  # bloco anime) — excecao unica ao contrato B, destino conferido na secao C.
  [ "$name" = "anideck.localhost" ] && continue
  if [ -z "${PLEX_LOCALHOST[$name]+set}" ]; then
    extra="$extra $name"
  fi
done
if [ -z "$extra" ]; then
  ok "no template-only .localhost name"
else
  fail "template serves names the Plex does not:$extra"
fi

# --- C/D. decided destination per route -----------------------------------
# name -> expected upstream. Production names carry the host IP; the sandbox
# `2` routes keep their published sandbox port; anime/anime2 are the stack's
# own AniDeck; hub/player/transmission stay the stack's own services.
declare -A EXPECTED=()
EXPECTED[plex.localhost]="$HOST_IP:32400"
EXPECTED[sonarr.localhost]="$HOST_IP:8091"
EXPECTED[transmission.localhost]="transmission:9091"
EXPECTED[anime.localhost]="anideck:8481"
EXPECTED[anideck.localhost]="anideck:8481"
EXPECTED[jellyfin.localhost]="$HOST_IP:8496"
EXPECTED[hub2.localhost]="$HOST_IP:8495"
EXPECTED[transmission2.localhost]="$HOST_IP:8491"
EXPECTED[plex2.localhost]="$HOST_IP:8497"
EXPECTED[sonarr3.localhost]="$HOST_IP:32561"
EXPECTED[player.localhost]="player:8080"
EXPECTED[qbittorrent.localhost]="$HOST_IP:8091"
EXPECTED[seerr.localhost]="$HOST_IP:8091"
EXPECTED[hub.localhost]="hub:8095"
EXPECTED[couple.localhost]="$HOST_IP:3000"
EXPECTED[anime2.localhost]="anideck:8481"
EXPECTED[nerv.localhost]="$HOST_IP:8097"

# Production names must never fall back to a container of the anime2 stack.
PRODUCTION_NAMES="plex.localhost sonarr.localhost qbittorrent.localhost seerr.localhost jellyfin.localhost couple.localhost nerv.localhost"

for name in plex.localhost sonarr.localhost transmission.localhost anime.localhost anideck.localhost \
  jellyfin.localhost hub2.localhost transmission2.localhost plex2.localhost \
  sonarr3.localhost player.localhost qbittorrent.localhost seerr.localhost \
  hub.localhost couple.localhost anime2.localhost nerv.localhost; do
  want=${EXPECTED[$name]}
  if [ -z "${NAME_BLOCK[$name]+set}" ]; then
    fail "destination $name: route absent"
    continue
  fi
  ups=${BLOCK_UPS[${NAME_BLOCK[$name]}]}
  if [ -z "$ups" ]; then
    fail "destination $name: block has no upstream"
    continue
  fi
  wrong=""
  for up in $ups; do
    [ "$up" = "$want" ] || wrong="$wrong $up"
  done
  if [ -z "$wrong" ]; then
    ok "destination $name -> $want"
  else
    fail "destination $name: $wrong (wanted $want)"
  fi
done

for name in $PRODUCTION_NAMES; do
  [ -n "${NAME_BLOCK[$name]+set}" ] || continue
  ups=${BLOCK_UPS[${NAME_BLOCK[$name]}]}
  bad=""
  for up in $ups; do
    case "$up" in
      "$HOST_IP":*) ;;
      *) bad="$bad $up" ;;
    esac
  done
  if [ -z "$bad" ]; then
    ok "production name $name uses the host IP"
  else
    fail "production name $name points at a container:$bad"
  fi
done

# --- C-literal. production names keep their LAN/VPN aliases ---------------
# The render only appends `<label><suffix>.<domain>` to `.localhost` names, so
# with the anime2 suffix (2) a literal alias must be authored or the LAN name
# stops resolving on port 80.
for name in plex.localhost sonarr.localhost qbittorrent.localhost seerr.localhost \
  jellyfin.localhost couple.localhost nerv.localhost; do
  label=${name%.localhost}
  for alias in "$label.$LAN_DOMAIN" "$label.$VPN_DOMAIN"; do
    if [ -n "${NAME_BLOCK[$alias]+set}" ]; then
      ok "alias $alias present"
    else
      fail "alias $alias missing (authored literally)"
    fi
  done
done

# --- E. single default_server + headless render markers -------------------
defaults=$(grep -cE '^[[:space:]]*listen[[:space:]]+80[[:space:]]+default_server;' "$TEMPLATE_CONF" || true)
if [ "$defaults" = "1" ]; then
  ok "template has exactly one default_server"
else
  fail "template has $defaults default_server blocks (wanted 1)"
fi

plex_block=${NAME_BLOCK[plex.localhost]:-0}
if [ "$plex_block" -gt 0 ]; then
  # `listen` lines are not part of the parsed fields; locate the block by the
  # marker grep instead: the default_server must sit on the Plex block.
  if awk '
    /^[[:space:]]*server[[:space:]]*\{/ { inside = 1; has_plex = 0; has_default = 0 }
    inside && /server_name .*plex\.localhost/ { has_plex = 1 }
    inside && /listen[[:space:]]+80[[:space:]]+default_server;/ { has_default = 1 }
    inside && /^[[:space:]]*\}[[:space:]]*$/ {
      if (has_plex) { exit (has_default ? 0 : 1) }
      inside = 0
    }
  ' "$TEMPLATE_CONF"; then
    ok "default_server sits on the Plex block (headless swaps it to AniDeck)"
  else
    fail "default_server is not on the Plex block"
  fi
fi

for marker in 'marcador do render: plex:32400' 'marcador do render: anime-tracker:8481'; do
  if grep -qF "$marker" "$TEMPLATE_CONF"; then
    ok "render marker present: $marker"
  else
    fail "render marker missing: $marker"
  fi
done

# --- F. the old anime2 gate is gone ---------------------------------------
if grep -qF 'hub:9381' "$TEMPLATE_CONF"; then
  fail "anime2.localhost still routed through the hub gate (hub:9381)"
else
  ok "anime2.localhost no longer uses the hub gate"
fi

# --- G. rendered conf: explicit routes win, no duplicate server_name -------
# Emulate the deploy render chain on the versioned template in the setup.sh
# order (player, then LAN/VPN aliases with the anime2 suffix 2, then the
# headless default_server swap). The render derives `<label><suffix>.<domain>`
# from every `.localhost` name, so `plex.localhost` would produce
# `plex2.<domain>` — the name the explicit `plex2.localhost` block publishes
# for the sandbox. An explicitly declared alias wins: the render must skip it,
# and no `server_name` may be declared by two blocks.
SUFFIX=${SUFFIX:-2}
RENDER_DIR="$STATE/render"
mkdir -p "$RENDER_DIR"
python3 "$REPO/scripts/player-render-conf.py" "$TEMPLATE_CONF" \
  "$RENDER_DIR/1.player.conf" >/dev/null
LAN_DOMAIN_SUFFIX="$SUFFIX" python3 "$REPO/scripts/lan-domain-render.py" \
  "$RENDER_DIR/1.player.conf" "$RENDER_DIR/2.lan.conf" \
  "$LAN_DOMAIN" "$VPN_DOMAIN" >/dev/null
python3 "$REPO/scripts/headless-render-conf.py" "$RENDER_DIR/2.lan.conf" \
  "$RENDER_DIR/3.headless.conf" >/dev/null
RENDERED="$RENDER_DIR/3.headless.conf"

declare -A RENDERED_EXPECT=(
  [plex2.localhost]="$HOST_IP:8497"
  ["plex2.$LAN_DOMAIN"]="$HOST_IP:8497"
  ["plex2.$VPN_DOMAIN"]="$HOST_IP:8497"
  [transmission2.localhost]="$HOST_IP:8491"
  ["transmission2.$LAN_DOMAIN"]="$HOST_IP:8491"
  ["transmission2.$VPN_DOMAIN"]="$HOST_IP:8491"
  [hub2.localhost]="$HOST_IP:8495"
  ["hub2.$LAN_DOMAIN"]="$HOST_IP:8495"
  ["hub2.$VPN_DOMAIN"]="$HOST_IP:8495"
  ["plex.$LAN_DOMAIN"]="$HOST_IP:32400"
  ["transmission.$LAN_DOMAIN"]="transmission:9091"
  ["hub.$LAN_DOMAIN"]="hub:8095"
  ["anideck2.$LAN_DOMAIN"]="anideck:8481"
  ["anideck2.$LAN_DOMAIN.$VPN_DOMAIN"]="anideck:8481"
  [player.localhost]="player:8080"
  ["player.$LAN_DOMAIN"]="player:8080"
)
RENDERED_ARGS=()
for name in "${!RENDERED_EXPECT[@]}"; do
  RENDERED_ARGS+=("$name=${RENDERED_EXPECT[$name]}")
done

while IFS=$'\t' read -r verdict name want actual; do
  case "$verdict" in
    DUPS)
      if [ -z "$name" ]; then
        ok "rendered conf declares no server_name twice"
      else
        fail "rendered conf declares server_name twice:$name"
      fi
      ;;
    OK) ok "rendered alias $name -> $want" ;;
    MISS) fail "rendered conf is missing $name (wanted $want)" ;;
    DUP) fail "rendered conf declares $name in $want blocks" ;;
    NOUP) fail "rendered block for $name has no upstream (wanted $want)" ;;
    WRONG) fail "rendered $name -> $actual (wanted $want)" ;;
    *) fail "rendered check for $name returned '$verdict'" ;;
  esac
done < <(python3 - "$RENDERED" "${RENDERED_ARGS[@]}" <<'PY'
import re
import sys

path = sys.argv[1]
want = {}
for arg in sys.argv[2:]:
    name, upstream = arg.split("=", 1)
    want[name] = upstream

lines = []
for raw in open(path, encoding="utf-8").read().splitlines():
    stripped = raw.strip()
    if not stripped or stripped.startswith("#"):
        continue
    lines.append(re.sub(r"\s+#.*$", "", raw).strip())

blocks = []
names, ups = [], []
depth = 0
inside = False
pending = None
for line in lines:
    if not inside and re.match(r"^server\s*\{", line):
        inside = True
        depth = 0
        names, ups = [], []
        pending = None
    if inside:
        if pending is not None:
            pending += " " + line
            if ";" in line:
                names.extend(pending[: pending.index(";")].split())
                pending = None
        elif line.startswith("server_name"):
            rest = line[len("server_name"):]
            if ";" in rest:
                names.extend(rest[: rest.index(";")].split())
            else:
                pending = rest
        match = re.match(r"set\s+\$\w+\s+([^\s;]+)\s*;", line)
        if match:
            ups.append(match.group(1))
        depth += line.count("{") - line.count("}")
        if depth == 0:
            inside = False
            blocks.append((names, ups))

owners = {}
for index, (block_names, _) in enumerate(blocks):
    for name in block_names:
        owners.setdefault(name, []).append(index)

dups = sorted(name for name, indexes in owners.items() if len(indexes) > 1)
print("DUPS\t%s\t\t" % " ".join(dups))

for name, upstream in want.items():
    indexes = owners.get(name, [])
    if not indexes:
        print("MISS\t%s\t%s\t" % (name, upstream))
    elif len(indexes) > 1:
        print("DUP\t%s\t%d\t" % (name, len(indexes)))
    elif not blocks[indexes[0]][1]:
        print("NOUP\t%s\t%s\t" % (name, upstream))
    elif any(up != upstream for up in blocks[indexes[0]][1]):
        print("WRONG\t%s\t%s\t%s" % (name, upstream, " ".join(blocks[indexes[0]][1])))
    else:
        print("OK\t%s\t%s\t" % (name, upstream))
PY
)

printf '\n%d checks, %d failed\n' "$CHECKS" "$FAILS"
[ "$FAILS" = "0" ]
