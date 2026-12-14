# Report — retire-provision-shells (branch `feat/retire-provision-shells`, base `aa6a250`)

Aposentadoria dos shells de provision/verify do media-stack, com o caminho de
provision já servido pelo stage builtin `setup-apply` do executor nos três hubs
conhecidos (local 8097, anime2 e container plex). Nenhum arquivo de nervature foi
tocado; `setup.sh`, `pipeline-sync-stack.sh` e `/opt/stacks` ficaram intocados.

## O que saiu (15 arquivos, `git rm`)

Scripts:
- `executor/scripts/pipeline-provision-stack.sh` (3002 linhas)
- `executor/scripts/pipeline-verify-stack.sh` (246 linhas)

Testes dedicados (13):
- `executor/tests/pipeline-provision-anime-indexers.test.sh`
- `executor/tests/pipeline-provision-compose-host.test.sh`
- `executor/tests/pipeline-provision-env-unbound.test.sh`
- `executor/tests/pipeline-provision-failure-summary.test.sh`
- `executor/tests/pipeline-provision-host-binds.test.sh`
- `executor/tests/pipeline-provision-progress.test.sh`
- `executor/tests/pipeline-provision-single-dir.test.sh`
- `executor/tests/pipeline-provision-sudo.test.sh`
- `executor/tests/pipeline-provision-test-inputs.test.sh`
- `executor/tests/pipeline-provision-vpn-notty.test.sh`
- `executor/tests/pipeline-provision-zero-config.test.sh`
- `executor/tests/pipeline-verify-stack.test.sh`
- `executor/tests/pipeline-verify-local.test.sh`

Total: 16 arquivos no commit (15 deleções + o teste de sync reescrito), 4989
deleções e 9 inserções.

## O que ficou e por quê

- `executor/scripts/pipeline-sync-stack.sh` + `pipeline-sync-stack.test.sh` e
  `pipeline-sync-local.test.sh` — é o deploy de produção do anime2 via
  `scripts/events.json` (pipeline `media-stack`); o sync de produção do engine
  está implementado e testado com fakes, mas ainda sem prova em run real gated.
- `executor/tests/pipeline-writable-root.test.sh` — o arquivo cobria provision
  (seção A) **e** sync (seção B); a seção A saiu com o shell e a B ficou, agora
  com 7 checks (antes 19). Editar foi a alternativa menos destrutiva a deletar a
  suíte inteira e perder a cobertura de promoção da cópia gravável.
- `setup.sh` — uso manual interativo continua; o comentário `setup.sh:20` ainda
  cita o mecanismo do shell antigo por nome (ban-list, não editado).
- `executor/scripts/{capture,build,gates,restart,source-github,...}.sh` e suas
  suítes — fora de escopo.
- `nerv.json` — os stages seguem com os nomes `provision`/`verify`, mas apontando
  para ações builtin sem `command` (contrato medido em `provision-yaml` 63/0).
- `scripts/ci-local.sh` — não enumera suítes de teste; nenhuma edição foi
  necessária. `scripts/e2e-provision.sh`, `e2e-provision-guard.sh`,
  `.github/workflows/*` e `provision.yaml` também não referenciavam os deletados.

## Referências históricas remanescentes (não reescritas, por contrato)

- `TODO.md` — 29 linhas em seções históricas já `[done]` (implementação do
  provision/verify, indexers, progresso, guarda D2-A, env-unbound, single-dir,
  binds, vpn-notty). Nenhuma é caminho vivo: todas narram trabalho concluído.
  Fechamento vivo registrado na entrada `RS1` da frente.
- `setup.sh:20` — comentário comparando com o mecanismo do shell antigo.
- `docs/superpowers/specs/2026-12-13-nginx-port-80-design.md:32` — spec histórica
  citando linhas consumidoras do verify.
- `docs/superpowers/specs/2026-12-13-retire-provision-shells.md` — a própria spec.

Grep final (`grep -rln 'pipeline-provision-stack\|pipeline-verify-stack\|pipeline-provision-'`):
zero referências em `executor/`, `scripts/`, `provision.yaml`, `nerv.json` e docs
operacionais; só os quatro pontos históricos acima.

## Medições

Antes (mesmo worktree, `aa6a250` limpo): `provision-yaml` 63/0, `provision-e2e`
109/0, `pipeline-sync-stack` 8/0, `pipeline-sync-local` 16/0,
`pipeline-writable-root` 19/0.

Depois (com as deleções aplicadas): `provision-yaml` 63/0, `provision-e2e`
109/0, `pipeline-sync-stack` 8/0, `pipeline-sync-local` 16/0,
`pipeline-writable-root` 7/0 (perdeu os 12 checks de provision, manteve os 7 de
sync). `bash -n` limpo nos `.sh` tocados e `git diff --check` sem saída.

## Riscos / concerns

- Nenhuma prova em run real de que todo consumidor externo do repo (fora dele)
  deixou de invocar os dois shells; dentro do repo, o grep acima fecha. O
  `pipeline-sync-stack.sh` continua sendo o caminho de deploy de produção até o
  sync do engine passar num run real gated.
- Perda de cobertura: os 13 testes removidos cobriam comportamentos exclusivos
  do shell (sudo/keepalive, progresso de seções, binds, env-unbound). O equivalente
  no engine é coberto pelas suítes do nervature, não por este repo.

## Fix 2026-12-14

`TODO.md` (RS1) tinha o Step 3 em duplicata — a linha `[x] done` com as contagens
e uma `[ ] pending` residual logo abaixo. A linha pendente foi removida; a entrada
`done` intacta é a única fonte de status. Nenhum script ou teste tocado.
