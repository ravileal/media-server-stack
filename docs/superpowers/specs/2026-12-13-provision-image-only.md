# Spec — manifesto image-only + lane E2E por flavor

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Base: `266c675` (branch `feat/provision-image-only`, worktree `/home/ravi/projects/.worktrees/media-provision-image-only`). Decisão do operador: provisionar só com imagens publicadas — nada de clonar/buildar fonte de app para subir o stack. A frente irmã no nervature consome exatamente o campo `image` abaixo.

## Contrato

1. **`provision.yaml`:** declarar `image: ghcr.io/ravileal/anideck-api:latest` no perfil `anideck` (único perfil com app buildável a partir de fonte hoje; plex/jellyfin já usam imagens dos compose files). Nenhum outro valor novo de runtime.
2. **Lane E2E (`scripts/e2e-provision.sh`):** nos modos config-only por flavor, o `ANIME_DIR` deixa de ser requisito: o `.env` mínimo da lane passa a usar `ANIME_IMAGE` do manifesto (nunca o checkout local do AniDeck do host), e a lista pinada de binds/assertivas é atualizada se algum bind derivava do checkout. O modo `E2E_REAL_UP=1` continua opt-in não executado nesta rodada.
3. **`docker-compose.anime.yml`:** manter como está (o bloco `build:` é ignorado quando a imagem vem do registro no `up` sem `--build`) — não editar compose nesta frente, salvo se a lane provar necessidade, e aí justifique no report.

## Owner paths

- `provision.yaml`
- `scripts/e2e-provision.sh`
- `scripts/tests/provision-yaml.test.sh`, `scripts/tests/provision-e2e.test.sh`
- `TODO.md`, `.superpowers/sdd/provision-image-only/report.md`

## Ban-list

- Sem push/merge/publish/deploy; não tocar nervature, `setup.sh` nem scripts de executor; nada de `/opt/stacks`, projeto `anime2`, portas de produção ou mídia real.
- Não despachar subagents.

## Aceite

Contratos verdes medidos (`provision-yaml` exigindo o campo `image` do anideck com o valor exato; `provision-e2e` com os casos por flavor atualizados) e lane config-only verde nos três flavors com contagens no report; commit(s) com paths explícitos.
