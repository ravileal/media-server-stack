# 53 — pin default do player para v0.6.23

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

## Problema

A `main` do media-stack já tem o código/config novo (tradução, `local-prune`, releases) e os
defaults de hub (`1.18.5`) e AniDeck (`@sha256:244a...`, `v1.17.0`) atuais, mas o pin default do
player ainda é `v0.6.21`; o release estável atual é `v0.6.23`. Quem instala do zero sem override
pega o player antigo.

## Contrato

- Trocar todas as referências versionadas ao pin default do player de `v0.6.21` para `v0.6.23`,
  sem mudar nenhum outro comportamento:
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
   falha contra os arquivos ainda em `v0.6.21` (contagem medida), e `player-version.test.sh`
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
