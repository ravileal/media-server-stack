#!/bin/bash
# ============================================================
# pipeline-prune-images.test.sh — contract of scripts/pipeline-prune-images.sh
#
# Real script + fake GitHub packages API (tests/fake-ghcr/server.py) on
# loopback. Covers green-evidence requirement (smoke; smoke+promote for stable),
# removal of old release/prerelease versions while keeping the current version
# and non-release versions, explicit rollback retention, reference-in-use
# blocking (env/file/cmd/tag/digest; tag only bare or $REPO:$tag, never the same
# tag on a foreign repository) before any DELETE, prerelease flow,
# GHCR_TOKEN-only auth, API/delete failures named with EMPTY stdout, and token
# hygiene (curl --config - stdin, absent from argv/logs).
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../scripts/pipeline-prune-images.sh"
SERVER="$HERE/fake-ghcr/server.py"
REAL_CURL=$(command -v curl)

REPO="ghcr.io/ravileal/nervature"
TOKEN="s3cr3t-ghcr-delete-token"
COMMIT=$(printf 'a%.0s' {1..40})
LOCAL_ID="sha256:$(printf 'c%.0s' {1..64})"
DIGEST="sha256:$(printf '1%.0s' {1..64})"
OTHER="sha256:$(printf '2%.0s' {1..64})"

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS+1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS+1)); FAILS=$((FAILS+1)); printf 'FAIL - %s\n' "$1"; }

[ -x "$SCRIPT" ] || { printf 'FAIL - %s missing or not executable\n' "$SCRIPT"; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/pipeline-prune-test.XXXXXX")
export FAKE_STATE="$STATE"
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$STATE"
}
trap cleanup EXIT

PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
API="http://127.0.0.1:$PORT"

default_versions() {
  jq -nc --arg digest "$DIGEST" '[
    {id:103, updated_at:"2026-12-18T10:00:00Z",
     metadata:{container:{tags:["v1.3.0","latest"], digest:$digest}}},
    {id:102, updated_at:"2026-12-10T10:00:00Z",
     metadata:{container:{tags:["v1.2.0"]}}},
    {id:101, updated_at:"2026-12-01T10:00:00Z",
     metadata:{container:{tags:["v1.1.0"]}}},
    {id:100, updated_at:"2026-11-20T10:00:00Z",
     metadata:{container:{tags:["v1.0.0-beta.1"]}}},
    {id:99, updated_at:"2026-11-15T10:00:00Z",
     metadata:{container:{tags:["beta"]}}}
  ]'
}
write_config() { # versions_json [fail_list] [fail_delete_ids_json]
  jq -nc --arg token "$TOKEN" --argjson versions "$1" \
    --argjson fail_list "${2:-0}" --argjson fail_delete_ids "${3:-[]}" \
    '{token:$token, versions:$versions, fail_list:$fail_list,
      fail_delete_ids:$fail_delete_ids}' >"$STATE/config.json"
}
write_config "$(default_versions)"
: >"$STATE/requests.jsonl"
python3 "$SERVER" "$PORT" "$STATE" >"$STATE/server.out" 2>"$STATE/server.err" &
SERVER_PID=$!
up=0
for _ in $(seq 1 100); do
  code=$("$REAL_CURL" -s -o /dev/null -w '%{http_code}' "$API/users/ravileal/packages/container/nervature/versions" || true)
  if [ "$code" = "401" ]; then up=1; break; fi
  sleep 0.05
done
[ "$up" = "1" ] || { printf 'FAIL - fake GHCR API did not answer\n'; cat "$STATE/server.err" >&2 || true; exit 1; }

cat >"$STATE/curl" <<EOF
#!/bin/bash
{
  printf 'argv'
  printf ' %s' "\$@"
  printf '\n'
} >>"$STATE/curl-argv.log"
exec "$REAL_CURL" "\$@"
EOF
chmod +x "$STATE/curl"

make_pub() { # version digest channel tag
  jq -nc --arg repo "$REPO" --arg version "$1" --arg digest "$2" \
    --arg channel "$3" --arg tag "$4" --arg commit "$COMMIT" --arg local "$LOCAL_ID" '
    {kind:"image", stage:"publish", ref:($repo+"@"+$digest),
     local_image_id:$local, remote_digest:$digest, digest:$digest,
     version:$version, commit:$commit, channel:$channel,
     tags:{($tag):$digest}, published:true, status:"found",
     pipeline:"release", run_id:"evt-prune-1"}'
}
make_smoke() { # passed digest version commit channel
  jq -nc --argjson passed "$1" --arg digest "$2" --arg version "$3" \
    --arg commit "$4" --arg channel "$5" '
    {kind:"smoke", stage:"smoke", passed:$passed, digest:$digest,
     version:$version, commit:$commit, channel:$channel,
     checks:[], failures:[], pipeline:"release", run_id:"evt-prune-1"}'
}
make_promote() { # passed digest version commit channel result
  jq -nc --argjson passed "$1" --arg digest "$2" --arg version "$3" \
    --arg commit "$4" --arg channel "$5" --arg result "$6" '
    {kind:"promote", stage:"promote", passed:$passed, result:$result,
     digest:$digest, remote_digest:$digest, version:$version,
     commit:$commit, channel:$channel, tag:"latest",
     pipeline:"release", run_id:"evt-prune-1"}'
}
PUB=$(make_pub "1.3.0" "$DIGEST" stable "v1.3.0")
SMOKE=$(make_smoke true "$DIGEST" "1.3.0" "$COMMIT" stable)
PROMOTE=$(make_promote true "$DIGEST" "1.3.0" "$COMMIT" stable promoted)

OUT="$STATE/out"; ERR="$STATE/err"; ALL="$STATE/all-output.log"; RC=0
run_prune() { # VAR=value... | fail-list fail-delete=<id>...
  : >"$OUT"; : >"$ERR"; : >"$STATE/curl-argv.log"
  rm -f "$STATE/fail-list" "$STATE/fail-delete"
  set +e
  (
    unset EVENT_HUB_ARTIFACT PIPELINE_SMOKE_ARTIFACT PIPELINE_PROMOTE_ARTIFACT \
      PIPELINE_PUBLISH_ARTIFACT PIPELINE_IMAGE_ARTIFACT PIPELINE_IMAGE_REPO \
      GHCR_TOKEN PIPELINE_PUBLISH_TOKEN PIPELINE_CURL PIPELINE_GHCR_API_URL \
      PIPELINE_PRUNE_KEEP_ROLLBACK PIPELINE_PRUNE_REFERENCES \
      PIPELINE_PRUNE_REFERENCE_FILES PIPELINE_PRUNE_REFERENCE_CMD \
      PIPELINE_NAME EVENT_HUB_EVENT_ID
    export PIPELINE_CURL="$STATE/curl"
    export PIPELINE_GHCR_API_URL="$API"
    export PIPELINE_NAME="release-test"
    export EVENT_HUB_EVENT_ID="evt-prune-1"
    for a in "$@"; do
      case "$a" in
        fail-list|fail-delete=*) continue ;;
      esac
      export "$a"
    done
    bash "$SCRIPT"
  ) >"$OUT" 2>"$ERR"
  RC=$?
  set -e
  cat "$OUT" "$ERR" >>"$ALL"
}
expect_rc() { [ "$RC" = "$2" ] && ok "$1: exit $2" || fail "$1: exit $RC (wanted $2): $(cat "$ERR")"; }
expect_empty_stdout() { [ -s "$OUT" ] && fail "$1: stdout not empty: $(cat "$OUT")" || ok "$1: stdout empty"; }
expect_stderr_names() { grep -Eqi -- "$2" "$ERR" && ok "$1: stderr names $2" || fail "$1: stderr missing '$2': $(cat "$ERR")"; }
estic() {
  local desc="$1" filter="$2"; shift 2
  jq -e "$@" "$filter" "$OUT" >/dev/null 2>&1 && ok "$desc" || fail "$desc (stdout: $(cat "$OUT"))"
}
delete_paths() { jq -r 'select(.method=="DELETE") | .path' "$STATE/requests.jsonl" 2>/dev/null || true; }
assert_no_deletes() { # desc
  if jq -e 'select(.method=="DELETE")' "$STATE/requests.jsonl" >/dev/null 2>&1; then
    fail "$1: DELETE issued: $(delete_paths | tr '\n' ' ')"
  else
    ok "$1: zero DELETE requests"
  fi
}

CURRENT_REF="$REPO:v1.3.0"
BASE_ENV=(EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE" PIPELINE_PROMOTE_ARTIFACT="$PROMOTE"
  PIPELINE_IMAGE_REPO="$REPO" GHCR_TOKEN="$TOKEN" PIPELINE_PRUNE_REFERENCES="$CURRENT_REF")

# ---------- 1. prune success: removes old releases/prerelease, keeps current + non-release ----------
: >"$STATE/requests.jsonl"; : >"$ALL"
run_prune "${BASE_ENV[@]}"
expect_rc "prune-ok" 0
if [ "$(wc -l <"$OUT")" = "1" ]; then ok "prune-ok: one stdout line"; else fail "prune-ok: stdout lines $(wc -l <"$OUT")"; fi
estic "prune-ok: structured result, removed old versions, kept current and non-release" \
  '.kind=="prune" and .stage=="prune" and .passed==true and .result=="pruned"
   and .channel=="stable" and .version=="1.3.0" and .commit==$commit and .digest==$digest
   and .package.registry=="ghcr.io" and .package.owner=="ravileal" and .package.name=="nervature"
   and .current_id=="103" and .keep_rollback==false and .removed_count==3
   and ([.removed[].id] | sort) == [100,101,102]
   and ([.removed_tags[]] | sort) == ["v1.0.0-beta.1","v1.1.0","v1.2.0"]
   and ([.kept[].id] | sort) == [99,103]' \
  --arg commit "$COMMIT" --arg digest "$DIGEST"
if [ "$(delete_paths | sort | tr '\n' ' ')" = "/users/ravileal/packages/container/nervature/versions/100 /users/ravileal/packages/container/nervature/versions/101 /users/ravileal/packages/container/nervature/versions/102 " ]; then
  ok "prune-ok: DELETE only old release/prerelease versions"
else
  fail "prune-ok: DELETE paths unexpected: $(delete_paths | tr '\n' ' ')"
fi
if jq -e 'select(.method=="GET" and .status==200 and (.authorization | startswith("Bearer ")))' "$STATE/requests.jsonl" >/dev/null 2>&1; then
  ok "prune-ok: versions listed with Bearer auth"
else
  fail "prune-ok: no authenticated GET"
fi

# ---------- 2. explicit rollback retention ----------
: >"$STATE/requests.jsonl"
run_prune "${BASE_ENV[@]}" PIPELINE_PRUNE_KEEP_ROLLBACK=1
expect_rc "keep-rollback" 0
estic "keep-rollback: newest old release kept, older ones removed" \
  '.keep_rollback==true and .removed_count==2
   and ([.removed[].id] | sort) == [100,101]
   and ([.kept[].id] | sort) == [99,102,103]' 
if delete_paths | grep -Fq "/versions/102"; then fail "keep-rollback: deleted rollback version 102"; else ok "keep-rollback: rollback version 102 not deleted"; fi

# ---------- 3. reference in use blocks before any DELETE ----------
for ref_spec in \
  "tag-env|PIPELINE_PRUNE_REFERENCES=ghcr.io/ravileal/nervature:v1.2.0|v1.2.0" \
  "tag-file|PIPELINE_PRUNE_REFERENCE_FILES=$STATE/refs.txt|v1.1.0" \
  "tag-cmd|PIPELINE_PRUNE_REFERENCE_CMD=printf v1.0.0-beta.1|v1.0.0-beta.1"; do
  IFS='|' read -r cname assignment needle <<<"$ref_spec"
  : >"$STATE/requests.jsonl"
  printf 'PLAYER_VERSION=ghcr.io/ravileal/nervature:v1.1.0\n' >"$STATE/refs.txt"
  run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE" \
    PIPELINE_PROMOTE_ARTIFACT="$PROMOTE" PIPELINE_IMAGE_REPO="$REPO" \
    GHCR_TOKEN="$TOKEN" "$assignment"
  expect_rc "ref-$cname" 1
  expect_empty_stdout "ref-$cname"
  expect_stderr_names "ref-$cname" "reference in use"
  if grep -Fq -- "$needle" "$ERR"; then ok "ref-$cname: names $needle"; else fail "ref-$cname: missing $needle in stderr"; fi
  assert_no_deletes "ref-$cname"
done

# own package repo with another tag still blocks (explicit negative)
: >"$STATE/requests.jsonl"
run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE" \
  PIPELINE_PROMOTE_ARTIFACT="$PROMOTE" PIPELINE_IMAGE_REPO="$REPO" \
  GHCR_TOKEN="$TOKEN" PIPELINE_PRUNE_REFERENCES="$REPO:v1.1.0"
expect_rc "ref-own-repo-tag" 1
expect_empty_stdout "ref-own-repo-tag"
expect_stderr_names "ref-own-repo-tag" "reference in use"
assert_no_deletes "ref-own-repo-tag"

# foreign repos carrying the same tag do not block prune
: >"$STATE/requests.jsonl"
run_prune "${BASE_ENV[@]}" \
  PIPELINE_PRUNE_REFERENCES="liveplay:v1.2.0 ghcr.io/other/service:v1.2.0"
expect_rc "ref-foreign-repo" 0
estic "ref-foreign-repo: passed pruned, removes old releases" \
  '.passed==true and .result=="pruned" and ([.removed[].id] | sort) == [100,101,102]'
if grep -Fq "reference in use" "$ERR"; then
  fail "ref-foreign-repo: stderr emitted reference in use"
else
  ok "ref-foreign-repo: no reference in use"
fi
if [ "$(delete_paths | sort | tr '\n' ' ')" = "/users/ravileal/packages/container/nervature/versions/100 /users/ravileal/packages/container/nervature/versions/101 /users/ravileal/packages/container/nervature/versions/102 " ]; then
  ok "ref-foreign-repo: DELETE only old release/prerelease versions"
else
  fail "ref-foreign-repo: DELETE paths unexpected: $(delete_paths | tr '\n' ' ')"
fi

# digest reference blocks too
write_config "$(jq -nc --arg digest "$DIGEST" --arg other "$OTHER" '[
  {id:103, updated_at:"2026-12-18T10:00:00Z", metadata:{container:{tags:["v1.3.0","latest"], digest:$digest}}},
  {id:97, updated_at:"2026-11-01T10:00:00Z", metadata:{container:{tags:["v0.9.0"], digest:$other}}}
]')"
: >"$STATE/requests.jsonl"
run_prune "${BASE_ENV[@]}" PIPELINE_PRUNE_REFERENCES="ghcr.io/ravileal/nervature@$OTHER"
expect_rc "ref-digest" 1; expect_empty_stdout "ref-digest"
expect_stderr_names "ref-digest" "reference in use"
assert_no_deletes "ref-digest"
write_config "$(default_versions)"

# ---------- 4. green evidence required (red/missing never runs) ----------
run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_PROMOTE_ARTIFACT="$PROMOTE" \
  PIPELINE_IMAGE_REPO="$REPO" GHCR_TOKEN="$TOKEN" PIPELINE_PRUNE_REFERENCES="$CURRENT_REF"
expect_rc "missing-smoke" 64; expect_empty_stdout "missing-smoke"; expect_stderr_names "missing-smoke" "missing green smoke"
assert_no_deletes "missing-smoke"

RED_SMOKE=$(make_smoke false "$DIGEST" "1.3.0" "$COMMIT" stable)
run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$RED_SMOKE" \
  PIPELINE_PROMOTE_ARTIFACT="$PROMOTE" PIPELINE_IMAGE_REPO="$REPO" \
  GHCR_TOKEN="$TOKEN" PIPELINE_PRUNE_REFERENCES="$CURRENT_REF"
expect_rc "red-smoke" 1; expect_empty_stdout "red-smoke"; expect_stderr_names "red-smoke" "smoke did not pass"
assert_no_deletes "red-smoke"

WRONG_SMOKE=$(make_smoke true "$OTHER" "1.3.0" "$COMMIT" stable)
run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$WRONG_SMOKE" \
  PIPELINE_PROMOTE_ARTIFACT="$PROMOTE" PIPELINE_IMAGE_REPO="$REPO" \
  GHCR_TOKEN="$TOKEN" PIPELINE_PRUNE_REFERENCES="$CURRENT_REF"
expect_rc "wrong-smoke" 1; expect_empty_stdout "wrong-smoke"; expect_stderr_names "wrong-smoke" "smoke digest/version/commit"
assert_no_deletes "wrong-smoke"

run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE" \
  PIPELINE_IMAGE_REPO="$REPO" GHCR_TOKEN="$TOKEN" PIPELINE_PRUNE_REFERENCES="$CURRENT_REF"
expect_rc "missing-promote" 64; expect_empty_stdout "missing-promote"; expect_stderr_names "missing-promote" "missing green promote"
assert_no_deletes "missing-promote"

RED_PROMOTE=$(make_promote false "$DIGEST" "1.3.0" "$COMMIT" stable promoted)
run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE" \
  PIPELINE_PROMOTE_ARTIFACT="$RED_PROMOTE" PIPELINE_IMAGE_REPO="$REPO" \
  GHCR_TOKEN="$TOKEN" PIPELINE_PRUNE_REFERENCES="$CURRENT_REF"
expect_rc "red-promote" 1; expect_empty_stdout "red-promote"; expect_stderr_names "red-promote" "promote did not pass"
assert_no_deletes "red-promote"

WRONG_PROMOTE=$(make_promote true "$OTHER" "1.3.0" "$COMMIT" stable promoted)
run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE" \
  PIPELINE_PROMOTE_ARTIFACT="$WRONG_PROMOTE" PIPELINE_IMAGE_REPO="$REPO" \
  GHCR_TOKEN="$TOKEN" PIPELINE_PRUNE_REFERENCES="$CURRENT_REF"
expect_rc "wrong-promote" 1; expect_empty_stdout "wrong-promote"; expect_stderr_names "wrong-promote" "promote evidence does not match"
assert_no_deletes "wrong-promote"

# ---------- 5. token / reference source / repo contract ----------
run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE" \
  PIPELINE_PROMOTE_ARTIFACT="$PROMOTE" PIPELINE_IMAGE_REPO="$REPO" \
  PIPELINE_PRUNE_REFERENCES="$CURRENT_REF"
expect_rc "missing-token" 64; expect_empty_stdout "missing-token"; expect_stderr_names "missing-token" "missing GHCR_TOKEN"
assert_no_deletes "missing-token"

run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE" \
  PIPELINE_PROMOTE_ARTIFACT="$PROMOTE" PIPELINE_IMAGE_REPO="$REPO" GHCR_TOKEN="$TOKEN"
expect_rc "missing-reference-source" 64; expect_empty_stdout "missing-reference-source"
expect_stderr_names "missing-reference-source" "no reference source configured"
assert_no_deletes "missing-reference-source"

run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE" \
  PIPELINE_PROMOTE_ARTIFACT="$PROMOTE" PIPELINE_IMAGE_REPO="$REPO" GHCR_TOKEN="$TOKEN" \
  PIPELINE_PRUNE_REFERENCES=""
expect_rc "empty-reference-source" 64; expect_empty_stdout "empty-reference-source"
expect_stderr_names "empty-reference-source" "no reference source configured"
assert_no_deletes "empty-reference-source"

run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE" \
  PIPELINE_PROMOTE_ARTIFACT="$PROMOTE" PIPELINE_IMAGE_REPO="$REPO" GHCR_TOKEN="$TOKEN" \
  PIPELINE_PRUNE_REFERENCES="$CURRENT_REF" PIPELINE_PRUNE_KEEP_ROLLBACK="yes"
expect_rc "bad-keep-rollback" 64; expect_empty_stdout "bad-keep-rollback"

run_prune EVENT_HUB_ARTIFACT="$PUB" PIPELINE_SMOKE_ARTIFACT="$SMOKE" \
  PIPELINE_PROMOTE_ARTIFACT="$PROMOTE" PIPELINE_IMAGE_REPO="docker.io/ravileal/nervature" \
  GHCR_TOKEN="$TOKEN" PIPELINE_PRUNE_REFERENCES="$CURRENT_REF"
expect_rc "non-ghcr" 64; expect_empty_stdout "non-ghcr"; expect_stderr_names "non-ghcr" "GHCR packages only"

# ---------- 6. prerelease after green smoke (no promote) ----------
write_config "$(jq -nc --arg digest "$DIGEST" '[
  {id:203, updated_at:"2026-12-18T12:00:00Z", metadata:{container:{tags:["v1.4.0-beta.1"], digest:$digest}}},
  {id:102, updated_at:"2026-12-10T10:00:00Z", metadata:{container:{tags:["v1.2.0"]}}},
  {id:101, updated_at:"2026-12-01T10:00:00Z", metadata:{container:{tags:["v1.1.0"]}}}
]')"
PRE_PUB=$(make_pub "1.4.0-beta.1" "$DIGEST" prerelease "v1.4.0-beta.1")
PRE_SMOKE=$(make_smoke true "$DIGEST" "1.4.0-beta.1" "$COMMIT" prerelease)
: >"$STATE/requests.jsonl"
run_prune EVENT_HUB_ARTIFACT="$PRE_PUB" PIPELINE_SMOKE_ARTIFACT="$PRE_SMOKE" \
  PIPELINE_IMAGE_REPO="$REPO" GHCR_TOKEN="$TOKEN" PIPELINE_PRUNE_REFERENCES="$CURRENT_REF"
expect_rc "prerelease-prune" 0
estic "prerelease-prune: keeps current prerelease, removes older releases" \
  '.passed==true and .channel=="prerelease" and .version=="1.4.0-beta.1"
   and .current_id=="203" and ([.removed[].id] | sort) == [101,102]' 

# ---------- 7. safety negatives: old latest, missing current, list/delete failure ----------
write_config "$(jq -nc --arg digest "$DIGEST" '[
  {id:103, updated_at:"2026-12-18T10:00:00Z", metadata:{container:{tags:["v1.3.0","latest"], digest:$digest}}},
  {id:102, updated_at:"2026-12-10T10:00:00Z", metadata:{container:{tags:["v1.2.0","latest"]}}}
]')"
: >"$STATE/requests.jsonl"
run_prune "${BASE_ENV[@]}"
expect_rc "old-latest" 1; expect_empty_stdout "old-latest"; expect_stderr_names "old-latest" "still carries latest"; assert_no_deletes "old-latest"

write_config "$(jq -nc '[
  {id:102, updated_at:"2026-12-10T10:00:00Z", metadata:{container:{tags:["v1.2.0"]}}}
]')"
: >"$STATE/requests.jsonl"
run_prune "${BASE_ENV[@]}"
expect_rc "current-missing" 1; expect_empty_stdout "current-missing"; expect_stderr_names "current-missing" "cannot identify current version"
assert_no_deletes "current-missing"

write_config "$(default_versions)" 1
: >"$STATE/requests.jsonl"
run_prune "${BASE_ENV[@]}"
expect_rc "list-fail" 1; expect_empty_stdout "list-fail"; expect_stderr_names "list-fail" "versions request failed"
assert_no_deletes "list-fail"

write_config "$(default_versions)" 0 "[101]"
: >"$STATE/requests.jsonl"
run_prune "${BASE_ENV[@]}"
expect_rc "delete-fail" 1; expect_empty_stdout "delete-fail"; expect_stderr_names "delete-fail" "DELETE failed for version 101"

# ---------- 8. token hygiene ----------
if [ -s "$STATE/curl-argv.log" ]; then ok "token-hygiene: curl wrapper recorded argv"; else fail "token-hygiene: curl wrapper never used"; fi
if grep -Fq -- "$TOKEN" "$STATE/curl-argv.log" "$ALL"; then
  fail "token-hygiene: token leaked into curl argv/stdout/stderr"
else
  ok "token-hygiene: token absent from curl argv and all stdout/stderr"
fi

printf '\n%d/%d checks passed\n' "$((CHECKS - FAILS))" "$CHECKS"
[ "$FAILS" -eq 0 ] || exit 1
