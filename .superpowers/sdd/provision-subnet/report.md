# Report — `media_net` com subnet parametrizável (frente `provision-subnet`)

Spec: `docs/superpowers/specs/2026-12-13-provision-subnet.md`. Branch `feat/provision-subnet`,
base `fc62f23`, worktree `.worktrees/media-provision-subnet`. Sem push/merge/deploy.

## Causa

Sem IPAM fixo o Docker sorteia o bloco da `media_net`; no run real 32 saiu `192.168.48.0/20` e o
whitelist do transmission, gerado com `172.*`, barrou o RPC com 403 — o download nunca entrou.

## O que mudou

1. `docker-compose.yml` e `docker-compose.jellyfin.yml` (este é o fileset de BASE do flavor
   jellyfin, que troca o arquivo base) passam a declarar
   `networks.media_net.ipam.config[0].subnet: ${MEDIA_NET_SUBNET:-172.31.0.0/24}`. Os outros
   composes do repo só citam `media_net` dentro de `services` (merge não conflita) — nenhum
   redefine a rede.
2. `scripts/e2e-provision.sh` mede as subnets ocupadas no host (`docker network inspect`), aloca
   uma `/24` LIVRE dentro de `172.16..172.31` (o `172.*` do whitelist, override
   `E2E_PROVISION_MEDIA_POOL`) e injeta `MEDIA_NET_SUBNET` no `.env` mínimo. Assert novo no
   `config` resolvido: subnet exatamente igual à injetada, nenhuma extra, e nome
   `${PROJECT}_media_net`.
3. `scripts/tests/provision-e2e.test.sh`: 16 checks novos (5 estáticos, 2 RED do contrato, 3 do
   GREEN por flavor, 6 do "com e sem" a variável). `setup.sh` intocado.

## Medido

| contrato | antes | depois |
|---|---|---|
| `scripts/tests/provision-e2e.test.sh` | 125/0 | **141/0** |
| `scripts/tests/provision-yaml.test.sh` | 67/0 | **67/0** |
| lane config-only anideck | 32/0 (binds 13) | **33/0** (binds 13, `172.16.0.0/24`) |
| lane config-only jellyfin | 30/0 (binds 14) | **31/0** (binds 14, `172.16.0.0/24`) |
| lane config-only plex | 30/0 (binds 15) | **31/0** (binds 15, `172.16.0.0/24`) |

RED honesto: o mesmo arquivo de teste rodado contra a árvore do base `fc62f23` (só o teste
copiado) dá **141 checks, 16 failed** — as 16 falhas são exatamente os checks novos, os 125
antigos seguem verdes. As duas falhas de contrato nomeiam o que falta: lane sem a variável
(`rc=0`, nenhuma reprovação) e `config` sem subnet (`subnet='?'`).

Aceite "com e sem `MEDIA_NET_SUBNET`": `docker compose config --format json` dos três filesets do
`provision.yaml`, rc=0 nas seis combinações — com `MEDIA_NET_SUBNET=172.16.77.0/24` a `media_net`
resolve essa subnet nos três flavors; sem a variável resolve o default `172.31.0.0/24`.

Estático: `bash -n` limpo em `scripts/e2e-provision.sh`, `scripts/tests/provision-e2e.test.sh` e
`setup.sh`; `git diff --check` sem saída.

## Concerns

- O default `172.31.0.0/24` cai dentro do pool automático do Docker e neste host a `/16`
  `172.31` já está tomada por `media-stack-21_media_net`; uso manual via `setup.sh` pode colidir
  no `up` e precisa de `MEDIA_NET_SUBNET` explícito. O default é o do spec; a lane nunca usa o
  default (aloca livre).
- Alocar `/24` dentro de `172.16..172.31` é decisão desta lane, não do engine: se a frente irmã
  do nervature injetar uma `/24` fora de `172.0.0.0/8`, o whitelist `172.*` do transmission
  continua barrando o RPC — o contrato do whitelist precisa acompanhar o pool do engine.

## Fix round 1 (review)

1. Fail-closed na alocação: `scripts/e2e-provision.sh:300-302` suprime falha de `docker network ls/inspect` e trata como ocupação vazia, podendo alocar subnet em uso. Erro de listagem/inspeção aborta nomeado antes de alocar.

### Correção

- `docker network ls -q` e o `docker network inspect` das redes saíram do encadeamento com
  `2>/dev/null … || true`: cada etapa tem `|| { echo "FAIL - alocacao da subnet da media_net:
  …"; exit 1; }` e só depois a lista de subnets vira entrada do alocador. Uma subnet de rede
  existente que não parseia também invalida a medição (era `continue` silencioso) — fail-closed
  nos três pontos.
- Contrato: dois stubs de `docker` no PATH (`network ls` falha; `network inspect` falha com a
  lista saindo) provam que a lane aborta nomeando a etapa e **não** imprime
  `docker compose config -q exit 0` nem o resumo do run.

### Medido (fix round 1)

| contrato | antes do fix | depois |
|---|---|---|
| `scripts/tests/provision-e2e.test.sh` | 145 checks / **4 failed** (árvore do fix sem o fix: só os 4 casos novos) | **145/0** |
| `scripts/tests/provision-yaml.test.sh` | 67/0 | **67/0** |
| lane anideck / plex / jellyfin | 33/0, 31/0, 31/0 | **33/0, 31/0, 31/0** (binds 13/15/14) |

RED nomeado nos dois stubs: `rc=1` sem a mensagem de alocação e com o resumo/compose config
seguindo adiante; GREEN aborta com `'docker network ls -q' falhou` e `'docker network inspect'
falhou`, sem `docker compose config -q exit 0` e sem `RESULTADO provision-e2e`. `bash -n` limpo
em lane e contrato, `git diff --check` sem saída.
