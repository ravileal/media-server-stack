#!/bin/bash
# Contract of the PROGRESS markers emitted by the four event-hub stages.
#
# The helper owns the marker format and writes ONLY to stderr (stdout carries the
# stage's JSON artifact). Every stage calls `progress n total "label"` at a
# section boundary. This test pins: helper existence/sink, sourcing with a loud
# failure when absent, counts 5/5/4/4, monotonic n with constant total, non-empty
# labels, plain-shell placement (never in $(...), never under >/dev/null, never
# inside the image fast path), and an unchanged final jq/printf/exit line.
set -euo pipefail

HERE=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/../.." && pwd)
SCRIPTS="$ROOT/executor/scripts"
HELPER="$SCRIPTS/pipeline-progress.sh"

CHECKS=0
FAILS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }

# desc, command... -> command must exit 0
cmd_ok() {
  local desc="$1"; shift
  CHECKS=$((CHECKS + 1))
  if "$@" >/dev/null 2>&1; then
    printf 'ok - %s\n' "$desc"
  else
    FAILS=$((FAILS + 1))
    printf 'FAIL - %s\n' "$desc"
  fi
}

val_eq() {
  local desc="$1" got="$2" want="$3"
  CHECKS=$((CHECKS + 1))
  if [ "$got" = "$want" ]; then
    printf 'ok - %s\n' "$desc"
  else
    FAILS=$((FAILS + 1))
    printf 'FAIL - %s (got <%s> want <%s>)\n' "$desc" "$got" "$want"
  fi
}

num_eq() {
  local desc="$1" got="$2" want="$3"
  CHECKS=$((CHECKS + 1))
  if [ "$got" -eq "$want" ] 2>/dev/null; then
    printf 'ok - %s\n' "$desc"
  else
    FAILS=$((FAILS + 1))
    printf 'FAIL - %s (got <%s> want <%s>)\n' "$desc" "$got" "$want"
  fi
}

# Every `progress n total "label"` call, normalized to `n total label`.
parse_calls() {
  grep -oE 'progress [0-9]+ [0-9]+ "[^"]+"' "$1" 2>/dev/null \
    | sed -E 's/^progress ([0-9]+) ([0-9]+) "([^"]+)"$/\1 \2 \3/' || true
}

# ---------------------------------------------------------------- helper sink
cmd_ok "helper file exists" test -f "$HELPER"

set +e
hout=$( . "$HELPER"; progress 2 5 "teste" 2>/dev/null )
herr=$( . "$HELPER"; progress 2 5 "teste" 2>&1 >/dev/null )
set -e
val_eq "helper stdout is empty" "$hout" ""
val_eq "helper stderr is exact" "$herr" "PROGRESS 2/5 teste"

# --------------------------------------------------------------- four stages
names=(pipeline-source-github.sh pipeline-cargo-gates.sh pipeline-build.sh pipeline-restart-hub.sh)
wants=(5 5 4 4)
finals=(
  $'    status: "found", pipeline: $pipeline, run_id: $run_id}\''
  $'printf \'%s\\n\' "$ARTIFACT"'
  $'jq -nc --arg ref "$ref" --arg digest "$digest" --arg local_image_id "$image_id" --arg version "$VERSION" --arg commit "$COMMIT" --arg source_ref "$source_ref" --arg pipeline "$PIPELINE" --arg run_id "$RUN_ID" \'{kind:"image", ref:$ref, digest:$digest, local_image_id:$local_image_id, version:$version, commit:$commit, source_ref:$source_ref, channel:"", tags:[], remote_digest:"", published:false, status:"found", pipeline:$pipeline, run_id:$run_id}\''
  $'exit 1'
)

for i in "${!names[@]}"; do
  label="${names[$i]}"
  s="$SCRIPTS/$label"
  want="${wants[$i]}"

  raw=$(grep -oE 'progress [0-9]+ [0-9]+ "[^"]+"' "$s" 2>/dev/null || true)
  count=$(printf '%s' "$raw" | grep -c . || true)
  parsed=$(parse_calls "$s")

  cmd_ok "$label: sources the helper" grep -qF '. "$SCRIPT_DIR/pipeline-progress.sh"' "$s"
  cmd_ok "$label: resolves SCRIPT_DIR" grep -qF 'SCRIPT_DIR=' "$s"
  cmd_ok "$label: no local echo/printf PROGRESS" \
    bash -c '! grep -qE "(echo|printf)[[:space:]]+[^|]*PROGRESS" "$1"' _ "$s"
  num_eq "$label: marker count" "$count" "$want"

  seq_ok=1
  total_ok=1
  label_ok=1
  n=1
  total=""
  while IFS=' ' read -r cn ct clabel; do
    [ -n "$cn" ] || continue
    [ "$cn" -eq "$n" ] || seq_ok=0
    [ -n "$clabel" ] || label_ok=0
    if [ "$n" -eq 1 ]; then
      total="$ct"
    else
      [ "$ct" = "$total" ] || total_ok=0
    fi
    n=$((n + 1))
  done <<< "$parsed"

  num_eq "$label: n monotonic 1..total" "$seq_ok" 1
  num_eq "$label: total constant" "$total_ok" 1
  num_eq "$label: total equals expected" "${total:-0}" "$want"
  num_eq "$label: labels non-empty" "$label_ok" 1

  # Markers must live on their own plain-shell lines: no command substitution
  # before them and no redirection that discards their output.
  bad_ctx=0
  while IFS= read -r line; do
    case "$line" in
      *progress\ [0-9]*)
        prefix=${line%%progress*}
        case "$prefix" in *[![:space:]]*) bad_ctx=1 ;; esac
        case "$line" in *'/dev/null'*) bad_ctx=1 ;; esac
        ;;
    esac
  done < "$s"
  num_eq "$label: markers in plain shell context" "$bad_ctx" 0

  last=$(tail -n 1 "$s")
  val_eq "$label: final jq/printf/exit line unchanged" "$last" "${finals[$i]}"
done

# -------------------------------------------- build.sh image fast path purity
build="$SCRIPTS/pipeline-build.sh"
fast_jq=$(grep -nF 'jq -nc --arg ref "$ref" --arg digest "$digest"' "$build" | head -n 1 | cut -d: -f1 || true)
fast_exit=$(awk -v start="${fast_jq:-0}" 'NR > start && /^[[:space:]]*exit 0[[:space:]]*$/ { print NR; exit }' "$build")
in_fast=0
while IFS=: read -r ln content; do
  [ -n "$ln" ] || continue
  if [ "$ln" -gt "${fast_jq:-0}" ] && [ "$ln" -lt "${fast_exit:-0}" ]; then
    case "$content" in
      progress\ [0-9]*) in_fast=1 ;;
      *progress\ [0-9]*) in_fast=1 ;;
    esac
  fi
done < <(grep -nE 'progress [0-9]+ [0-9]+' "$build" || true)
num_eq "pipeline-build.sh: no marker in image fast path" "$in_fast" 0

# ------------------------------- cargo-gates: markers on real container phases
cg="$SCRIPTS/pipeline-cargo-gates.sh"

num_lt() {
  local desc="$1" low="$2" high="$3"
  CHECKS=$((CHECKS + 1))
  if [ -n "$low" ] && [ -n "$high" ] && [ "$low" -lt "$high" ] 2>/dev/null; then
    printf 'ok - %s\n' "$desc"
  else
    FAILS=$((FAILS + 1))
    printf 'FAIL - %s (lines <%s> and <%s>)\n' "$desc" "$low" "$high"
  fi
}

cmd_ok "cargo-gates: copies helper into the volume" \
  grep -qF 'cat > /work/pipeline-progress.sh' "$cg"
cmd_ok "cargo-gates: helper copy reads from stdin" \
  grep -qF '< "$SCRIPT_DIR/pipeline-progress.sh"' "$cg"
cmd_ok "cargo-gates: test_script sources the copied helper" \
  grep -qF '. /work/pipeline-progress.sh' "$cg"

container_markers=$(awk '/^test_script=/{b=1} /^if ! /{b=0} b && /progress [0-9]/{n++} END{print n+0}' "$cg")
num_eq "cargo-gates: three markers inside the container phase" "$container_markers" 3

# Runtime proof: a fake docker executes the container script with stubbed
# apt-get/cargo, so the emitted markers interleave with the real phase steps.
focused_cargo_order() {
  local state
  state=$(mktemp -d "${TMPDIR:-/tmp}/ehpm-cargo-order.XXXXXX")
  mkdir -p "$state/bin" "$state/volume/src"

  cat > "$state/bin/apt-get" <<'STUB'
#!/bin/bash
case " $* " in
  *install*) printf 'STEP:apt\n' >> "$EHPM_FAKE_STATE/order.log" ;;
esac
exit 0
STUB
  cat > "$state/bin/cargo" <<'STUB'
#!/bin/bash
case " $* " in
  *"--no-run"*) printf 'STEP:compile\n' >> "$EHPM_FAKE_STATE/order.log" ;;
  *) printf 'STEP:suite\n' >> "$EHPM_FAKE_STATE/order.log" ;;
esac
exit 0
STUB
  chmod +x "$state/bin/apt-get" "$state/bin/cargo"

  cat > "$state/bin/docker" <<'STUB'
#!/bin/bash
state="${EHPM_FAKE_STATE:?}"
joined=" $* "
case "$joined" in
  *"cat > /work/pipeline-progress.sh"*)
    cat > "$state/volume/pipeline-progress.sh"
    printf 'helper-copy\n' >> "$state/calls.log"
    ;;
  *" git clone "*)
    printf 'clone\n' >> "$state/calls.log"
    ;;
  *"cargo test"*)
    printf 'cargo\n' >> "$state/calls.log"
    script=""
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "-c" ]; then shift; script="${1:-}"; break; fi
      shift
    done
    rewritten=$(printf '%s' "$script" | sed "s#/work/#$state/volume/#g")
    : > "$state/order.log"
    (
      cd "$state/volume/src"
      PATH="$state/bin:$PATH" \
      PIPELINE_GATES_SKIP_TARGETS="nrv_chat_e2e nrv_chat_wait" \
      PIPELINE_GATES_SKIP_TESTS="host_a host_b" \
      sh -c "$rewritten" _
    ) >> "$state/order.log" 2>&1
    ;;
  *"rm -rf /work/src/target"*)
    printf 'cleanup\n' >> "$state/calls.log"
    ;;
  *)
    printf 'unexpected docker call: %s\n' "$*" >&2
    exit 1
    ;;
esac
exit 0
STUB
  chmod +x "$state/bin/docker"

  artifact=$(jq -nc '{kind:"source", ref:"https://example.invalid/r.git", commit:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", run_id:"evt-x", pipeline:"event-hub"}')
  set +e
  (
    export EHPM_FAKE_STATE="$state"
    EVENT_HUB_ARTIFACT="$artifact" \
    PIPELINE_DOCKER="$state/bin/docker" \
    PIPELINE_GATES_VOLUME="$state/volume" \
    PIPELINE_GATES_GIT_IMAGE="fake-git" \
    PIPELINE_CARGO_IMAGE="fake-rust" \
    bash "$cg"
  ) > "$state/out" 2> "$state/err"
  local rc=$?
  set -e

  num_eq "focused: cargo-gates exits 0" "$rc" 0
  if [ -f "$state/volume/pipeline-progress.sh" ]; then copied=1; else copied=0; fi
  num_eq "focused: helper present inside the volume" "$copied" 1

  local combined
  combined=$(cat "$state/err" "$state/order.log" 2>/dev/null | grep -E '^(PROGRESS |STEP:)' || true)
  local want
  want=$(printf '%s\n' \
    'PROGRESS 1/5 validando artefato' \
    'PROGRESS 2/5 clonando fonte' \
    'STEP:apt' \
    'PROGRESS 3/5 instalando dependências' \
    'STEP:compile' \
    'PROGRESS 4/5 compilando testes' \
    'STEP:suite' \
    'PROGRESS 5/5 executando testes')
  val_eq "focused: marker order tracks apt/compile/suite" "$combined" "$want"

  local l3 lc l4 ls l5
  l3=$(printf '%s\n' "$combined" | grep -n -m1 'PROGRESS 3/5' | cut -d: -f1 || true)
  lc=$(printf '%s\n' "$combined" | grep -n -m1 'STEP:compile' | cut -d: -f1 || true)
  l4=$(printf '%s\n' "$combined" | grep -n -m1 'PROGRESS 4/5' | cut -d: -f1 || true)
  ls=$(printf '%s\n' "$combined" | grep -n -m1 'STEP:suite' | cut -d: -f1 || true)
  l5=$(printf '%s\n' "$combined" | grep -n -m1 'PROGRESS 5/5' | cut -d: -f1 || true)
  num_lt "focused: 3/5 before compile" "$l3" "$lc"
  num_lt "focused: 4/5 after compile" "$lc" "$l4"
  num_lt "focused: 4/5 before suite" "$l4" "$ls"
  num_lt "focused: 5/5 after suite" "$ls" "$l5"

  rm -rf "$state"
}
focused_cargo_order

# --------------------------------------- failure mode: helper missing is loud
num_ne() {
  local desc="$1" got="$2" bad="$3"
  CHECKS=$((CHECKS + 1))
  if [ "$got" -ne "$bad" ] 2>/dev/null; then
    printf 'ok - %s\n' "$desc"
  else
    FAILS=$((FAILS + 1))
    printf 'FAIL - %s (got <%s>)\n' "$desc" "$got"
  fi
}

if [ -f "$HELPER" ]; then
  backup="$HELPER.test-backup.$$"
  restore_helper() { if [ -f "$backup" ]; then mv -f "$backup" "$HELPER"; fi; }
  trap restore_helper EXIT

  stub_dir=$(mktemp -d "${TMPDIR:-/tmp}/ehpm-stubs.XXXXXX")
  for t in git jq docker curl; do
    printf '#!/bin/bash\nexit 1\n' > "$stub_dir/$t"
    chmod +x "$stub_dir/$t"
  done

  mv "$HELPER" "$backup"
  set +e
  fout=$(PATH="$stub_dir:$PATH" bash -c '. "$1"' _ "$SCRIPTS/pipeline-source-github.sh" 2>&1)
  frc=$?
  set -e
  restore_helper
  trap - EXIT
  rm -rf "$stub_dir"

  num_ne "helper missing exits non-zero" "$frc" 0
  cmd_ok "helper missing names the helper" \
    bash -c 'case "$1" in *pipeline-progress.sh*) exit 0 ;; *) exit 1 ;; esac' _ "$fout"
else
  fail "helper missing failure-mode (helper absent on RED)"
fi

printf 'CHECKS=%s FAILS=%s\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ]
