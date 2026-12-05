# M2c — conectores de captura e etapa de build

Data: 2026-12-05 · Repos: `media-stack` (scripts/render) + `event-hub` (artefato entre etapas)

## Intenção

O M2a executa etapas declaradas, mas a captura só sabe resolver a imagem publicada no GHCR. O M2c
abre o funil: captura por **registry externo**, **Docker local** ou **código no GitHub**, com uma
etapa de **build opcional**, e entrega o resultado para o deploy. Nenhum novo tipo de etapa no hub:
conectores e build são commands, com um contrato de artefato padronizado.

## Objetivos

1. Contrato de **artefato**: JSON único na stdout da etapa, com `kind` (`image`|`source`), `ref`,
   `digest`/`commit`, `status`. O motor guarda por step e repassa às etapas seguintes.
2. Conector registry (já existe `pipeline-capture.sh`) normalizado para o contrato.
3. Conector **Docker local** (`pipeline-capture-local.sh`): imagem já construída no daemon, sem pull.
4. Conector **GitHub** (`pipeline-source-github.sh`): resolve commit (e opcionalmente clona) como
   artefato `source`.
5. Etapa **build** (`pipeline-build.sh`): consome `source`, `docker build` pelo socket, produz
   artefato `image`.
6. Deploy passa a consumir o artefato quando ele define uma imagem (override do `ANIME_IMAGE`
   usado no compose).
7. Declaração no render de um pipeline alternativo `anime-tracker-source` (GitHub → build → deploy)
   e de um caminho `anime-tracker-local` (Docker local → deploy), sem mudar o default atual.

## Não-objetivos

- Secret por etapa (M2d): tokens continuam no env global por enquanto.
- UI (M2b), blue/green (backlog), cancel/retry manual, paralelismo entre etapas.
- Rodar build em host remoto; o build usa o socket do daemon local.

## Contrato do artefato

```json
{"kind":"image","ref":"ghcr.io/ravileal/anime-tracker-api:latest",
 "digest":"sha256:...","status":"found","pipeline":"anime-tracker","run_id":"3"}
```

```json
{"kind":"source","ref":"https://github.com/ravileal/anime-tracker.git",
 "commit":"<sha>","path":"/tmp/...","status":"found","pipeline":"anime-tracker","run_id":"3"}
```

- O motor lê a stdout de cada etapa como JSON (já usa `messages_from_stdout`), guarda o objeto em
  `pipeline_steps.artifact` e expõe `EVENT_HUB_ARTIFACT` (JSON serializado) às etapas seguintes.
- stdout inválido continua *não* falhando a etapa (regra do M2a); nesse caso o artefato fica nulo.
- A API de detalhe de run passa a incluir `artifact` por step.

## Desenho dos conectores

- **registry**: `pipeline-capture.sh` continua resolvendo o digest via API do registry; sai com o
  artefato `image` no formato acima (campos antigos permanecem por compatibilidade).
- **local**: `pipeline-capture-local.sh` usa `docker image inspect` no socket; escolhe a tag mais
  recente ou `DEPLOY_IMAGE`; produz `image` com `ref`/`digest`.
- **github**: `pipeline-source-github.sh` usa `git ls-remote` para resolver a ref e, quando
  `SOURCE_CHECKOUT=1`, clona em diretório temporário do container; produz `source`.
- **build**: `pipeline-build.sh` lê `EVENT_HUB_ARTIFACT`; se `kind=source`, usa o checkout (ou clona
  a partir de `ref`/`commit`) e roda `docker build` com `BUILD_CONTEXT`/`BUILD_DOCKERFILE`/`BUILD_TAG`;
  produz `image` com `ref=BUILD_TAG`. Se o artefato já for `image`, passa-through (build opcional).
- **deploy**: lê `EVENT_HUB_ARTIFACT`; quando `kind=image` e `DEPLOY_USE_ARTIFACT=1`, injeta
  `ANIME_IMAGE=<ref>` na invocação do compose (sem escrever no stack).

## Segurança e riscos

- `docker build` no container descartável executa Dockerfile de código externo com o socket rw →
  equivalente a root no host. Já era o risco previsto no M1; aqui ele se torna real. Manter opt-in e
  só habilitar em pipelines explícitos.
- `EVENT_HUB_ARTIFACT` é dados de configuração, não segredo; tokens seguem no env global (M2d).
- Checkout temporário no container não persiste; se o build falhar, o run falha e o step guarda output.
- Dois conectores podem produzir refs diferentes do compose; o deploy só usa o artefato com opt-in.

## Marcos seguintes

M2d troca o env global por secret por etapa; M2b mostra o artefato na UI.
