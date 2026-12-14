# Report — provision-subnet-pool

Spec: `docs/superpowers/specs/2026-12-13-provision-subnet-pool.md`
Branch: `feat/provision-subnet-pool` (base `origin/develop` 357ed41)
Worktree: `~/projects/.worktrees/media-provision-subnet-pool`

## Mudança

- `scripts/e2e-provision.sh`: o alocador tenta primeiro `/24` livres nos pools primários (`172.16..172.31` por default, ou `E2E_PROVISION_MEDIA_POOL`). Esgotados, aloca o primeiro `/16` livre de `10.0.0.0/8` sem overlap com qualquer rede existente (inclui `/20` e `/24` já tomadas). `docker network ls`/`inspect` continuam fail-closed nomeados; exaustão dos dois pools aborta nomeado antes de criar o run/up. A lane segue apenas injetando `MEDIA_NET_SUBNET`; settings/whitelist intocados (item 2 do contrato).
- `scripts/tests/provision-e2e.test.sh`: novos casos com stub de redes (fixture) — ocupação total de `172.16..172.31` → `10.0.0.0/16` no config resolvido; overlap parcial (`10.0.0.0/20` + `10.1.2.0/24` → `10.2.0.0/16`); overlap parcial primário (`172.16.0.0/20` → `172.16.16.0/24`); exaustão total (`172/16` + `10.0.0.0/8`) → FAIL nomeado antes do run. O GREEN dos três flavors aceita `/24` em `172.*` ou `/16` em `10.*`.

## Medido

- RED antes do fix (contrato novo): `TMPDIR=/var/tmp E2E_PROVISION_TMP=/var/tmp bash scripts/tests/provision-e2e.test.sh` → exit 1, `191 checks, 3 failed` (falhas exatamente nas 3 asserções da feature ausente: fallback `10.0.0.0/16`, overlap parcial `10.2.0.0/16`, exaustão nomeada).
- GREEN depois: `191 checks, 0 failed`, exit 0 (inclui os casos novos de overlap primário `172.16.16.0/24` e asserções negativas de não alocar subnet sobreposta).
- `bash scripts/tests/provision-yaml.test.sh` → `CHECKS=67 FAILS=0`, exit 0.
- `bash -n scripts/e2e-provision.sh` e `bash -n scripts/tests/provision-e2e.test.sh` → exit 0; `git diff --check` → exit 0.
- Lane config-only nos três flavors (`E2E_NO_VPN=1 E2E_PROVISION_TMP=/var/tmp`):
  - anideck: rc=0, `checks=33 failed=0 binds=13 modo=config-only`, media_net `172.22.0.0/24`.
  - plex: rc=0, `checks=31 failed=0 binds=15 modo=config-only`, media_net `172.22.0.0/24`.
  - jellyfin: rc=0, `checks=31 failed=0 binds=14 modo=config-only`, media_net `172.22.0.0/24`.
- Host no momento da execução: 13 das 16 `/16` de `172.16..172.31` ocupadas (livres `172.22`, `172.26`, `172.29`), por isso o caminho real no host caiu em `172.22.0.0/24`; o fallback `10.*` foi medido com fixture/stub.

## Concerns

- A lane mantém `WHITELIST_LANE=127.0.0.1,::1,172.*` e o settings renderizado por ela. Em real-up com subnet `10.*`, o RPC do transmission seria barrado até o engine gerar a whitelist a partir da subnet alocada; o contrato item 2 diz explicitamente que a whitelist não é da lane e nada muda no settings aqui.
- `E2E_PROVISION_MEDIA_POOL` continua validando só `172.*`; o fallback `10.0.0.0/8` vale após esgotar o pool primário (default ou override).
