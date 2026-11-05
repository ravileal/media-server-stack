#!/bin/bash
# ============================================================
# runner.test.sh — dispatch tests for executor/runner.py (no framework).
#
# Runs the real image with a temp directory mounted at /scripts, so it exercises the same
# path the hub uses (argv[1] = command name, script inherits stdout and its exit code).
# The cases that matter: each interpreter reaches the right binary, the allowlist refuses
# what is outside the directory (including a symlink pointing out), and an unknown name
# exits 64 with the available list.
#
#   bash executor/tests/runner.test.sh
#   HUB_EXECUTOR_IMAGE=hub-executor:local bash executor/tests/runner.test.sh
# ============================================================
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
IMAGE="${HUB_EXECUTOR_IMAGE:-hub-executor:local}"
FAILS=0
CASES=0

docker image inspect "$IMAGE" >/dev/null 2>&1 ||
  { echo "FAIL: image $IMAGE not found — run 'docker build -t $IMAGE executor/'" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Fixtures: one file per dispatch path, plus the three shapes that must stay out.
cat >"$WORK/shell.sh" <<'EOF'
#!/usr/bin/env bash
echo "shell:$BASH_VERSION"
echo "event:$EVENT_HUB_EVENT"
echo "args:$*"
EOF
cat >"$WORK/python.py" <<'EOF'
import os, sys
print("python:%d.%d" % sys.version_info[:2])
print("event:" + os.environ.get("EVENT_HUB_EVENT", ""))
print("args:" + " ".join(sys.argv[1:]))
EOF
cat >"$WORK/javascript.js" <<'EOF'
console.log("node:" + process.version);
console.log("event:" + (process.env.EVENT_HUB_EVENT || ""));
console.log("args:" + process.argv.slice(2).join(" "));
EOF
cat >"$WORK/vanilla" <<'EOF'
#!/bin/sh
echo "vanilla:ok"
EOF
chmod +x "$WORK/vanilla"
cat >"$WORK/not-executable" <<'EOF'
#!/bin/sh
echo "never"
EOF
chmod -x "$WORK/not-executable"
cat >"$WORK/failing.py" <<'EOF'
import sys
print("about to fail")
sys.exit(7)
EOF
# A symlink inside /scripts that points outside it: the allowlist must refuse it.
ln -s /etc/hostname "$WORK/escape.sh"

run() {  # run <command> [args...] -> stdout of the container
  docker run --rm -v "$WORK:/scripts:ro" -e EVENT_HUB_EVENT='{"source":"test"}' \
    "$IMAGE" "$@" 2>&1
}

check() {  # check <desc> <expected-exit> <expected-substring> <command> [args...]
  local desc="$1" want_code="$2" want_text="$3"
  shift 3
  CASES=$((CASES + 1))
  local out code
  out=$(run "$@")
  code=$?
  if [ "$code" != "$want_code" ]; then
    echo "FAIL: $desc — exit $code, wanted $want_code"
    printf '  output: %s\n' "$out"
    FAILS=$((FAILS + 1))
    return
  fi
  case "$out" in
    *"$want_text"*) echo "ok: $desc" ;;
    *)
      echo "FAIL: $desc — missing '$want_text' in output"
      printf '  output: %s\n' "$out"
      FAILS=$((FAILS + 1))
      ;;
  esac
}

echo "image: $IMAGE"
echo "scripts dir: $WORK (mounted read-only at /scripts)"

check ".sh runs under bash"                            0  "shell:5"      shell
check ".py runs under python3"                         0  "python:3."    python
check ".js runs under node"                            0  "node:v"       javascript
check "executable with unknown extension runs via shebang" 0 "vanilla:ok" vanilla
check "non-executable with unknown extension is refused" 64 "unknown command: not-executable" not-executable
check "symlink pointing outside the allowlist is refused" 64 "unknown command: escape" escape
check "missing command exits 64 with usage"            64 "usage:"       ""
check "exit code of the script is propagated"          7  "about to fail" failing
check "event reaches the script"                       0  'event:{"source":"test"}' javascript
check "extra arguments are forwarded"                  0  "args:a b"     python a b

# --list is the single source of truth for "what can this image dispatch": the sandbox
# pre-flight reads it instead of guessing extensions with a regex.
CASES=$((CASES + 1))
LIST=$(docker run --rm -v "$WORK:/scripts:ro" --entrypoint python3 "$IMAGE" /runner.py --list 2>&1)
LIST_CODE=$?
EXPECTED=$(printf 'failing\njavascript\npython\nshell\nvanilla')
if [ "$LIST_CODE" = "0" ] && [ "$LIST" = "$EXPECTED" ]; then
  echo "ok: --list prints the dispatchable names"
else
  echo "FAIL: --list — exit $LIST_CODE, output: $LIST"
  FAILS=$((FAILS + 1))
fi

echo
if [ "$FAILS" = "0" ]; then
  echo "$CASES de $CASES casos ok"
  exit 0
fi
echo "$FAILS de $CASES casos FALHARAM"
exit 1
