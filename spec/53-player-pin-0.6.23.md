# 53 — pin default do player para v0.6.23

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

## Problema

A `main` do media-stack já tem o código/config novo (tradução, `local-prune`, releases) e os
defaults de hub (`1.18.5`) e AniDeck (`@sha256:244a...`, `v1.17.0`) atuais, mas o pin default do
player ainda é o release anterior (0.6.21); o release estável atual é `v0.6.23`. Quem instala do zero sem override
pega o player antigo.

## Contrato

- Trocar todas as referências versionadas ao pin default do player do release anterior (0.6.21)
  para `v0.6.23`, sem mudar nenhum outro comportamento:
  - `setup.sh` default `PLAYER_VERSION` e mensagem de exemplo do guard;
  - `docker-compose.player.yml` fallbacks `PLAYER_VERSION:-...` (comentário e serviço);
  - `.env.example` exemplo comentado;
  - `scripts/journey-lib/env.mjs` default `JOURNEY_PLAYER_VERSION`/`PLAYER_VERSION`;
  - `scripts/tests/pipeline-config-pins.test.sh` constante `PLAYER_PIN` e nome do check;
  - `README.md` e `executor/README.md` (exemplos e resposta de health do player).
- `v0.6.23` é tag exata publicada (`latest` do liveplay aponta para o mesmo digest); nunca usar
  `latest`/`:local`.
- Nenhuma alteração em lógica de setup, pipelines, eventos, compose de outros serviços, tradução,
  `local-prune` ou pin de hub/AniDeck.

## Owner paths

- `setup.sh`
- `docker-compose.player.yml`
- `.env.example`
- `scripts/journey-lib/env.mjs`
- `scripts/tests/pipeline-config-pins.test.sh`
- `README.md`
- `executor/README.md`
- `TODO.md`
- `spec/53-player-pin-0.6.23.md`

## Ban-list

- Não alterar `scripts/events.json`, `provision.yaml`, `VERSION`, workflows, `BACKLOG.md`,
  `nginx/nginx.conf` ou arquivos de outros serviços.
- Não tocar worktrees existentes; não fazer push/merge/tag/deploy.
- Não usar `git add -A`; commits com paths explícitos no branch `fix/player-pin-0.6.23`.
- Não rodar `scripts/ci-local.sh`/journey (o pre-push usa `SKIP_CI_LOCAL=1`).

## Critério de aceite

1. RED antes do fix: `scripts/tests/pipeline-config-pins.test.sh` com `PLAYER_PIN = "v0.6.23"`
   falha contra os arquivos ainda no pin anterior (contagem medida), e `player-version.test.sh`
   continua verde enquanto compose/setup concordam.
2. GREEN focado, com números medidos:
   - `bash scripts/tests/player-version.test.sh` = 0 failed e reporta `v0.6.23` nos defaults;
   - `bash scripts/tests/pipeline-config-pins.test.sh` = 0 failures;
   - `bash scripts/tests/pipeline-env.test.sh` = 0 failures;
   - `bash scripts/tests/provision-yaml.test.sh` = 0 failures;
   - `bash scripts/gate-translator.sh` = `GATE: PASS`;
   - `bash -n setup.sh`, `node --check scripts/journey-lib/env.mjs`, `git diff --check` limpos.
3. `grep -rn 'v0\.6\.21'` no repo (fora `.git`/`node_modules`) sem ocorrências; `v0.6.23` presente
   nos defaults de setup/compose/env/journey e nos docs.
4. `git status` limpo no branch; commits com paths explícitos; `TODO.md` atualizado com status e
   evidências.

## Resultado medido

- **RED (PP1, antes do fix)**: `bash scripts/tests/pipeline-config-pins.test.sh` com
  `PLAYER_PIN = "v0.6.23"` → exit 1, `CHECKS=157 FAILS=1` (única falha:
  `docker-compose.player.yml default player pin is exact v0.6.23`); no mesmo momento
  `bash scripts/tests/player-version.test.sh` → exit 0, `7 checks, 0 failed` (compose e setup
  concordavam no pin anterior).
- **GREEN (PP2/PP3, depois do fix)**:
  - `bash scripts/tests/player-version.test.sh` → exit 0, `7 checks, 0 failed`, reportando
    `v0.6.23` nos defaults de compose e setup;
  - `bash scripts/tests/pipeline-config-pins.test.sh` → exit 0, `CHECKS=157 FAILS=0`;
  - `bash scripts/tests/pipeline-env.test.sh` → exit 0, `41 checks, 0 failed`;
  - `bash scripts/tests/provision-yaml.test.sh` → `CHECKS=78 FAILS=2`, ambas pré-existentes no
    `HEAD` da base (mesmas 2 falhas medidas em cópia limpa do `HEAD`: `executor_source kept
    verbatim` e `nerv.json input set ... NEW_INSTANCE`), em `provision.yaml`/`nerv.json` fora
    dos owner paths e da ban-list; nenhuma falha nova introduzida;
  - `bash scripts/gate-translator.sh` → exit 0, `GATE: PASS`;
  - `bash -n setup.sh` → exit 0; `node --check scripts/journey-lib/env.mjs` → exit 0;
    `git diff --check` → limpo.
- **Pin e docs**: `grep -rn 'v0\.6\.21'` (fora `.git`/`node_modules`) → 0 ocorrências;
  `v0.6.23` presente em `setup.sh`, `docker-compose.player.yml`, `.env.example`,
  `scripts/journey-lib/env.mjs`, `scripts/tests/pipeline-config-pins.test.sh`, `README.md` e
  `executor/README.md`.
