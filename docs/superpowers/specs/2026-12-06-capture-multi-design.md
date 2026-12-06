# Captura multi-fonte (GHCR + imagem local) — design curto

## Intenção / por quê
Permitir que uma única pipeline escolha a imagem a ser deployada entre duas fontes já existentes (GHCR via `pipeline-capture.sh` e daemon local via `pipeline-capture-local.sh`). Regra escolhida: **preferência configurável com fallback** — se a fonte preferida falhar, usa a outra.

## Goals
- Novo comando `pipeline-capture-multi` que roda os dois coletores e emite o **mesmo** artefato JSON (`image`, `digest`, `status`, `kind`, `ref`) consumido por `deploy.sh`.
- Nova pipeline `anime-tracker-any` em `scripts/events.json` (captura multi → deploy), opt-in: pipelines existentes não mudam.
- Testes de contrato cobrindo preferência, fallback, nenhuma fonte e artefato malformado.

## Non-goals
- Comparar timestamps entre fontes (`Created` local vs `created` do registry).
- Alterar motor Rust do event-hub, `deploy.sh` ou pipelines existentes.
- Mexer na UI do dashboard.

## Como funciona
1. `pipeline-capture-multi.sh` exige `EVENT_HUB_EVENT_ID` (injetado pelo motor).
2. `CAPTURE_PREFER=local|registry` (default `local`) define a fonte preferida. Valor inválido → exit 64, stdout vazio.
3. Roda os dois coletores em subprocessos com `set +e`, capturando stdout e código de saída de cada um. Credenciais continuam apenas no ambiente dos filhos — nunca em argv/stdout.
4. Valida cada stdout como artefato: JSON objeto com `image`, `digest`, `status=="found"`, `kind=="image"`. Saída inválida conta como falha da fonte.
5. Escolhe: preferida válida → ela; só uma válida → ela (fallback, loga `reason=fallback`); nenhuma → exit 1, stdout vazio.
6. Imprime o artefato escolhido (um objeto, stdout) e logs de decisão no stderr (`source`, `reason`).

## Config da pipeline
`anime-tracker-any`: stage `capture` (`pipeline-capture-multi`, `outputs` → evento `pipeline.deployable`) e stage `deploy` idêntico ao da pipeline `anime-tracker`. O stage de captura declara a união das variáveis dos dois coletores (`PIPELINE_IMAGE`, `DEPLOY_REGISTRY*`, `DEPLOY_IMAGE`, `LOCAL_IMAGE*`, `PIPELINE_NAME`, `PIPELINE_REGISTRY_URL`, `PIPELINE_CURL`, `PIPELINE_DOCKER`) para que os filhos as recebam via `stage.env`.

## Critério de aceite (prova)
- Testes shell em `executor/tests/pipeline-capture-multi.test.sh` com stubs dos dois coletores: (a) ambas ok → preferida; (b) preferida falha → outra; (c) ambas falham → exit 1 e stdout vazio; (d) JSON malformado é descartado; (e) `CAPTURE_PREFER` inválido → exit 64.
- `bash -n` no script e na pipeline de testes; suíte `executor/tests/*.test.sh` verde.
- `scripts/events.json` válido (`jq empty`) e com a nova pipeline.
- `executor/README.md` documenta o comando e as variáveis.
- Reviewer separado, read-only, verifica cada item e roda os testes por conta própria.
