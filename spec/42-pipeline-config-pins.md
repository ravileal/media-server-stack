# 42 — Configuração, eventos e pins da pipeline (F1.2/F1.3/F1.5/F1.6/F1.7)

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar. Contexto:
`/home/ravi/projects/specs/media-stack/pipeline-rollout-plan.md` (rev. 6) e
`/home/ravi/projects/specs/media-stack/pipeline-publish-contract.md` (seção 1
e 3.1, exceto scripts em executor/scripts/). Nesta worktree/branch
`feat/pipeline-config` implemente a camada de configuração/eventos/pins:
- `scripts/events.json` e `scripts/events-render.py`/`nerv.json`: remover
  `PIPELINE_PUBLISH`/`PIPELINE_PUBLISH_TAG` e alvos `:local` dos builds comuns
  (`anideck`/`event-hub`); definir pipelines/estágios de release explícitos por
  input (`channel=stable|prerelease`, versão/commit/ref), estágios separados
  publish → smoke → promote → prune, sem publish em build comum e sem activity
  de publish/promote/prune; política sem rotina automática; usar os nomes reais
  dos scripts entregues no develop (pipeline-publish-image/promote/smoke/
  prune, pipeline-package-build/publish/prune, `hub-deploy.sh`);
- `provision.yaml`, `setup.sh`, `docker-compose*.yml`: pins de produção por
  versão/digest (sem `:local`/`latest` mutável silencioso), dev-only explícito
  para `translator:latest` local (corrigir `pull_policy: always` conflitante),
  `wg-mock`/`liveplay:source`/fallback `anideck-api:local` fora do provision de
  produção, `ffmpeg-tools:local`/`hub-executor:local` documentados e smoke;
  `HUB_PULL_POLICY` coerente com digest/tag imutável; `hub-deploy.sh` como
  self-deploy do hub (sem `pipeline-restart-hub.sh` como prod);
- testes do escopo: `scripts/tests/test_events_render.py`, `pipeline-env.test.sh`,
  `provision-yaml.test.sh`, `provision-e2e.test.sh`, `player-version.test.sh`,
  `compose-hub-env.test.sh` e novos testes necessários; provar antes/depois e
  negativos (pre-release não altera estável, `:local`/`latest` rejeitados no
  provision de produção, nenhuma activity periódica de publish).
Não alterar `executor/scripts/deploy.sh` nem `pipeline-restart-hub.sh`/
`hub-deploy.sh` (outra frente); se precisar de contrato de env novo, documente
em `executor/README.md` sem editar os scripts. Rodar suíte, commitar caminhos
explícitos na branch, sem push/merge/deploy. BAN-LIST: `git add -A`,
`/opt/stacks`, segredos, publicar release real.
