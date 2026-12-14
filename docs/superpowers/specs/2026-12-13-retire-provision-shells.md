# Spec — aposentadoria dos shell de provision/verify

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Base: `aa6a250` (branch `feat/retire-provision-shells`, worktree `/home/ravi/projects/.worktrees/media-retire-shells`). O pipeline `setup-apply` já roda builtin nos três hubs conhecidos (local 8097, anime2 e container plex, verificados no DB de cada um em 2026-12-14); o engine está mergeado e publicado.

## Contrato

Remover do repo, com seus testes dedicados:
- `executor/scripts/pipeline-provision-stack.sh`
- `executor/scripts/pipeline-verify-stack.sh`
- `executor/tests/pipeline-provision-*.test.sh` (todos), `executor/tests/pipeline-verify-stack.test.sh`, `executor/tests/pipeline-verify-local.test.sh`

Manter intocados (fora de escopo, com motivo):
- `executor/scripts/pipeline-sync-stack.sh` e seus testes — ainda é o deploy de produção do anime2 (`scripts/events.json` pipeline `media-stack`); o sync de produção do engine está implementado e testado com fakes, mas sem prova em run real gated, então o shell fica como caminho de produção até essa prova.
- `setup.sh` — uso manual interativo continua.
- Demais `executor/scripts/*` (capture/build/gates/restart/source-github) e suites.

Atualizar referências vivas SEM reescrever histórico: `TODO.md` (fechar linhas vivas que ainda apontam os scripts como caminho atual), `scripts/ci-local.sh` se referenciar os testes removidos, e qualquer runner/lista de suítes que enumere arquivos deletados. Não editar reports/spec/planos históricos.

## Owner paths

- Deleções acima + `scripts/ci-local.sh` (só se listar os deletados), `TODO.md`
- `.superpowers/sdd/retire-provision-shells/report.md`
- `docs/superpowers/provision-parity.md` somente se existir neste repo (não vale o do nervature)

## Ban-list

- Não tocar nervature, `setup.sh`, `pipeline-sync-stack.sh`, `/opt/stacks`, `.env` de produção nem imagens `hub-executor:*`.
- Sem push/merge/publish/deploy; não despachar subagents.

## Aceite

- Grep final: nenhuma referência viva (scripts/CI/manifesto) aos três paths deletados fora de histórico (TODO antigo pode citar em contexto passado — aponte no report o que ficou e por quê).
- Contratos restantes verdes medidos: `scripts/tests/provision-yaml.test.sh`, `scripts/tests/provision-e2e.test.sh`, suítes do `pipeline-sync-stack` e `bash -n` nos `.sh` restantes tocados.
- Commit(s) com paths explícitos (deleções via `git rm`), `git diff --check` limpo, report nomeando exatamente o que saiu, o que ficou e por quê.
