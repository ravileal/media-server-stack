#!/usr/bin/env bash
# e2e-provision-guard.sh — fonte unica da guarda do pai do temp (so' funcoes;
# consumido por scripts/e2e-provision.sh e scripts/tests/provision-e2e.test.sh
# via `source`, nunca executado direto).
#
# pe2e_canonical_tmp_parent <path>: imprime o path canonicalizado
# (realpath -m, que resolve `..` e symlinks de componentes existentes mesmo
# com o fim do path inexistente; fallback os.path.realpath).
pe2e_canonical_tmp_parent() {
  if command -v realpath >/dev/null 2>&1; then
    realpath -m "$1"
  else
    python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"
  fi
}

# pe2e_tmp_parent_is_forbidden <path-canonico>: exit 0 se estiver em
# /opt/stacks ou abaixo dele (producao), 1 caso contrario.
pe2e_tmp_parent_is_forbidden() {
  case "$1" in
    /opt/stacks|/opt/stacks/*) return 0 ;;
    *) return 1 ;;
  esac
}
