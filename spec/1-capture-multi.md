Leia `~/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

# Spec 1 — Captura multi-fonte (GHCR + local)

## Contrato
- Implementar `executor/scripts/pipeline-capture-multi.sh`: executa os coletores existentes `pipeline-capture.sh` (GHCR) e `pipeline-capture-local.sh` (daemon local), valida o JSON de cada um e imprime exatamente um artefato JSON no stdout com o mesmo formato dos coletores (`image`, `digest`, `status`, `kind`, `ref`, `run_id`, `pipeline`, `stage`, `registry`).
- `CAPTURE_PREFER=local|registry`, default `local`. Se a preferida falhar, usar a outra (`reason=fallback`). Nenhuma válida → exit 1, stdout vazio. `CAPTURE_PREFER` inválido ou `EVENT_HUB_EVENT_ID` ausente → exit 64, stdout vazio e nenhum coletor invocado.
- Pontos de teste: `PIPELINE_CAPTURE_REGISTRY_CMD` e `PIPELINE_CAPTURE_LOCAL_CMD` (default: scripts ao lado do comando).
- Segredos apenas no ambiente dos subprocessos: nunca em argv, stdout ou stderr.
- Adicionar pipeline `anime-tracker-any` em `scripts/events.json` (capture multi → deploy) e documentar em `executor/README.md`. Pipelines existentes intactas.

## Owner paths (escrita permitida)
- `executor/scripts/pipeline-capture-multi.sh`
- `executor/tests/pipeline-capture-multi.test.sh`
- `scripts/events.json`
- `executor/README.md`
- `TODO.md` (status)

## Ban-list (não tocar)
- `src/**`, `executor/src/**`, `executor/scripts/pipeline-capture.sh`, `executor/scripts/pipeline-capture-local.sh`, `executor/scripts/deploy.sh`, `front/**`, `docs/superpowers/**`, `spec/**`, pipelines já existentes em `scripts/events.json`, git remoto (nao fazer push).

## Critério de aceite
1. Teste novo em `executor/tests/pipeline-capture-multi.test.sh` cobre: ambas ok (preferência local e registry), fallback nos dois sentidos, nenhuma fonte, JSON malformado, preferência inválida sem chamar coletores, `EVENT_HUB_EVENT_ID` ausente, segredo fora de argv/stdout/stderr, forma do JSON.
2. `bash -n` nos dois scripts e teste verde com placar `0 failures`.
3. `jq empty scripts/events.json` e jq da pipeline nova com stage de captura correto e env contendo `PIPELINE_IMAGE`, `DEPLOY_IMAGE`, `LOCAL_IMAGE_CANDIDATES`, `CAPTURE_PREFER`.
4. `executor/README.md` documenta o comando e as variáveis.
5. Commits convencionais, um artefato por commit; `git status` limpo ao final da sua frente.

## Plano
`docs/superpowers/plans/2026-12-06-capture-multi.md` — siga as tarefas 1 e 2. A tarefa 3 é do gestor/reviewer.
