#!/bin/bash
# ============================================================
# ref-guard.sh — single owner of release reference validation.
#
# Sourced, never executed. A deploy/release reference is accepted only when
# it is immutable:
#   - OCI digest pinned: <repo>@sha256:<64 lowercase hex>;
#   - exact version tag:  <repo>:vX.Y.Z or <repo>:X.Y.Z (optionally with a
#     prerelease suffix such as -beta.1).
# Mutable tags (`latest`, `:local`, short aliases, sha-* style tags) are
# refused as release proof. A digest is never parsed from regex alone with a
# partial match: the digest string must be a full 64-hex sha256.
# ============================================================

ref_guard_valid_digest() { # ref_guard_valid_digest <sha256:...>
  [[ "${1:-}" =~ ^sha256:[0-9a-f]{64}$ ]]
}

ref_guard_immutable_tag() { # ref_guard_immutable_tag <tag>
  [[ "${1:-}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$ ]]
}

ref_guard_split_digest_ref() { # <ref>; prints repo when ref is repo@sha256:<64hex>
  local ref="${1:-}" repo digest
  case "$ref" in
    *@sha256:*) ;;
    *) return 1 ;;
  esac
  repo="${ref%@*}"
  digest="${ref##*@}"
  [ -n "$repo" ] || return 1
  ref_guard_valid_digest "$digest" || return 1
  printf '%s\n' "$repo"
}

ref_guard_tag_of() { # <ref>; prints the tag of repo:tag (no digest)
  local ref="${1:-}" last
  case "$ref" in
    *@sha256:*) return 1 ;;
    '') return 1 ;;
  esac
  last="${ref##*/}"
  case "$last" in
    *:*) printf '%s\n' "${last#*:}" ;;
    *) return 1 ;;
  esac
}

ref_guard_repo_of() { # <ref>; repository part, tag/digest stripped
  local ref="${1:-}"
  ref="${ref%%@*}"
  case "${ref##*/}" in
    *:*) ref="${ref%:*}" ;;
  esac
  printf '%s\n' "$ref"
}

ref_guard_is_release_ref() { # <ref>; 0 only immutable digest or version tag
  local ref="${1:-}" tag
  [ -n "$ref" ] || return 1
  case "$ref" in
    *[[:space:][:cntrl:]]*) return 1 ;;
  esac
  case "$ref" in
    *@*)
      ref_guard_split_digest_ref "$ref" >/dev/null 2>&1
      return $?
      ;;
  esac
  tag="$(ref_guard_tag_of "$ref")" || return 1
  ref_guard_immutable_tag "$tag"
}
