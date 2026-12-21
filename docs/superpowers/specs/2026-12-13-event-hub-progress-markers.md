# Spec 1/1 — marcadores PROGRESS nos stages da event-hub

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Base: `2a4c417` (branch `feat/event-hub-progress-markers`, worktree `/home/ravi/projects/.worktrees/media-progress-markers`).

## Contrato

Implementar o plano `docs/superpowers/plans/2026-12-13-event-hub-progress-markers.md`, seguindo o design `docs/superpowers/specs/2026-12-13-event-hub-progress-markers-design.md`.

Canal medido: `step.output` = stdout+stderr, mas o artefato JSON é parseado apenas de `stdout`; marcadores devem ir para **stderr** para não corromper o artefato. A CLI já parseia `PROGRESS n/total label` do live output.

## Owner paths

- `executor/scripts/pipeline-progress.sh` (novo)
- `executor/scripts/pipeline-source-github.sh`
- `executor/scripts/pipeline-cargo-gates.sh`
- `executor/scripts/pipeline-build.sh`
- `executor/scripts/pipeline-restart-hub.sh`
- `executor/tests/pipeline-progress-markers.test.sh` (novo)
- `TODO.md`
- `.superpowers/sdd/event-hub-progress-markers/report.md`

## Ban-list

- Não tocar nervature, `/opt/stacks`, `.env`, compose, tokens nem imagens `hub-executor:*`.
- Não fazer push, merge, deploy, recreate de container — deploy é do gestor após o review.
- Nenhum marcador em stdout; nenhum dentro de `$(...)`, `>/dev/null` ou após o JSON/`exit` final.
- Não despachar subagents (você é o executor).

## Critério de aceite

1. Helper com `progress(n,total,label)` escrevendo exatamente `PROGRESS n/total label\n` na stderr e nada na stdout; falta do helper falha alto.
2. Contract test com RED medido na base (zero marcadores) e GREEN depois, com contagens 5/5/5/4, `n` monotônico, total constante, labels não vazios e stdout intacto.
3. `bash -n` nos cinco arquivos e `git diff --check` limpos; diff só nos owner paths.
4. Report com comandos, exit codes e contagens MEDIDOS; commit único com paths explícitos; sem push/merge/deploy.
