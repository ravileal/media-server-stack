#!/bin/bash
# ============================================================
# container-probe.sh — HTTP probes executed INSIDE a target container
#
# The pipeline executor runs in a Docker bridge (e.g. media_net), so the
# executor's 127.0.0.1 is NOT the host/container loopback and a published
# `-p 127.0.0.1:<port>` is unreachable from inside the executor container.
# Every smoke/compat probe therefore runs a tool inside the target container
# namespace via `docker exec` and copies the response body out with `docker cp`.
#
# Single owner of:
#   - tool detection (curl, python3, node, wget) with a preferred tool/fallback;
#   - HTTP probes (GET/DELETE/POST with optional JSON body) returning the
#     HTTP status and body file;
#   - fail-closed when no tool is available or docker exec/cp fails.
# Source this file; it writes nothing on its own.
# ============================================================

container_probe_detect() { # <docker> <container> [preferred] -> sets CONTAINER_PROBE_TOOL
  local docker="$1" container="$2" preferred="${3:-}"
  local -a order=()
  local tool
  if [ -n "$preferred" ]; then
    order+=("$preferred")
  fi
  for tool in python3 node curl wget; do
    [ "$tool" = "$preferred" ] && continue
    order+=("$tool")
  done
  for tool in "${order[@]}"; do
    case "$tool" in
      python3)
        if "$docker" exec "$container" python3 -c 'import urllib.request' >/dev/null 2>&1; then
          CONTAINER_PROBE_TOOL="python3"
          return 0
        fi
        ;;
      node)
        if "$docker" exec "$container" node -e 'process.exit(typeof fetch === "function" ? 0 : 1)' >/dev/null 2>&1; then
          CONTAINER_PROBE_TOOL="node"
          return 0
        fi
        ;;
      curl)
        if "$docker" exec "$container" curl --version >/dev/null 2>&1; then
          CONTAINER_PROBE_TOOL="curl"
          return 0
        fi
        ;;
      wget)
        if "$docker" exec "$container" wget --version >/dev/null 2>&1 \
           || "$docker" exec "$container" sh -c 'command -v wget >/dev/null 2>&1' >/dev/null 2>&1; then
          CONTAINER_PROBE_TOOL="wget"
          return 0
        fi
        ;;
    esac
  done
  CONTAINER_PROBE_TOOL=""
  return 1
}

container_probe_request() { # <docker> <container> <tool> <method> <url> <outfile> <timeout> [body] -> prints HTTP status
  local docker="$1" container="$2" tool="$3" method="$4" url="$5" outfile="$6" timeout="$7"
  local body="${8:-}"
  local tmp="/tmp/.pipeline-probe.$$.${RANDOM:-0}"
  local status=""
  case "$tool" in
    python3)
      status=$("$docker" exec "$container" python3 -c '
import sys, urllib.request, urllib.error
method, url, out, timeout = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])
body = sys.argv[5].encode() if len(sys.argv) > 5 and sys.argv[5] else None
headers = {"Content-Type": "application/json"} if body is not None else {}
req = urllib.request.Request(url, data=body, method=method, headers=headers)
try:
    resp = urllib.request.urlopen(req, timeout=timeout)
    code, data = resp.getcode(), resp.read()
except urllib.error.HTTPError as err:
    code, data = err.code, err.read()
except Exception as exc:
    sys.stderr.write("probe: %s\n" % exc)
    sys.exit(1)
with open(out, "wb") as fh:
    fh.write(data)
print(code)
' "$method" "$url" "$tmp" "$timeout" "$body") || return 1
      ;;
    node)
      status=$("$docker" exec "$container" node -e '
const fs = require("node:fs");
const [method, url, out, timeout, body] = process.argv.slice(1);
(async () => {
  try {
    const opts = { method, signal: AbortSignal.timeout(Math.round(parseFloat(timeout) * 1000)) };
    if (body) { opts.body = body; opts.headers = { "Content-Type": "application/json" }; }
    const res = await fetch(url, opts);
    fs.writeFileSync(out, Buffer.from(await res.arrayBuffer()));
    console.log(res.status);
  } catch (err) {
    console.error("probe: " + err.message);
    process.exit(1);
  }
})();
' "$method" "$url" "$tmp" "$timeout" "$body") || return 1
      ;;
    curl)
      if [ -n "$body" ]; then
        status=$("$docker" exec "$container" curl -sS --max-time "$timeout" -X "$method" \
          -H 'Content-Type: application/json' --data-binary "$body" -o "$tmp" -w '%{http_code}' "$url") || return 1
      else
        status=$("$docker" exec "$container" curl -sS --max-time "$timeout" -X "$method" -o "$tmp" -w '%{http_code}' "$url") || return 1
      fi
      ;;
    wget)
      status=$("$docker" exec "$container" sh -c '
        out=$1; method=$2; timeout=$3; url=$4; body=$5; hdr="${out}.hdr"
        rm -f "$out" "$hdr"
        if [ "$method" = "GET" ]; then
          wget -q -S -O "$out" -T "$timeout" "$url" 2>"$hdr" || true
        elif [ -n "$body" ]; then
          wget -q -S --method="$method" --header="Content-Type: application/json" --body-data="$body" -O "$out" -T "$timeout" "$url" 2>"$hdr" || true
        else
          wget -q -S --method="$method" -O "$out" -T "$timeout" "$url" 2>"$hdr" || true
        fi
        code=$(awk "/HTTP\\// {c=\\$2} END{print c}" "$hdr" 2>/dev/null)
        echo "${code:-000}"
      ' sh "$tmp" "$method" "$timeout" "$url" "$body") || return 1
      ;;
    *)
      return 1
      ;;
  esac
  status="$(printf '%s' "$status" | tr -d '\r\n' | head -c 8)"
  if ! [[ "$status" =~ ^[1-5][0-9][0-9]$ ]]; then
    return 1
  fi
  if ! "$docker" cp "$container:$tmp" "$outfile" >/dev/null 2>&1; then
    return 1
  fi
  printf '%s' "$status"
  return 0
}
