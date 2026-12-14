# Report — provision-image-only (PIM1)

Spec: `docs/superpowers/specs/2026-12-13-provision-image-only.md`
Base: `266c675` · branch `feat/provision-image-only` · worktree `.worktrees/media-provision-image-only`
Status: **done** (commit(s) locais; sem push/merge/publish/deploy)

## O que mudou

1. `provision.yaml` — perfil `anideck` ganhou `image: ghcr.io/ravileal/anideck-api:latest`.
   Só o anideck declara `image` (é o único app buildável de fonte; plex/jellyfin já usam
   as imagens dos compose files). Nenhum outro valor de runtime foi introduzido.
2. `scripts/e2e-provision.sh` — lane deixou de depender do checkout do AniDeck:
   - lê `PROFILE_IMAGE` do manifesto e **exige** o campo quando `anime=true` (falha
     nomeando antes de criar tempdir; nenhum build de fonte);
   - `.env` mínimo da cópia recebe `ANIME_IMAGE` do manifesto e `ANIME_DIR=$STACK_DIR/anime-src`
     (diretório vazio dentro do run) — o `.env` não cita mais `$HOME/projects/AniDeck`;
   - default do checkout do host é derivado do próprio `docker-compose.anime.yml`
     (`context: ${ANIME_DIR:-...}`), sem segunda cópia do valor;
   - nova assertiva no `docker compose config --format json`: imagem resolvida do
     anideck igual ao manifesto, `build.context` fora do checkout do host, e o render
     inteiro sem o path do checkout; flavors sem anideck reprovam se o service aparecer.
3. `scripts/tests/provision-yaml.test.sh` — `image` no vocabulário de chaves do perfil;
   valor exato no anideck, ausência em plex/jellyfin, forma de referência de registro
   (`host/repo:tag`, nunca tag local).
4. `scripts/tests/provision-e2e.test.sh` — needles novos (`PROFILE_IMAGE`,
   `ANIME_SRC_HOST`, `imagem do anideck`, `checkout do host`, `anime-src`), ausências
   (`ANIME_DIR=${ANIME_DIR:-`, `projects/AniDeck`, `anideck-api:local`), RED de manifesto
   sem `image` e de compose com tag local, e GREEN por flavor checando a imagem do
   manifesto (anideck) ou a ausência do service (plex/jellyfin).
5. `docker-compose.anime.yml` — **não editado** (contrato item 3: o `build:` é ignorado
   no `up` sem `--build` quando a imagem vem do registro). Nenhuma necessidade provada.

## Contagens medidas

| medição | antes (266c675) | depois |
| --- | --- | --- |
| `scripts/tests/provision-yaml.test.sh` | 63 checks / 0 FAIL | **67 checks / 0 FAIL** |
| `scripts/tests/provision-e2e.test.sh` | 109 checks / 0 failed | **122 checks / 0 failed** |
| lane config-only anideck | 30 checks / 0 / 13 binds | **31 checks / 0 / 13 binds** |
| lane config-only plex | 29 checks / 0 / 15 binds | **30 checks / 0 / 15 binds** |
| lane config-only jellyfin | 29 checks / 0 / 14 binds | **30 checks / 0 / 14 binds** |

Binds pinados não mudaram: nenhum bind derivava do checkout (`ANIME_DIR` é `build.context`,
não volume). `bash -n` limpo nos três scripts; `git diff --check` sem saída.

## RED medido (antes do verde)

- `provision.yaml` sem a linha `image:` → `provision-yaml` 67 checks / **2 FAIL**
  (`profile anideck image exactly ... got=None`, `anideck image is a registry reference ... got=''`).
- cópia da lane com manifesto sem `image` → lane rc=1 nomeando
  `perfil 'anideck' sem o campo 'image'`.
- cópia com `docker-compose.anime.yml` fixando `image: anideck-api:local` → lane rc=1 com
  `DIVERGE imagem do anideck esperado ghcr.io/ravileal/anideck-api:latest observado anideck-api:local`.
- cópia da lane sem o override de `ANIME_DIR` (prova de que a assertiva nega de verdade) →
  `DIVERGE build.context do anideck no checkout do host: /home/ravi/projects/AniDeck` e
  `DIVERGE render do compose cita o checkout do host: /home/ravi/projects/AniDeck`.

## `E2E_REAL_UP=1`

Continua opt-in e **não executado** nesta rodada: o modo sobe containers reais (pull de
hub/anideck/plex/jellyfin) e o spec o mantém fora do aceite. A lane segue recusando
produção antes de qualquer temp (`/opt/stacks`, projeto `anime2`, `TMPDIR`/pai via symlink)
e o teardown roda no trap mesmo em falha; nada disso foi exercitado aqui.

## Ban-list

Sem push/merge/publish/deploy; `nervature`, `setup.sh`, scripts de executor, `/opt/stacks`,
projeto `anime2`, portas de produção e mídia real intocados; nenhum subagent.

## Concerns

- O contrato do engine (nervature) para `image` é da frente irmã; aqui só o campo foi
  declarado no manifesto, então o consumo real fica do outro lado.
- `scripts/ci-local.sh` (modo `anime`, e2e-tc) ainda usa `ANIME_DIR` do HOME para o up
  real — fora do owner path desta frente e não coberto por ela.
