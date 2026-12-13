# Report — event-hub progress markers

Frente `event-hub-progress-markers`. Worktree `.worktrees/media-progress-markers`,
branch `feat/event-hub-progress-markers`, base `2a4c417`. Um escritor.

## Escopo

Quatro stages da `event-hub` passam a emitir `PROGRESS n/total label` na
**stderr** via helper único `executor/scripts/pipeline-progress.sh`. A stdout
continua reservada ao artefato JSON de cada stage (o hub faz parse de
`result.stdout` com `.ok()`; marcador na stdout quebraria o artefato
silenciosamente). Nenhuma mudança em CLI, hub, API, manifestos, compose ou
`.env`. **Sem push, merge, deploy, recreate de container** — deploy fica com o
gestor após o review. Nenhuma imagem `hub-executor:*` tocada; nenhum subagente
despachado.

Owner paths alterados: helper, quatro stages, teste de contrato, `TODO.md` e
este report. O spec `docs/superpowers/specs/2026-12-13-event-hub-progress-markers.md`
era untracked na entrada (artefato do gestor) e **não** entrou no commit.

## Contrato — comandos e contagens medidos

Todos rodados na raiz da worktree.

| Fase | Comando | exit | Resultado medido |
|---|---|---|---|
| RED na base | `bash executor/tests/pipeline-progress-markers.test.sh` | **1** | `CHECKS=45 FAILS=19`; primeira falha `FAIL - helper file exists`; contagens `0/0/0/0` (esperado `5/5/5/4`) |
| Helper isolado | `bash -n executor/scripts/pipeline-progress.sh` + rerun do contrato | **1** | `CHECKS=46 FAILS=17`; `ok - helper file exists`, `ok - helper stdout is empty`, `ok - helper stderr is exact` (saída exata `PROGRESS 2/5 teste`); quatro stages ainda vermelhos |
| GREEN | `bash executor/tests/pipeline-progress-markers.test.sh` | **0** | `CHECKS=46 FAILS=0`; contagens `5/5/5/4`; `n` 1..total, total constante, labels não vazios, contexto shell puro, fast path ileso, linha final intacta |

Saída funcional do helper com stdout e stderr separados: stdout vazio, stderr
exatamente `PROGRESS 2/5 teste`. O teste usa `progress 2 5 "teste"` (n, total,
label — assinatura de três argumentos do helper); a notação `progress 2/5
"teste"` do plano foi lida como essa chamada, coerente com a saída esperada.

Modo de falha medido: com o helper renomeado e stubs de `git`/`jq`/`docker`/
`curl` no PATH, o source de `pipeline-source-github.sh` sai não-zero e a
mensagem nomeia `pipeline-progress.sh`. Guard restaurado ao final (zero
resíduos de backup).

### Marcadores emitidos (19 no total)

- `pipeline-source-github.sh` (5): validando ambiente · resolvendo ref · aguardando commit · clonando fonte · publicando.
- `pipeline-cargo-gates.sh` (5): validando artefato · clonando fonte · instalando dependências · compilando testes · executando testes.
- `pipeline-build.sh` (5): validando artefato · preparando fonte · construindo imagem · publicando imagem · publicando artefato.
- `pipeline-restart-hub.sh` (4): agendando restart · aguardando estabilização · verificando saúde · confirmando imagem.

Nenhum marcador em `$(...)`, sob `>/dev/null`, dentro de `>&2` de outro comando
ou no trap de limpeza. Em `pipeline-build.sh` nenhum marcador fica entre o `jq`
e o `exit 0` do fast path de imagem: esse caminho emite só `1/5`.

## Regressões (exit 0 em todas)

| Suíte | Contagem |
|---|---|
| `bash executor/tests/pipeline-source-github.test.sh` | 89/89 |
| `bash executor/tests/pipeline-cargo-gates.test.sh` | 16 checks, 0 failures |
| `bash executor/tests/pipeline-build.test.sh` | 29/29 |
| `bash executor/tests/pipeline-restart-hub.test.sh` | 7 checks, 0 failures |

## Validação estática

- `bash -n` nos cinco arquivos (helper + quatro stages): exit 0 em cada um;
  `bash -n` no teste: exit 0.
- `git diff --check`: exit 0 (zero achados).
- `git status --short` / `git diff --name-only`: só os owner paths acima.
- `grep` por `(echo|printf)...PROGRESS` nos stages: zero achados; a única
  escrita de `PROGRESS` é o `printf ... >&2` do helper.

## Ressalvas

- Fases condicionais (espera de commit no source, publish no build) emitem seu
  marcador mesmo quando não há trabalho: a contagem é fixa por stage para manter
  `total` constante e `n` monotônico. É o comportamento esperado pelo contrato.
- Não houve disparo de pipeline nem leitura/alteração de stack viva: a prova é
  estática (contrato + suítes + `bash -n`), sem deploy.

## Fix round 1 (review) — findings do reviewer

1. Important: `pipeline-cargo-gates.sh:152-162` emite 3/5 e 4/5 juntos antes de uma única execução longa; 5/5 só depois. Reposicionar para acompanhar apt, compile e execução reais.
2. Important: `TODO.md:496,505` — relato CF-1 corrompido e BAN-LIST incorporou o restante; restaurar CF-1 de `git show 2a4c417:TODO.md` e reescrever a seção da frente sem truncamento.

## Fix round 1 — execução (medido)

### Finding 1 — fases reais do cargo-gates

RED antes do fix: `bash executor/tests/pipeline-progress-markers.test.sh` →
**exit 1**, `CHECKS=57 FAILS=8`. Falhas medidas: helper não copiado para o
volume, redirecionamento de stdin ausente, `test_script` sem source do helper,
três marcadores dentro do container (obtido 2, esperado 3), helper ausente no
volume, ordem diferente, `4/5` não depois do compile e `5/5` não depois da suíte.

Mudança: o helper é copiado para o volume antes do `docker run` principal via
`docker run -i --rm -v "$VOLUME:/work" "$GIT_IMAGE" sh -c 'cat > /work/pipeline-progress.sh' < "$SCRIPT_DIR/pipeline-progress.sh"`,
com falha alta se a cópia quebrar. Dentro de `test_script`, o helper é
sourceado de `/work/pipeline-progress.sh` e os marcadores passam a acompanhar
as fases reais: `3/5` após o `apt-get install`, `4/5` após `cargo test --no-run`,
`5/5` após `cargo test --lib --bins ...`. Os marcadores de host `3/5`, `4/5` e
`5/5` foram removidos. O container já roda com `>&2`, então esses marcadores
chegam ao stderr do host e ao live sink; a stdout do artefato segue intacta.

GREEN: `bash executor/tests/pipeline-progress-markers.test.sh` → **exit 0**,
`CHECKS=57 FAILS=0`. Ordem medida pelo teste focado (fake docker executa o
`test_script` com `apt-get`/`cargo` stubados):

1. `PROGRESS 1/5 validando artefato`
2. `PROGRESS 2/5 clonando fonte`
3. `STEP:apt`
4. `PROGRESS 3/5 instalando dependências`
5. `STEP:compile`
6. `PROGRESS 4/5 compilando testes`
7. `STEP:suite`
8. `PROGRESS 5/5 executando testes`

Asserções focadas verificadas individualmente: 3/5 antes do compile, 4/5 depois
do compile, 4/5 antes da suíte, 5/5 depois da suíte. Proibições mantidas: nenhum
marcador em stdout, em `$(...)` ou sob `>/dev/null`.

O stub de `executor/tests/pipeline-cargo-gates.test.sh` foi estendido para a
chamada de cópia do helper; a ordem esperada de chamadas passou a ser
`clone → helper-copy → cargo → cleanup`.

### Finding 2 — TODO corrompido

`git show 2a4c417:TODO.md > TODO.md` e reescrita apenas da seção final da
frente. Verificação: `git diff 2a4c417 -- TODO.md` → `@@ -494,3 +494,12 @@`,
**0 linhas deletadas**; só a seção nova foi acrescentada. A linha CF-1 voltou
ao texto integral da base e a BAN-LIST da frente ficou restrita a
push/merge/deploy, nervature, `/opt/stacks`, `.env`, compose, token, imagens
`hub-executor:*` e subagents.

### Comandos e contagens desta rodada

| Comando | exit | Resultado |
|---|---|---|
| `bash executor/tests/pipeline-progress-markers.test.sh` (RED) | 1 | `CHECKS=57 FAILS=8` |
| `bash executor/tests/pipeline-progress-markers.test.sh` (GREEN) | 0 | `CHECKS=57 FAILS=0` |
| `bash executor/tests/pipeline-source-github.test.sh` | 0 | 89/89 |
| `bash executor/tests/pipeline-cargo-gates.test.sh` | 0 | 16 checks, 0 failures |
| `bash executor/tests/pipeline-build.test.sh` | 0 | 29/29 |
| `bash executor/tests/pipeline-restart-hub.test.sh` | 0 | 7 checks, 0 failures |
| `bash -n` nos cinco arquivos + nos dois testes | 0 | 7/7 sem saída |
| `git diff --check` | 0 | zero achados |
| `git diff 2a4c417 -- TODO.md` | 0 | 0 deleções, 12 inserções |

Escopo: nenhum push, merge, deploy ou recreate; nenhuma imagem `hub-executor:*`
tocada; nenhum subagente despachado. Commit único mantido via `--amend` com
paths explícitos.
