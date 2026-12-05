# TODO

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

- [ ] Task 1 — config/schema/reconcile de pipelines (event-hub)
- [ ] Task 2 — camada DB de runs/steps/attempts (event-hub)
- [ ] Task 3 — worker do motor com retry/outputs/recovery (event-hub)
- [ ] Task 4 — gatilho por activity e API manual (event-hub)
- [ ] Task 5 — API de leitura de pipelines/runs (event-hub)
- [x] Task 6 — done — render do media-stack com `pipelines` — prova: teste vermelho antes (4 falhas/erro, 2 ok), depois `python3 -m unittest scripts/tests/test_events_render.py` 6/6 OK; `--deploy` gera 14 tópicos (11 base + 3 observáveis), pipeline `anime-tracker` com `capture`/`deploy` e env exato nas duas etapas (incluindo `PIPELINE_IMAGE`/`PIPELINE_NAME`/credenciais na captura, corrigido após o rollout), `pipeline-poll` sem tópico sobrevive ao prune, nenhum subscriber estático; sem `--deploy` byte-idêntico; `bash executor/tests/deploy.test.sh` 59/59, `bash executor/tests/pipeline-capture.test.sh` 45/45, `bash scripts/tests/pipeline-env.test.sh` 20/20; boot do hub com config renderizada aceito (14 tópicos, 1 pipeline)
- [ ] Task 7 — rollout no anime2 e prova

Depois: M2b UI, M2c build/conectores, M2d secret por etapa. Blue/green no backlog P2 #18.
