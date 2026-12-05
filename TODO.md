# TODO

## M1 — pipeline do anime-tracker (imagem externa)

Spec: `docs/superpowers/specs/2026-12-05-pipeline-anime-tracker-design.md`
Plano: `docs/superpowers/plans/2026-12-05-pipeline-anime-tracker.md`

- [x] Task 1 — done — render da cadeia (`pipeline.requested` / `pipeline.deployable`) — prova: `python3 -m unittest scripts/tests/test_events_render.py -v`, 3 PASS; no flavor plex sem anime, sem `--deploy` 11 tópicos e render byte-idêntico ao arquivo sem o bloco, com `--deploy` 13 tópicos
- [x] Task 2 — done — `pipeline-capture` (digest no registry, sem socket) — prova: `bash executor/tests/pipeline-capture.test.sh`, 45/45 checks (sucesso com Basic e com token anônimo, 64 sem imagem/run_id/tag local, 1 em auth/manifest e credencial parcial, token ausente de argv/stdout/stderr, Accept de index+list, scope no request)
- [x] Task 3 — done — login no `deploy.sh` — prova: `bash executor/tests/deploy.test.sh`, 27/27 checks (ordem login → pull → up, banner do login fora do stdout, token só no stdin e ausente de argv/stdout/stderr, sem credenciais o fluxo não muda, 64 sem serviço, 1 na falha do pull)
- [x] Task 4 — done — setup, compose, `.env` e docs — prova: `bash -n setup.sh` e dos dois scripts sem saída; render no flavor headless+anime com `--deploy` exit 0 e 18 tópicos, incluindo `pipeline.requested`/`pipeline.deployable`; `docker compose -f docker-compose.yml -f docker-compose.hub.yml config` (DEPLOY_AUTO=1) exit 0 com os quatro nomes do pipeline e `DEPLOY_STACK_DIR` em `--executor-env`; preflight do hub falha cedo sem `--executor-stack-dir` e lê `HUB_IMAGE` do `.env`; `grep -q 'DEPLOY_REGISTRY_TOKEN=<oculto>' setup.sh` exit 0
- [x] Task 5 — done — rollout no `anime2` e provas — hub `event-hub:local` (o 1.13.1 publicado não conhece `--executor-stack-dir`), activity `pipeline-poll` publica, captura resolve o digest do GHCR e `deploy` entrega `deploy: unchanged`; `anime2-anime-tracker` estável em `CreatedAt 2026-12-05T20:21:23Z` entre execuções, com `/data` em `/opt/stacks/anime2/anime-data` e os demais containers intocados. Pendente só a prova de `recreated` ao vivo (depende de um push novo no CI; o caminho está pinado pelo teste com docker stub)

## M2 — motor genérico de CD

- [ ] spec (etapas declarativas, tabelas de run/step, build, conectores, UI)
