#!/bin/bash
# ============================================================
# pipeline-prune-images.sh — hub-executor command (prune/cleanup stage)
#
# Removes OLD release/prerelease image versions from GHCR ONLY after green
# evidence and ONLY when no in-use stack/node reference points at them:
#   - requires the published artifact plus GREEN smoke evidence (passed:true,
#     same digest/version/commit); channel=stable also requires GREEN promote
#     evidence;
#   - requires GHCR_TOKEN (delete:packages) from the environment; token goes to
#     the GitHub API only through curl --config - (stdin), never argv/URL/log;
#   - lists the package versions from the GitHub API, keeps the current
#     release version and any non-release/mutable versions; keeps one previous
#     release as rollback ONLY with PIPELINE_PRUNE_KEEP_ROLLBACK=1;
#   - requires at least one reference source (PIPELINE_PRUNE_REFERENCES,
#     PIPELINE_PRUNE_REFERENCE_FILES and/or PIPELINE_PRUNE_REFERENCE_CMD) and
#     refuses the whole prune (no DELETE) when any candidate tag/digest is in
#     use; a tag blocks only as the bare tag or the exact package ref
#     ($REPO:$tag), never as the same tag on another repository; a digest
#     blocks regardless of prefix; never runs red;
#   - emits the removed/kept lists and result; DELETE failures exit named with
#     EMPTY stdout.
#
# Inputs:
#   EVENT_HUB_ARTIFACT          published image artifact, or the smoke/promote
#                               artifact carrying `.image_artifact` (and promote
#                               `.smoke_artifact`) from the previous stage;
#                               PIPELINE_PUBLISH_ARTIFACT/SMOKE_ARTIFACT env
#                               carriers remain accepted
#   PIPELINE_SMOKE_ARTIFACT     smoke evidence JSON (kind=smoke, passed:true)
#   PIPELINE_PROMOTE_ARTIFACT   promote evidence JSON (required for stable)
#   PIPELINE_PUBLISH_ARTIFACT   published artifact when EVENT_HUB_ARTIFACT is
#                               smoke/promote evidence
#   PIPELINE_IMAGE_REPO         optional ghcr.io/owner/package (defaults from
#                               artifact.ref)
#   GHCR_TOKEN                  (required) token with delete:packages
#   PIPELINE_GHCR_API_URL       (default https://api.github.com) API base
#   PIPELINE_PRUNE_KEEP_ROLLBACK (0|1, default 0) keep immediate rollback
#   PIPELINE_PRUNE_REFERENCES / PIPELINE_PRUNE_REFERENCE_FILES (colon list) /
#   PIPELINE_PRUNE_REFERENCE_CMD    in-use reference sources (at least one)
#   PIPELINE_CURL (default curl), PIPELINE_NAME, EVENT_HUB_EVENT_ID/RUN_ID
#
# Output (stdout, exactly one object):
#   {"kind":"prune","stage":"prune","passed":true,"result":"pruned|noop",
#    "channel":...,"version":...,"commit":...,"digest":...,
#    "package":{"registry":"ghcr.io","owner":...,"name":...},
#    "removed":[{"id":...,"tags":[...]}],"kept":[...],
#    "removed_tags":[...],"removed_count":N, ...}
#
# Exit codes: 0 prune green; 64 invalid input/refused contract; 1 runtime
# failure (API/delete/reference-in-use).
# ============================================================
set -euo pipefail
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)
if [ ! -f "$SCRIPT_DIR/lib/image-publish.sh" ]; then
  echo "prune-images: missing helper $SCRIPT_DIR/lib/image-publish.sh" >&2
  exit 1
fi
. "$SCRIPT_DIR/lib/image-publish.sh"

log() { printf 'prune-images: %s\n' "$*" >&2; }

EVENT_ARTIFACT="${EVENT_HUB_ARTIFACT:-}"
RUN_ID="${EVENT_HUB_EVENT_ID:-${EVENT_HUB_RUN_ID:-}}"
PIPELINE="${PIPELINE_NAME:-release}"
CURL="${PIPELINE_CURL:-curl}"
API="${PIPELINE_GHCR_API_URL:-https://api.github.com}"
API="${API%/}"
TOKEN="${GHCR_TOKEN:-}"

ARTIFACT=""
SMOKE_JSON="${PIPELINE_SMOKE_ARTIFACT:-}"
PROMOTE_JSON="${PIPELINE_PROMOTE_ARTIFACT:-}"
if [ -n "$EVENT_ARTIFACT" ] && printf '%s' "$EVENT_ARTIFACT" | jq -e . >/dev/null 2>&1; then
  EVENT_KIND=$(printf '%s' "$EVENT_ARTIFACT" | jq -r '.kind // empty')
  case "$EVENT_KIND" in
    image)
      ARTIFACT="$EVENT_ARTIFACT"
      ;;
    smoke)
      SMOKE_JSON="$EVENT_ARTIFACT"
      ARTIFACT=$(printf '%s' "$EVENT_ARTIFACT" | jq -c '.image_artifact // empty' 2>/dev/null || true)
      ARTIFACT="${ARTIFACT:-${PIPELINE_PUBLISH_ARTIFACT:-${PIPELINE_IMAGE_ARTIFACT:-}}}"
      ;;
    promote)
      PROMOTE_JSON="$EVENT_ARTIFACT"
      _carried_smoke=$(printf '%s' "$EVENT_ARTIFACT" | jq -c '.smoke_artifact // empty' 2>/dev/null || true)
      if [ -z "$SMOKE_JSON" ]; then
        SMOKE_JSON="$_carried_smoke"
      fi
      ARTIFACT=$(printf '%s' "$EVENT_ARTIFACT" | jq -c '.image_artifact // empty' 2>/dev/null || true)
      ARTIFACT="${ARTIFACT:-${PIPELINE_PUBLISH_ARTIFACT:-${PIPELINE_IMAGE_ARTIFACT:-}}}"
      ;;
  esac
fi
if [ -z "$ARTIFACT" ]; then
  ARTIFACT="${PIPELINE_PUBLISH_ARTIFACT:-${PIPELINE_IMAGE_ARTIFACT:-}}"
fi
if [ -z "$SMOKE_JSON" ] && [ -n "$PROMOTE_JSON" ] && printf '%s' "$PROMOTE_JSON" | jq -e . >/dev/null 2>&1; then
  SMOKE_JSON=$(printf '%s' "$PROMOTE_JSON" | jq -c '.smoke_artifact // empty' 2>/dev/null || true)
fi
if [ -z "$ARTIFACT" ] && [ -n "$PROMOTE_JSON" ] && printf '%s' "$PROMOTE_JSON" | jq -e . >/dev/null 2>&1; then
  ARTIFACT=$(printf '%s' "$PROMOTE_JSON" | jq -c '.image_artifact // empty' 2>/dev/null || true)
fi
if [ -z "$ARTIFACT" ]; then
  log "missing published image artifact"
  exit 64
fi
if ! printf '%s' "$ARTIFACT" | jq -e . >/dev/null 2>&1; then
  log "invalid published image artifact (not JSON)"
  exit 1
fi
if [ "$(printf '%s' "$ARTIFACT" | jq -r '.kind // empty')" != "image" ]; then
  log "unsupported artifact kind (want published image artifact)"
  exit 1
fi
if [ "$(printf '%s' "$ARTIFACT" | jq -r '.published // false')" != "true" ]; then
  log "prune requires a published image artifact (published:true)"
  exit 64
fi
DIGEST=$(printf '%s' "$ARTIFACT" | jq -r '.remote_digest // empty')
if ! ip_is_sha256 "$DIGEST"; then
  log "invalid or missing artifact remote_digest"
  exit 64
fi
VERSION=$(printf '%s' "$ARTIFACT" | jq -r '.version // empty')
COMMIT=$(printf '%s' "$ARTIFACT" | jq -r '.commit // empty')
CHANNEL=$(printf '%s' "$ARTIFACT" | jq -r '.channel // empty')
ARTIFACT_REF=$(printf '%s' "$ARTIFACT" | jq -r '.ref // empty')
if [ -z "$VERSION" ] || [ -z "$COMMIT" ]; then
  log "artifact missing version/commit pin"
  exit 64
fi
case "$CHANNEL" in
  stable|prerelease) ;;
  *)
    log "invalid artifact channel '${CHANNEL:-<empty>}' (want stable or prerelease)"
    exit 64
    ;;
esac

# Green evidence: smoke always; promote too for stable.
if [ -z "$SMOKE_JSON" ]; then
  log "missing green smoke evidence (PIPELINE_SMOKE_ARTIFACT); prune refused"
  exit 64
fi
if ! printf '%s' "$SMOKE_JSON" | jq -e . >/dev/null 2>&1; then
  log "invalid smoke evidence (not JSON)"
  exit 1
fi
if [ "$(printf '%s' "$SMOKE_JSON" | jq -r '.kind // empty')" != "smoke" ]; then
  log "smoke evidence is not kind=smoke"
  exit 64
fi
if [ "$(printf '%s' "$SMOKE_JSON" | jq -r '.passed // false')" != "true" ]; then
  log "prune blocked: smoke did not pass (red smoke evidence)"
  exit 1
fi
if [ "$(printf '%s' "$SMOKE_JSON" | jq -r '.digest // empty')" != "$DIGEST" ] ||
   [ "$(printf '%s' "$SMOKE_JSON" | jq -r '.version // empty')" != "$VERSION" ] ||
   [ "$(printf '%s' "$SMOKE_JSON" | jq -r '.commit // empty')" != "$COMMIT" ]; then
  log "prune blocked: smoke digest/version/commit does not match the published artifact"
  exit 1
fi
if [ "$CHANNEL" = "stable" ]; then
  if [ -z "$PROMOTE_JSON" ]; then
    log "missing green promote evidence (PIPELINE_PROMOTE_ARTIFACT); stable prune refused"
    exit 64
  fi
  if ! printf '%s' "$PROMOTE_JSON" | jq -e . >/dev/null 2>&1; then
    log "invalid promote evidence (not JSON)"
    exit 1
  fi
  if [ "$(printf '%s' "$PROMOTE_JSON" | jq -r '.kind // empty')" != "promote" ]; then
    log "promote evidence is not kind=promote"
    exit 64
  fi
  if [ "$(printf '%s' "$PROMOTE_JSON" | jq -r '.passed // false')" != "true" ]; then
    log "prune blocked: promote did not pass (red promote evidence)"
    exit 1
  fi
  if [ "$(printf '%s' "$PROMOTE_JSON" | jq -r '.channel // empty')" != "stable" ] ||
     [ "$(printf '%s' "$PROMOTE_JSON" | jq -r '.result // empty')" != "promoted" ] ||
     [ "$(printf '%s' "$PROMOTE_JSON" | jq -r '.digest // empty')" != "$DIGEST" ] ||
     [ "$(printf '%s' "$PROMOTE_JSON" | jq -r '.version // empty')" != "$VERSION" ] ||
     [ "$(printf '%s' "$PROMOTE_JSON" | jq -r '.commit // empty')" != "$COMMIT" ]; then
    log "prune blocked: promote evidence does not match the published artifact"
    exit 1
  fi
fi

if [ -z "$TOKEN" ]; then
  log "missing GHCR_TOKEN (delete:packages required); prune refused"
  exit 64
fi

REF_REPO="${ARTIFACT_REF%%@*}"
if [ -n "${PIPELINE_IMAGE_REPO:-}" ]; then
  REPO="$PIPELINE_IMAGE_REPO"
else
  REPO="$REF_REPO"
fi
if ! ip_parse_repo "$REPO"; then
  log "invalid image repo '$REPO' (want ghcr.io/owner/package)"
  exit 64
fi
if [ "$IP_REGISTRY" != "ghcr.io" ]; then
  log "prune supports GHCR packages only (got registry '$IP_REGISTRY')"
  exit 64
fi
PACKAGE_ENCODED="${IP_PACKAGE//\//%2F}"

# Reference sources: at least one non-empty reference list is required so
# the "not in use" proof is explicit. An empty PIPELINE_PRUNE_REFERENCES is
# not accepted as a source; fail closed instead of treating empty as "none".
REFERENCES_TEXT=""
if [ -n "${PIPELINE_PRUNE_REFERENCES:-}" ]; then
  REFERENCES_TEXT+="${PIPELINE_PRUNE_REFERENCES}"$'\n'
fi
if [ -n "${PIPELINE_PRUNE_REFERENCE_FILES:-}" ]; then
  IFS=':' read -r -a REF_FILES <<<"$PIPELINE_PRUNE_REFERENCE_FILES"
  for ref_file in "${REF_FILES[@]}"; do
    [ -n "$ref_file" ] || continue
    if [ ! -f "$ref_file" ]; then
      log "reference file missing: $ref_file"
      exit 64
    fi
    REFERENCES_TEXT+="$(cat "$ref_file")"$'\n'
  done
fi
if [ -n "${PIPELINE_PRUNE_REFERENCE_CMD:-}" ]; then
  if ! ref_cmd_out=$(bash -c "$PIPELINE_PRUNE_REFERENCE_CMD" 2>/dev/null); then
    log "reference command failed; prune refused"
    exit 1
  fi
  REFERENCES_TEXT+="$ref_cmd_out"$'\n'
fi
REF_TOKENS=()
if [ -n "$REFERENCES_TEXT" ]; then
  REF_NORM=$(printf '%s' "$REFERENCES_TEXT" | tr -c 'A-Za-z0-9._:@/=-' ' ')
  read -r -a REF_TOKENS <<<"$REF_NORM" || true
fi
if [ "${#REF_TOKENS[@]}" -eq 0 ]; then
  log "no reference source configured with references (PIPELINE_PRUNE_REFERENCES, PIPELINE_PRUNE_REFERENCE_FILES or PIPELINE_PRUNE_REFERENCE_CMD); empty is not a proof, refusing prune"
  exit 64
fi

KEEP_ROLLBACK="${PIPELINE_PRUNE_KEEP_ROLLBACK:-0}"
case "$KEEP_ROLLBACK" in
  0|1) ;;
  *)
    log "invalid PIPELINE_PRUNE_KEEP_ROLLBACK '$KEEP_ROLLBACK' (want 0 or 1)"
    exit 64
    ;;
esac

# Fetch package versions (GitHub REST API; token on stdin via curl --config).
PKG_URL="$API/users/$IP_OWNER/packages/container/$PACKAGE_ENCODED/versions"
page=1
VERSIONS_JSON="[]"
while [ "$page" -le 20 ]; do
  page_url="${PKG_URL}?per_page=100&page=${page}"
  req_cfg=$(printf 'url = "%s"\nheader = "Authorization: Bearer %s"\nheader = "Accept: application/vnd.github+json"\nheader = "X-GitHub-Api-Version: 2022-11-28"\nsilent\nshow-error\nfail\n' \
    "$(ip_cfg_escape "$page_url")" "$(ip_cfg_escape "$TOKEN")")
  if ! page_json=$(printf '%s' "$req_cfg" | "$CURL" --config -); then
    log "GHCR package versions request failed (page $page)"
    exit 1
  fi
  if ! printf '%s' "$page_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
    log "GHCR package versions response is not a JSON array"
    exit 1
  fi
  VERSIONS_JSON=$(jq -nc --argjson acc "$VERSIONS_JSON" --argjson page "$page_json" '$acc + $page')
  page_len=$(printf '%s' "$page_json" | jq 'length')
  if [ "$page_len" -lt 100 ]; then
    break
  fi
  page=$((page + 1))
done

CURRENT_TAG="v$VERSION"
CURRENT_ID=$(printf '%s' "$VERSIONS_JSON" | jq -r --arg tag "$CURRENT_TAG" --arg digest "$DIGEST" '
  [ .[] | select(
      (((.metadata.container.tags // []) | index($tag)) != null)
      or ((((.metadata.container.digest // "") | length) > 0) and ((.metadata.container.digest // "") == $digest))
    ) ] | if length == 1 then (.[0].id | tostring) elif length > 1 then "AMBIGUOUS" else "" end')
if [ -z "$CURRENT_ID" ] || [ "$CURRENT_ID" = "AMBIGUOUS" ]; then
  log "cannot identify current version $CURRENT_TAG/digest $DIGEST in GHCR package versions"
  exit 1
fi
if ! [[ "$CURRENT_ID" =~ ^[0-9]+$ ]]; then
  log "invalid current version id '$CURRENT_ID' from GHCR API"
  exit 1
fi

RELEASE_TAG_RE='^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?$'
CANDIDATES_JSON=$(printf '%s' "$VERSIONS_JSON" | jq -c --arg cur "$CURRENT_ID" --arg re "$RELEASE_TAG_RE" '
  map(select((.id | tostring) != $cur))
  | map(select(((.metadata.container.tags // []) | any(test($re)))))
  | sort_by([(.updated_at // .created_at // ""), (((.id | tostring) | tonumber?) // 0)])
  | reverse')

OLD_LATEST=$(printf '%s' "$CANDIDATES_JSON" | jq -c '[ .[] | select(((.metadata.container.tags // []) | index("latest")) != null) | {id, tags:(.metadata.container.tags // [])} ]')
if [ "$(printf '%s' "$OLD_LATEST" | jq 'length')" -gt 0 ]; then
  log "refusing prune: non-current release version still carries latest tag: $(printf '%s' "$OLD_LATEST" | jq -c .)"
  exit 1
fi

if [ "$KEEP_ROLLBACK" = "1" ]; then
  REMOVE_CANDIDATES=$(printf '%s' "$CANDIDATES_JSON" | jq -c '.[1:]')
else
  REMOVE_CANDIDATES="$CANDIDATES_JSON"
fi

# Prove every candidate to remove is unreferenced before any DELETE.
while IFS= read -r candidate; do
  [ -n "$candidate" ] || continue
  cid=$(printf '%s' "$candidate" | jq -r '.id')
  cdigest=$(printf '%s' "$candidate" | jq -r '.metadata.container.digest // ""')
  while IFS= read -r tag; do
    [ -n "$tag" ] || continue
    for token in "${REF_TOKENS[@]}"; do
      [ -n "$token" ] || continue
      ref_token="${token##*=}"
      if [ "$ref_token" = "$tag" ] || [ "$ref_token" = "$REPO:$tag" ]; then
        log "reference in use: $tag (version id $cid); refusing prune"
        exit 1
      fi
      if [ -n "$cdigest" ] && { [ "$token" = "$cdigest" ] || [[ "$token" == *"@$cdigest" ]]; }; then
        log "reference in use: $tag digest $cdigest (version id $cid); refusing prune"
        exit 1
      fi
    done
  done < <(printf '%s' "$candidate" | jq -r '.metadata.container.tags // [] | .[]')
done < <(printf '%s' "$REMOVE_CANDIDATES" | jq -c '.[]')

REMOVE_IDS_JSON=$(printf '%s' "$REMOVE_CANDIDATES" | jq -c '[.[].id]')
REMOVE_COUNT=$(printf '%s' "$REMOVE_IDS_JSON" | jq 'length')

if [ "$REMOVE_COUNT" -gt 0 ]; then
  while IFS= read -r cid; do
    [ -n "$cid" ] || continue
    del_url="$API/users/$IP_OWNER/packages/container/$PACKAGE_ENCODED/versions/$cid"
    del_cfg=$(printf 'url = "%s"\nheader = "Authorization: Bearer %s"\nheader = "Accept: application/vnd.github+json"\nsilent\nshow-error\nfail\n' \
      "$(ip_cfg_escape "$del_url")" "$(ip_cfg_escape "$TOKEN")")
    if ! http_code=$(printf '%s' "$del_cfg" | "$CURL" --config - -X DELETE -o /dev/null -w '%{http_code}'); then
      log "DELETE failed for version $cid"
      exit 1
    fi
    case "$http_code" in
      2??) ;;
      *)
        log "DELETE failed for version $cid (HTTP $http_code)"
        exit 1
        ;;
    esac
  done < <(printf '%s' "$REMOVE_CANDIDATES" | jq -r '.[].id')
fi

REMOVED_JSON=$(printf '%s' "$REMOVE_CANDIDATES" | jq -c '[ .[] | {id, tags:(.metadata.container.tags // [])} ]')
KEPT_JSON=$(printf '%s' "$VERSIONS_JSON" | jq -c --argjson removed "$REMOVE_IDS_JSON" '
  ($removed | map(tostring)) as $r
  | [ .[] | select(((.id | tostring) as $id | ($r | index($id)) == null)) | {id, tags:(.metadata.container.tags // [])} ]')
REMOVED_TAGS_JSON=$(printf '%s' "$REMOVED_JSON" | jq -c '[.[].tags[]]')
if [ "$REMOVE_COUNT" -gt 0 ]; then
  RESULT="pruned"
else
  RESULT="noop"
fi
log "channel=$CHANNEL version=$VERSION digest=$DIGEST result=$RESULT removed=$REMOVE_COUNT"
jq -nc \
  --arg result "$RESULT" \
  --arg channel "$CHANNEL" \
  --arg version "$VERSION" \
  --arg commit "$COMMIT" \
  --arg digest "$DIGEST" \
  --arg registry "$IP_REGISTRY" \
  --arg owner "$IP_OWNER" \
  --arg name "$IP_PACKAGE" \
  --arg current_id "$CURRENT_ID" \
  --argjson keep_rollback "$([ "$KEEP_ROLLBACK" = "1" ] && echo true || echo false)" \
  --argjson removed "$REMOVED_JSON" \
  --argjson kept "$KEPT_JSON" \
  --argjson removed_tags "$REMOVED_TAGS_JSON" \
  --argjson removed_count "$REMOVE_COUNT" \
  --arg pipeline "$PIPELINE" \
  --arg run_id "${RUN_ID:-release}" \
  '{kind:"prune", stage:"prune", passed:true, result:$result,
    channel:$channel, version:$version, commit:$commit, digest:$digest,
    package:{registry:$registry, owner:$owner, name:$name},
    current_id:$current_id, keep_rollback:$keep_rollback,
    removed:$removed, kept:$kept, removed_tags:$removed_tags,
    removed_count:$removed_count, pipeline:$pipeline, run_id:$run_id}'
