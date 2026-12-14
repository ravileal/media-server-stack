# Spec — `media_net` com subnet parametrizável no compose

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Base: `fc62f23` (branch `feat/provision-subnet`, worktree `/home/ravi/projects/.worktrees/media-provision-subnet`). Falha real do run 32: sem IPAM fixo, o Docker sorteou `192.168.48.0/20` para a `media_net` e o whitelist do transmission (gerado com `172.*`) barrou o RPC com 403 — download nunca entrou.

## Contrato (media-stack)

1. `docker-compose.yml`: em `networks.media_net`, declarar IPAM com subnet parametrizável: `subnet: ${MEDIA_NET_SUBNET:-172.31.0.0/24}` (default mantém comportamento atual para uso manual via setup; o engine sempre injeta a subnet alocada por run). Conferir que nenhum outro compose file do fileset redefine `media_net` de forma conflitante (se redefinir, alinhar a mesma variável).
2. Lane E2E (`scripts/e2e-provision.sh`): o `.env` mínimo da lane passa a definir `MEDIA_NET_SUBNET` (um `/24` de teste livre, ex. derivado do id da execução dentro do pool reservado do engine) e o contrato asserta que o `config` resolvido carrega essa subnet na `media_net`; binds/services pinados inalterados.
3. `setup.sh` manual: NÃO mudar comportamento além do default acima (nenhum valor novo gravado no `.env` do setup nesta rodada).

## Owner paths

- `docker-compose.yml` (só o bloco `networks.media_net`)
- `scripts/e2e-provision.sh`, `scripts/tests/provision-e2e.test.sh`
- `TODO.md`, `.superpowers/sdd/provision-subnet/report.md`

## Ban-list

Sem push/merge/publish/deploy; não tocar nervature/engine, `setup.sh`, `/opt/stacks`, projeto `anime2` ou portas de produção; não despachar subagents.

## Aceite

Contratos verdes medidos (`provision-e2e` com o caso da subnet; `provision-yaml` intacto), `docker compose config` dos três flavors validando com e sem `MEDIA_NET_SUBNET` setada, commit(s) com paths explícitos e report do medido.
