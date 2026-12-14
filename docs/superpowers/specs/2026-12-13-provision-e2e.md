# Spec — E2E de domínio do provision no media-stack

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Base: `6a1cfcf` (branch `feat/provision-e2e`, worktree `/home/ravi/projects/.worktrees/media-provision-e2e`). O motor de provisionamento é genérico e vive no hub nervature; este repo só declara domínio (manifesto, renders, compose files). Os erros de execução dos runs reais 21/22 foram de domínio daqui — este E2E existe para pegá-los aqui, com projeto descartável, antes de qualquer run gated.

## Contrato

Nova lane executada por `bash scripts/e2e-provision.sh` (nome final a seu critério técnico, documentado no report) que, numa cópia temporária do repo:

1. Gera os artefatos pré-up do flavor AniDeck/headless pelos MESMOS scripts/render que o setup usa: `events.json` (`scripts/events-render.py`), cadeia do conf do nginx (`scripts/headless-render-conf.py` e, com domínio, `scripts/lan-domain-render.py`; `nginx/nginx.generated.conf` final com upstream da vpn em netns), `transmission/config/settings.json` do template com whitelist substituída, `vpn/warp.conf` via `scripts/warp-register.py` (ou `E2E_NO_VPN=1` documentado).
2. Asserta que todo bind relativo do fileset resolvido existe com o tipo certo (arquivo `.json`/conf vs diretório) — incluindo `transmission/config`, `hub-data`, `anime-data`, `proxy.json`, `events.json`, `nginx.generated.conf`.
3. Valida `docker compose config -q` com projeto descartável nomeado por id único (nunca `anime2`), portas sondadas livres e `.env` mínimo gerado no temp.
4. Com `E2E_REAL_UP=1` (opt-in explícito, documentado): `docker compose up -d` do projeto descartável, espera de saúde do nginx/hub/anideck com teto curto e nomeado, e `down` garantido no trap/finally mesmo em falha; sem a flag, a lane para no passo 3 (config) e diz isso no output.
5. Recusa explícita de rodar contra `/opt/stacks/anime2` ou projeto `anime2` (mesma guarda de produção do harness existente), sem escrever nada fora do tempdir.

Reusa padrões de isolamento do harness atual (`scripts/e2e-tc.mjs`/`scripts/journey-lib/env.mjs`: tempdir próprio, projeto/portas próprias, teardown garantido) sem alterá-lo para o fluxo shell existente.

## Owner paths

- `scripts/e2e-provision.sh` (novo; ou `.mjs` se seguir o harness — justifique no report)
- `scripts/tests/provision-e2e.test.sh` (novo, contrato leve da lane: recusa de prod, flags, lista de artefatos)
- `scripts/ci-local.sh` (só adicionar o modo novo, sem quebrar journey/cases/anime existentes)
- `TODO.md`, `.superpowers/sdd/provision-e2e/report.md`

## Ban-list

- Nunca escrever em `/opt/stacks`, usar projeto `anime2`, portas de produção ou `MEDIA_DIR` real; tudo em tempdir com projeto descartável.
- Não tocar nervature, `setup.sh`/`.sh` de provisionamento (leitura apenas), `.env` de produção nem imagens `hub-executor:*`.
- Sem push/merge/publish/deploy; não despachar subagents.

## Aceite

Lane verde medida (exit codes e contagens no report) nos dois modos: config-only sempre; `E2E_REAL_UP=1` documentado como opt-in com teardown provado — se o up real não for executado nesta rodada por custo/tempo, o report diz isso nomeadamente em vez de alegar cobertura que não teve. Um RED reproduzível (remover um artefato da lista faz a lane falhar nomeando o path) demonstrado e registrado antes do verde final.
