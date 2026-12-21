# event-hub — marcadores PROGRESS nos stages

Data: 2026-12-13. Mudança pequena nos scripts de stage, sem mudança na CLI nem no hub.

## Intent e causa raiz medida

A `nrv` já mostra porcentagem quando o output do stage contém `PROGRESS <n>/<total> <label>`
(commit `97f3a01`). A pipeline `event-hub` não emite marcadores: o gates do run 959 tem
0 linhas `PROGRESS`. O fallback da CLI conta stages concluídos, então com um stage só
fica `0%` até ele terminar.

Canal medido no nervature:
- `attempt.output`/`step.output` = stdout+stderr concatenados e redigidos
  (`src/destinations/command.rs`, `src/pipelines.rs`), truncated a 2000 chars no attempt;
- o **artefato JSON** do stage é parseado de `result.stdout.trim()`
  (`src/pipelines.rs:1047`), com `.ok()` — marcador no stdout entra em `output` mas
  **quebra o artefato silenciosamente**;
- o live sink captura stderr e alimenta `step.output` via `LiveBuffer`
  (`update_step_live_output`), que é o que a CLI parseia.

Logo: marcadores devem ir para **stderr**, nunca stdout.

## Goals

- Emitir marcadores `PROGRESS <n>/<total> <label>` nos quatro stages da `event-hub`.
- throttling natural do live sink (1 s, cauda 64 linhas) preservado — poucos marcadores
  por stage, em pontos de virada de seção.
- Labels curtos em PT-BR que sirvam de "detalhe" do que o script está fazendo.
- Nenhum marcador dentro de substituição de comando `$(...)`, pipe que o engula, ou
  redirecionamento `>/dev/null`; nenhum marcador depois do JSON final.

## Non-goals / anti-goals

- Não mudar CLI, hub, API, manifestos, `.env` nem compose.
- Não transformar artefatos JSON; não adicionar campos novos.
- Não fazer push/merge sem ok; deploy no hub do anime2 **com ok explícito** do operador
  (já dado nesta conversa).
- Não remover imagens `hub-executor:trace-95538a3` nem `hub-executor:local`.

## Constraints

- `set -euo pipefail` nos scripts; `log()` já escreve no stderr.
- `pipeline-source-github.sh`: artefato final via `jq` (L209-216); `resolve_commit` roda
  em substituição de comando (L134) — marcadores só no shell principal.
- `pipeline-cargo-gates.sh`: `docker run ... >&2` (L145); emitir marcadores no host ao
  redor das fases do container, não dentro de `test_script`.
- `pipeline-build.sh`: fast-path `image` imprime JSON e sai cedo (L37-38); `docker build`
  escreve no stdout; publish com `>/dev/null 2>&1` engole marcadores internos.
- `pipeline-restart-hub.sh`: não há JSON final; marcador final antes do `exit 0` (L78).
- Marcadores com `printf ... >&2` e flush implícito (`printf` em arquivo não bufferiza
  como pipe de `echo` em C, mas usar `printf` mantém consistência).

## Approaches

1. **Helper compartilhado `pipeline-progress.sh` com `progress()` (escolhida).**
   Um único dono do formato; os quatro scripts fazem `source` e chamam
   `progress n total label`. Exige deploying do helper junto com os scripts.
2. **Função `progress()` inline em cada script.**
   Evita arquivo novo no deploy, mas duplica a regra do formato em quatro lugares.
3. **Marcadores gerados pelo hub a partir de status dos stages.**
   Já existe como fallback na CLI e não produz progresso intra-stage; não atende.

## Design

- Arquivo novo: `executor/scripts/pipeline-progress.sh` com
  `progress() { printf 'PROGRESS %s/%s %s\n' "$1" "$2" "$3" >&2; }`.
- Cada script descobre o diretório (`SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)`)
  e faz `. "$SCRIPT_DIR/pipeline-progress.sh"`; se o helper faltar, falha com log claro
  (não segue sem marcador silenciosamente).
- Contagens/labels:
  - `pipeline-source-github.sh` (5): validando ambiente · resolvendo ref · aguardando
    commit · clonando fonte · publicando.
  - `pipeline-cargo-gates.sh` (5): validando artefato · clonando fonte · instalando
    dependências · compilando testes · executando testes.
  - `pipeline-build.sh` (5): validando artefato · preparando fonte · construindo imagem ·
    publicando imagem · publicando artefato.
  - `pipeline-restart-hub.sh` (4): agendando restart · aguardando estabilização ·
    verificando saúde · confirmando imagem.
- Primeiro marcador emitido **antes** da primeira fase longa; último após a fase final e
  antes do JSON/`exit`. Nenhum marcador dentro de `$(...)`, `>/dev/null`, `>&2` de outro
  comando ou do trap de limpeza.

## Verificação

- Teste de contrato `executor/tests/pipeline-progress-markers.test.sh`: RED na base
  (zero marcadores), GREEN depois — para cada script, verificar total constante, `n`
  monotônico de 1..total, label não vazio, todos com `>&2`, nenhum dentro de
  `$(...)`, e JSON/`exit` final intacto.
- Smoke funcional do helper: `progress 2/5 "teste"` com stdout e stderr separados;
  stdout vazio, stderr com a linha exata.
- Deploy: backup dos cinco arquivos em `/opt/stacks/anime2/executor/scripts/`, copiar,
  `bash -n` em cada um, disparar `event-hub` e acompanhar a CLI em pipe: `%` e labels
  aparecendo durante os stages, artefatos JSON intactos, health 200.
