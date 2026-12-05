# TODO

## M1 — pipeline do anime-tracker (imagem externa)

Spec: `docs/superpowers/specs/2026-12-05-pipeline-anime-tracker-design.md`
Plano: `docs/superpowers/plans/2026-12-05-pipeline-anime-tracker.md`

- [x] Task 1 — done — render da cadeia (`pipeline.requested` / `pipeline.deployable`) — prova: `python3 -m unittest scripts/tests/test_events_render.py -v`, 3 PASS; sem `--deploy` 11 tópicos e render byte-idêntico ao arquivo sem o bloco, com `--deploy` 13 tópicos
- [x] Task 2 — done — `pipeline-capture` (digest no registry, sem socket) — prova: `bash executor/tests/pipeline-capture.test.sh`, 26/26 checks (sucesso, 64 sem imagem/run_id/tag local, 1 em auth/manifest, token ausente de argv/stdout/stderr, Accept de index+list, Basic/Bearer e scope no request)
- [ ] Task 3 — login no `deploy.sh`
- [ ] Task 4 — setup, compose, `.env` e docs
- [ ] Task 5 — rollout no `anime2` e provas

## M2 — motor genérico de CD

- [ ] spec (etapas declarativas, tabelas de run/step, build, conectores, UI)
