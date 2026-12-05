# TODO — ffmpeg externo (media-stack)

| # | Item | Status | Prova |
|---|---|---|---|
| 1 | Imagem tools + compose + setup.sh | done | 38b42c3, 33/33 checks, review limpo |
| 2 | Translator usa FFPROBE_BIN e perde binários locais | done | 9f2c646, 5/5 testes, imagem 545 MB |
| 3 | Gate, merge e limpeza da worktree | done | build tools 222 MB, player 173 MB, translator 545 MB, check 33/33 |

## M1 — pipeline do anime-tracker (imagem externa)

Spec: `docs/superpowers/specs/2026-12-05-pipeline-anime-tracker-design.md`
Plano: `docs/superpowers/plans/2026-12-05-pipeline-anime-tracker.md`

- [x] Task 1 — done — render da cadeia (`pipeline.requested` / `pipeline.deployable`) — prova: `python3 -m unittest scripts/tests/test_events_render.py -v`, 3 PASS; no flavor plex sem anime, sem `--deploy` 11 tópicos e render byte-idêntico ao arquivo sem o bloco, com `--deploy` 13 tópicos
- [x] Task 2 — done — `pipeline-capture` (digest no registry, sem socket) — prova: `bash executor/tests/pipeline-capture.test.sh`, 45/45 checks (sucesso com Basic e com token anônimo, 64 sem imagem/run_id/tag local, 1 em auth/manifest e credencial parcial, token ausente de argv/stdout/stderr, Accept de index+list, scope no request)
- [x] Task 3 — done — login no `deploy.sh` — prova: `bash executor/tests/deploy.test.sh`, 42/42 checks (ordem login → pull → up, banner do login fora do stdout, token só no stdin e ausente de argv/stdout/stderr, sem credenciais o fluxo não muda, 64 sem serviço, 64 sem `DEPLOY_STACK_DIR`, 1 na falha do pull; path rewriting dos `-f` para os caminhos do host e host link do diretório do projeto dentro do executor)
- [x] Task 4 — done — setup, compose, `.env` e docs — prova: `bash -n setup.sh` e dos dois scripts sem saída; render no flavor headless+anime com `--deploy` exit 0 e 18 tópicos, incluindo `pipeline.requested`/`pipeline.deployable`; `docker compose -f docker-compose.yml -f docker-compose.hub.yml config` (DEPLOY_AUTO=1) exit 0 com os quatro nomes do pipeline e `DEPLOY_STACK_DIR` em `--executor-env`; preflight do hub falha cedo sem `--executor-stack-dir` e lê `HUB_IMAGE` do `.env`; `grep -q 'DEPLOY_REGISTRY_TOKEN=<oculto>' setup.sh` exit 0
- [x] Task 5 — done — rollout no `anime2` e provas — hub `event-hub:local` (o 1.13.1 publicado não conhece `--executor-stack-dir`), activity `pipeline-poll` publica, captura resolve o digest do GHCR e `deploy` entrega `deploy: unchanged`; `anime2-anime-tracker` estável em `CreatedAt 2026-12-05T20:21:23Z` entre execuções, com `/data` em `/opt/stacks/anime2/anime-data` e os demais containers intocados. Correções ao vivo que fecharam o rollout: `6059fa7` (resolve compose paths against the host stack dir), `2953fbf` (link the host project dir inside the executor), `5d2b64b` (reuse the setup compose paths for a stable config hash), `ad05e99` (pass the host stack dir and guard the hub image). O hub que roda é build local do fonte do `event-hub`, commit `d856e52`, branch `feat/front-react`, buildado com `HUB_IMAGE=event-hub:local HUB_DIR=/home/ravi/projects/event-hub`; um release publicado futuro deve substituí-lo. Pendente só a prova de `recreated` ao vivo (depende de um push novo no CI; o caminho está pinado pelo teste com docker stub)

## M2 — motor genérico de CD

Spec M2a: `docs/superpowers/specs/2026-12-05-pipeline-engine-m2a-design.md`
Plano M2a: `docs/superpowers/plans/2026-12-05-pipeline-engine-m2a.md`

- [x] Task 1 — done — config/schema/reconcile de pipelines (event-hub) — prova: `cargo test --test pipelines_config` 13/13, tabelas + índice parcial testados, upsert idempotente, prune desabilita sem apagar, gate aceita config só com `pipelines`
- [x] Task 2 — done — camada DB de runs/steps/attempts (event-hub) — prova: `cargo test --test pipelines_db` 10/10, claim atômico, 1 running por pipeline, replay por `trigger_key`, recovery; full suite 280
- [x] Task 3 — done — worker do motor com retry/outputs/recovery (event-hub) — prova: `cargo test --test pipeline_worker` 15/15, retry→sucesso com output publicado uma vez, timeout, lock e supervisão à prova de panic (run e step fechados); full suite 306
- [x] Task 4 — done — gatilho por activity e API manual (event-hub) — prova: `cargo test --test pipelines_trigger` 7/7, slot `activity:...` não sequestrável por payload, `publish_event` intacto, POST manual 202/404/400; full suite 301
- [x] Task 5 — done — API de leitura de pipelines/runs (event-hub) — prova: `cargo test --test pipelines_api` 4/4 com ordens e 404/erros; full suite 305
- [x] Task 6 — done — render do media-stack com `pipelines` — prova: teste vermelho antes (4 falhas/erro, 2 ok), depois `python3 -m unittest scripts/tests/test_events_render.py` 6/6 OK; `--deploy` gera 14 tópicos (11 base + 3 observáveis), pipeline `anime-tracker` com `capture`/`deploy` e env exato nas duas etapas (incluindo `PIPELINE_IMAGE`/`PIPELINE_NAME`/credenciais na captura, corrigido após o rollout), `pipeline-poll` sem tópico sobrevive ao prune, nenhum subscriber estático; sem `--deploy` byte-idêntico; `bash executor/tests/deploy.test.sh` 59/59, `bash executor/tests/pipeline-capture.test.sh` 45/45, `bash scripts/tests/pipeline-env.test.sh` 20/20; boot do hub com config renderizada aceito (14 tópicos, 1 pipeline)
- [x] Task 7 — done — rollout no anime2 e prova — hub `event-hub:local` rebuilt do fonte com o motor, subscribers M1 aposentados (`active=0`), `pipeline-poll` com `action=run_pipeline`; run 2 `succeeded` com `capture`+`deploy` (1 tentativa cada, `deploy: unchanged`), run 3 manual `succeeded`; `CreatedAt`/imagem do tracker = `sha256:27ca9cd1e0…` igual ao `ghcr.io/...:latest`; `http://anime2.ravipc-cachy.local/tv/series/1` → 200; `cargo test` completo verde em 3 rodadas consecutivas. Dois furos achados no rollout fechados: `52d6d85` (env do capture no render) e `e32c036` (`EVENT_HUB_EVENT_ID` no worker).

Depois: M2c build/conectores, M2d secret por etapa, M2b UI por último. Blue/green no backlog P2 #18.

## M2c — conectores e build

Spec: `docs/superpowers/specs/2026-12-05-pipeline-connectors-m2c-design.md`
Plano: `docs/superpowers/plans/2026-12-05-pipeline-connectors-m2c.md`

- [x] Task 1 — done — contrato de artefato no hub (event-hub) — prova: `cargo test --test pipelines_artifact` 4/4 (RED por compilação, depois GREEN), artefato gravado na step e repassado como `EVENT_HUB_ARTIFACT`, API expõe `artifact`, suíte completa 311
- [x] Task 2 — done — conectores registry e Docker local (media-stack) — prova: `pipeline-capture.test.sh` 45/45, `pipeline-capture-local.test.sh` 39/39, contrato `image` exato nos dois, token ausente de argv/stdout/stderr, candidato local por `Created` mais recente, sem imagem → exit 1
- [x] Task 3 — done — conector GitHub (media-stack) — prova: `pipeline-source-github.test.sh` 82/82 (fake git + negativos: no-ref, empty-remote, bad-commit, clone-fail, token leak), commit determinístico via `rev-parse HEAD` após clone, peeled tags, token scoped por URL
- [x] Task 4 — done — build e consumo pelo deploy (media-stack) — prova: `pipeline-build.test.sh` 19/19, `deploy.test.sh` 68/68 (override com artefato, comportamento anterior sem override, falha), `pipeline-capture.test.sh` 45/45, `pipeline-capture-local.test.sh` 39/39, `pipeline-source-github.test.sh` 82/82
- [x] Task 5 — done — declaração no render e provas (media-stack) — prova: `python3 -m unittest scripts/tests/test_events_render.py` 9/9 OK; `--deploy` declara os pipelines `anime-tracker`, `anime-tracker-source` e `anime-tracker-local` com stages e envs exatos; `--pipelines` filtra; `DEPLOY_AUTO=0` byte-idêntico; `bash executor/tests/deploy.test.sh` 68/68, `bash executor/tests/pipeline-capture.test.sh` 45/45, `bash executor/tests/pipeline-capture-local.test.sh` 39/39, `bash executor/tests/pipeline-source-github.test.sh` 82/82, `bash executor/tests/pipeline-build.test.sh` 19/19, `bash scripts/tests/pipeline-env.test.sh` 20/20; `bash -n setup.sh` sem saída
