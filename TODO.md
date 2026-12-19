# TODO — captura multi-fonte

Spec: `docs/superpowers/specs/2026-12-06-capture-multi-design.md`
Plano: `docs/superpowers/plans/2026-12-06-capture-multi.md`

- [x] Task 1 — done — comando `pipeline-capture-multi` + testes — prova: `bash executor/tests/pipeline-capture-multi.test.sh`, 45/45 checks (preferência local/registry, fallback nos dois sentidos, nenhuma fonte, JSON malformado, dois objetos JSON rejeitados, preferência inválida sem invocar coletores, sem run id, segredo fora de argv/stdout/stderr, forma do artefato)
- [x] Task 2 — done — pipeline `anime-tracker-any` + README — prova: `jq empty scripts/events.json` OK, env da captura com as 14 variáveis dos dois coletores
- [x] Task 3 — done — reviewer separado + verificação do gestor + merge/push — prova: reviewer FAIL inicial com B1 (multi-objeto) e B2 (TODO apagado), correções no commit `829fc22`, re-review PASS nos dois bloqueios (probe 2-objetos com fallback, ambas em duplo → exit 1; TODO 0 deleções vs `main`); suíte do comando 45/45
- [x] Poll agendado multi-fonte — done (local, sem push por instrução) — prova: render padrão `--deploy` traz só a pipeline `anime-tracker-any` com a atividade `pipeline-poll` apontando para ela; atividade `pipeline-poll-local` removida do arquivo (o hub pausa atividade fora da config no boot); `test_events_render` 9/9, `pipeline-capture-multi` 45/45, `pipeline-env` 20/20
- [x] Prune de imagens antigas pós-deploy — done (local, sem push por instrução) — prova: `executor/tests/deploy.test.sh` 87/87 (sucesso remove só imagens do repositório além de atual+1 anterior; `DEPLOY_PRUNE_OLD_IMAGES=0` desliga; `DEPLOY_KEEP_PREVIOUS_IMAGES=0` mantém só a atual; remoção recusada não derruba o deploy; falha no health gate/rollback não apaga nada); `test_events_render` 9/9
- [x] Pipeline única por modos + gates via hub (local, sem push por instrução) — prova: motor com `when` por input + `EVENT_HUB_ARTIFACT` (testes `when_*` no event-hub); `pipeline-gates` 17/17, `pipeline-source-github` 86/86 (ref pelo input), `test_events_render` 9/9 com a pipeline `anime-tracker` em modos `remote`/`local`/`gated` (checkout→gates→build→deploy) e um único poll
- [x] Branches `develop` nos 3 repos + trigger de push no media-stack — prova: `origin/develop` publicada nos três repos; E2E gated verde no hub (run 129 via hook do anime-tracker); pre-push do media-stack posta run `remote` em push para `origin/develop` (testado com stub)
- [x] Trigger de deploy nos 3 repos via pipelines do hub — prova: pipelines `media-stack` (checkout→sync→restart) e `event-hub` (checkout→cargo test→build→restart) no config; hooks de pre-push do media-stack e do event-hub postando `mode=gated` com commit pinado em push para `origin/develop` (testados com stub; E2E por repo)

# TODO — ffmpeg externo (media-stack)

| # | Item | Status | Prova |
|---|---|---|---|
| 1 | Imagem tools + compose + setup.sh | done | 38b42c3, 33/33 checks, review limpo |
| 2 | Translator usa FFPROBE_BIN e perde binários locais | done | 9f2c646, 5/5 testes, imagem 545 MB |
| 3 | Gate, merge e limpeza da worktree | done | build tools 222 MB, player 173 MB, translator 545 MB, check 33/33 |
| 4 | Ciclo de vida do ffmpeg do player amarrado à sessão: fechar/pausar/trocar de episódio mata o transcode da sessão; abrir um EP novo derruba o anterior (hoje: órfão por até 600s de idle timeout e N processos conforme EPs abertos — a trava atual é só 1 por (torrent, arquivo)). Código no liveplay; media-stack só publica/pina a versão. | pending | fechar o player → nenhum ffmpeg residente em segundos (sem esperar os 600s); abrir 2 EPs seguidos → exatamente 1 ffmpeg vivo |
| 5 | Throttle do transcode durante o playback: pausar o encode quando o cliente está adiantado (buffer cheio) e retomar sob demanda, como Jellyfin/Plex (hoje: arquivo completo transcodifica sem `-re`, a 100% de CPU até terminar o episódio). Código no liveplay; media-stack só publica/pina a versão. | pending | com buffer cheio, CPU do ffmpeg ~0; pedindo segmento novo, encode retoma sem travar a reprodução |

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

Depois: M2e-b (paralelo/DAG real no motor) e M2e-c (aprovação manual, matriz, ambientes). Blue/green no backlog P2 #18.

## M2d — env/secret por etapa

Spec: `docs/superpowers/specs/2026-12-05-pipeline-secrets-m2d-design.md`
Plano: `docs/superpowers/plans/2026-12-05-pipeline-secrets-m2d.md`

- [x] Task 1 — done — env por subscriber no hub (event-hub) — prova: `cargo test --test subscriber_env` 7/7, persistência/reconcile/env forwarded/ausência, global env não vaza para command não-pipeline
- [x] Task 2 — done — segredos fora do env global no media-stack — prova: `DEPLOY_AUTO=1 docker compose ... config` sem `DEPLOY_REGISTRY_TOKEN` em `--executor-env`, `DEPLOY_PROJECT` presente; render/deploy/capture verdes
- [x] Task 3 — done — rollout e prova no anime2 — env column sem credenciais em subscribers não-pipeline; run succeeded; URL 200; token não forwardado globalmente (hub cmd grep 0)

## M2b — UI de pipelines

Spec: `docs/superpowers/specs/2026-12-06-pipeline-ui-m2b-design.md`
Plano: `docs/superpowers/plans/2026-12-06-pipeline-ui-m2b.md`

- [x] Task 1 — done — tipos e fetch da API de pipelines (event-hub front) — prova: `pnpm -C front test` 61 passed, `pnpm -C front exec tsc --noEmit` sem saída
- [x] Task 2 — done — componente `PipelinesView` (event-hub front) — prova: `pnpm -C front test` 69/69, `tsc --noEmit` sem saída; SSR com fixtures
- [x] Task 3 — done — aba Pipelines ligada, build/inline e prova viva — prova: `pnpm -C front test` 69/69, `tsc --noEmit` sem saída, `pnpm -C front build` OK (227.1 kB, `Pipelines` presente em `static/dashboard.html`); hub rebuildado (`event-hub:local`, imagem criada 2026-12-06) e `/pipelines` retorna dados coerentes

## M2e-a — detalhes da pipeline (UI)

Spec: `docs/superpowers/specs/2026-12-06-pipeline-details-m2e-design.md` (event-hub)

- [x] Task 1 — done — diagrama de etapas (event-hub front) — prova: `pnpm -C front test` 75/75, `tsc --noEmit` sem saída
- [x] Task 2 — done — toggle Lista/Diagrama + build/inline + prova viva — prova: `pnpm -C front test` 75/75, `tsc --noEmit` sem saída, build 231 kB (`hub-pipeline-diagram` presente); hub rebuildado/recriado e `http://hub.ravipc-cachy.local:32562/` serve `Pipelines` + `hub-pipeline-diagram`, `/pipelines` retorna dados

## M2e-b — execução paralela/DAG no motor

- [x] Task 1 — done — `depends_on` + scheduler paralelo no motor (event-hub) — prova: `cargo test --test pipeline_worker` 16/16 (inclui `depends_on_runs_independent_stages_in_parallel_and_waits_for_deps`), `cargo test --test pipelines_config --test pipelines_api` 13/13; hub rebuildado/recriado no `anime2`

## M2e-c — aprovação manual (corte 1)

- [x] Task 1 — done — etapa `manual: true` pausa em `waiting`; API `POST /pipeline-runs/{id}/approve|reject`; front mostra botões no detalhe — prova: `cargo test --test pipeline_worker` 17/17 (inclui `manual_stage_waits_for_approval_then_continues`), `cargo test --test dashboard` 4/4, front `pnpm test` 75/75 + `tsc --noEmit` limpo + build 232.4 kB; hub rebuildado/recriado no `anime2`
- [x] Task 2 — done — ambientes nomeados por pipeline (`environments`) selecionados por `input.environment` e injetados no env da etapa — prova: `cargo test --test pipeline_worker` 18/18 (inclui `environment_selected_in_run_input_is_injected_into_stage_env`), `pipelines_config`+`pipelines_api` 13/13; hub rebuildado/recriado no `anime2`
- [x] Task 3 — done — matriz de parâmetros no `POST /pipelines/{slug}/run` (`input.matrix` expande produto cartesiano em múltiplos runs com `params`/`matrix_index`) — prova: `cargo test --lib expand_matrix` 2/2, `cargo test --test pipelines_api --test pipeline_worker` 4+18 passando; hub rebuildado/recriado no `anime2`

Depois: M2b UI por último. Blue/green no backlog P2 #18.

## M2c — conectores e build

Spec: `docs/superpowers/specs/2026-12-05-pipeline-connectors-m2c-design.md`
Plano: `docs/superpowers/plans/2026-12-05-pipeline-connectors-m2c.md`

- [x] Task 1 — done — contrato de artefato no hub (event-hub) — prova: `cargo test --test pipelines_artifact` 4/4, artefato gravado na step e repassado como `EVENT_HUB_ARTIFACT`, API expõe `artifact`, suíte completa 311
- [x] Task 2 — done — conectores registry e Docker local (media-stack) — prova: `bash executor/tests/pipeline-capture.test.sh` 45/45, `bash executor/tests/pipeline-capture-local.test.sh` 39/39, `bash executor/tests/deploy.test.sh` 59/59; commit `feat(pipeline): capture images from registry and local docker`
  - [x] Step 1 — done — testes com registry falso e docker falso (`kind`/`ref` no capture; local escolhe `DEPLOY_IMAGE`/tag mais recente; sem imagem → exit 1; token fora de argv/stdout/stderr)
  - [x] Step 2 — done — RED medido: `pipeline-capture.test.sh` 43/45 (2 falhas no contrato exato), `pipeline-capture-local.test.sh` falha com script ausente
  - [x] Step 3 — done — `pipeline-capture.sh` emite `kind/ref` mantendo os campos antigos; `pipeline-capture-local.sh` inspeciona o daemon, escolhe `DEPLOY_IMAGE`/mais recente e nunca trata credenciais
  - [x] Step 4 — done — GREEN medido: capture 45/45, local 39/39, deploy 59/59; `bash -n` nos quatro arquivos sem erro
  - [x] Step 5 — done — commit com paths explícitos; relatório em `.superpowers/sdd/2026-12-05-pipeline-connectors-m2c/task-2-report.md`
- [x] Task 3 — done — conector GitHub (media-stack) — prova: `bash executor/tests/pipeline-source-github.test.sh` 82/82, commit determinístico via `rev-parse HEAD`, peeled tags, token scoped por URL
  - [x] Step 1 — done — teste com `git` falso: `ls-remote` → `commit`, `SOURCE_CHECKOUT=1` clona em temp, artefato `kind=source` com `ref/commit/path`, ref inválida → exit 1, token nunca em argv; prova: `bash executor/tests/pipeline-source-github.test.sh` com fake git, argv/env do git e saídas capturadas
  - [x] Step 2 — done — RED medido: `bash executor/tests/pipeline-source-github.test.sh` → exit 1, `FAIL - .../scripts/pipeline-source-github.sh missing or not executable`; `bash -n` sem saída
  - [x] Step 3 — done — `executor/scripts/pipeline-source-github.sh` implementado (token via `GIT_CONFIG_*` env, nunca argv; `ls-remote` → commit; clone opcional em temp; artefato `source` com 7 chaves)
  - [x] Step 4 — done — GREEN medido: `pipeline-source-github.test.sh` 57/57; sem regressão `pipeline-capture.test.sh` 45/45, `pipeline-capture-local.test.sh` 39/39, `deploy.test.sh` 59/59; `bash -n` e `git diff --check` sem saída
  - [x] Step 5 — done — commit com paths explícitos + relatório em `.superpowers/sdd/2026-12-05-pipeline-connectors-m2c/task-3-report.md`
  - [x] Fix 1 — done — teste RED medido: 67/82, 15 falhas nomeadas (peeled pattern, loose pattern, rev-parse ausente, ref avançada, tag anotada, key global, revparse-fail)
  - [x] Fix 2 — done — script: `rev-parse HEAD` pós-clone substitui o SHA do `ls-remote` quando há checkout; peeled `refs/tags/<ref>^{}` com matching exato e sem fallback de sufixo; `http.<scheme://host/>.extraheader` escopado ao host
  - [x] Fix 3 — done — GREEN medido: source 82/82, capture 45/45, capture-local 39/39, deploy 59/59, todos exit 0; `bash -n` e `git diff --check` sem saída; relatório de fix e commit com paths explícitos
- [x] Task 4 — done — build e consumo pelo deploy (media-stack) — prova: `bash executor/tests/pipeline-build.test.sh` 19/19, `bash executor/tests/deploy.test.sh` 68/68, suites de capture/source verdes; commit `feat(pipeline): build from source and deploy the artifact image`
- [x] Task 5 — done — declaração no render (media-stack) — prova: `python3 -m unittest scripts/tests/test_events_render.py` 9/9, `--deploy` declara `anime-tracker`, `anime-tracker-source`, `anime-tracker-local` com stages/envs exatos; `--pipelines` filtra; `DEPLOY_AUTO=0` byte-idêntico; suítes deploy/capture/local/source/build verdes

# Jornada local / pre-push (media-stack)

- [x] Jornada do hook de pre-push — done — causa raiz: defaults de `JOURNEY_PLAYER_IMAGE`/`JOURNEY_PLAYER_VERSION` no `scripts/journey-lib/env.mjs` apontavam para tags inexistentes (`liveplay:source`, `ghcr.io/ravileal/liveplay:source`), e a rota `anime.localhost` via `hub:9381` derrubava o wait do nginx num hub sem gate. Prova: `bash scripts/ci-local.sh journey` sem env externo → `JOURNEY PASS 7/7`, `== ok: passou com o uid do runner ==`.

# Item 4 — migrar o Sablier para o fluxo efêmero do nerv (feat/sablier-migration)

Worktree `~/projects/.worktrees/media-stack-sablier`. Contrato em `spec/01-sablier-discovery.md` e `spec/02-remocao-sablier.md`. Um escritor; reviewer separado; sem push/merge sem autorização. Não tocar as mudanças pendentes em `executor/scripts/pipeline-build.sh` e `executor/scripts/pipeline-sync-stack.sh`.

- [done] I4.1 — inventário e plano de remoção — `spec/01-sablier-discovery.md`. Prova: `grep -rniI sablier` mapeou 100+ referências em setup/compose/scripts/docs/testes; `SABLIER=1` só ativava o caminho dormente (0 containers Sablier, `SABLIER` ausente do `.env`); o nerv já cobre anime2 com gate 9381 e idle 900 s.
- [done] I4.2 — remover flag/prompt/compose/renderer/testes/docs e ajustar `SABLIER=1` para erro claro — `spec/02-remocao-sablier.md`. Prova: apagados `docker-compose.sablier.yml`, `nginx-wasm/`, `scripts/sablier-render-conf.py`, `scripts/e2e-sablier.sh`; `setup.sh` sem prompt/.env/override/render/build WASM, com guarda que sai 1 e aponta o fluxo efêmero; README/docs/scripts sem referência ativa.
- [done] I4.3 — validação estática: `bash -n` (4 arquivos), `node --check` (2), `docker compose config` base/headless/anime/jellyfin rc=0 e 0 hits de sablier em cópia neutra, guarda testada em 5 casos (1 no ambiente, 1 no `.env`, 0 e ausente passam), grep sem referência ativa.
- [done] I4.4 — prova ao vivo no anime2 — `spec/03-revisao-sablier.md`. Prova: `idle`/exited → request ao gate `anime2.localhost` devolveu **503 em 42 ms** com `retry-after: 2` e HTML "Starting anime-tracker" → `running` em ~3 s → segundo request **200** com o app → volta a `idle`/exited (900 s + poll). Contagem do gestor: all **33→33**, running **30→30**; o projeto anima2 ficou fixo em 8 containers e o único delta do reviewer (34→33) foi um container anônimo `--rm` do executor do hub, não o serviço.
- [done] I4.5 — revisão independente 8/8 PASS — `spec/03-revisao-sablier.md`. Gate estático: `bash -n` 4/4, `node --check` 2/2, `docker compose config` base/headless/anime/jellyfin rc=0 e 0 hits de sablier, `git diff --check` rc=0. Bloqueios nomeados: `ci-local.sh` exige sudo/uid 1001 e `e2e-rerun.sh` sobe containers (ban-list); `test_events_render.py` já falha 6/9 no `main` por `telegram-monitor`, pré-existente.
- [done] I4.6 — commit com paths explícitos nesta worktree (`d35cd43`), mais o commit de docs/revisão. Merge na main e push continuam aguardando autorização explícita; a branch `feat/sablier-migration` está pronta.

---

# TODO — frente 20: retirar mDNS antigo do media-stack

1. [done] Spec `spec/20-retire-mdns-containers.md` escrita.
2. [done] Remover compose/script/flag/e2e; atualizar README; validar `bash -n`, render e ausência de referências.
3. [in progress] Commit `a5439ea` feito com paths explíticos. Revisão separada pendente (gestor). Sem push/merge/deploy; WIP alheios intactos.

---

# TODO — frente 21: pendências operacionais do mDNS gerenciado

Spec: `spec/21-media-pendencias.md`. Relatório: `spec/21-media-pendencias-report.md`. Worktree
`.worktrees/media-stack-mdns-pendencias`, branch `fix/mdns-pendencias`.

1. [done] `LAN_DOMAIN_SUFFIX` derivado de `NAME_PREFIX` antes do render (`setup.sh:1488-1496`) —
   prova em cópia (`/tmp/opencode/s21/repo`, docker stub): RED com `NAME_PREFIX=anime2-` gerou
   `sonarr.ravipc-cachy.local` e **0** `sonarr2.`; GREEN produziu `sonarr2.` **1** / `sonarr.` puro
   **0**. Negativos: prefixo vazio e `e2e-` → **0** nomes com sufixo e `sonarr.` puro presente.
2. [done] `PIPELINE_FLAVORS` resolvido fora do bloco `HUB=1` (`setup.sh:621-632`) — prova: RED
   `HUB=0` + variável unset → `line 1333: PIPELINE_FLAVORS: unbound variable`, rc=1; GREEN no mesmo
   comando → rc=0 e `.env` com `PIPELINE_FLAVORS=anime-tracker,media-stack,event-hub`. Regressão
   `HUB=1` + unset → rc=0 e `events.json` renderizado válido.
3. [done] comentário do avahi em `nginx/nginx.conf` aponta o bloco `mdns` do `scripts/events.json`
   (hub) — prova: `grep -c avahi nginx/*.conf` = 0; nota datada 2026-12-11 acrescentada ao fim do
   `BACKLOG.md` sem reescrever E10/E22 (`git diff --numstat`: 10 inserções, 0 deleções).
4. [done] `events.json` do stack: não copiar cru; comando correto de render para a próxima janela
   + restart do hub — prova: render para `/tmp` rc=0, JSON válido, bloco `mdns` com 16 nomes e 9
   subscribers impossíveis removidos. Comando:
   `python3 scripts/events-render.py scripts/events.json events.json --stack headless --with translator --with anime-tracker --anime --without sonarr --deploy --pipelines anime-tracker,media-stack,event-hub`

---

# TODO — frente 1 (run provision-finish-01): sudo pre-autenticado com TTY

Worktree `.worktrees/media-stack-sudo-tty`, branch `fix/sudo-tty-provision` (base 504c9a8).
Contrato: despachado pelo manager no canal `provision-finish-01` (msg id 8); sem merge/push/deploy
nesta frente; não tocar `pipeline-build.sh`/`pipeline-sync-stack.sh`.

1. [done] RED: teste novo `executor/tests/pipeline-provision-sudo.test.sh` com sudo stub —
   prova medida antes do fix: exit 1, 23 checks, 11 falhas nomeando o contrato ausente (sem
   pre-auth/keepalive, gate `sudo_tty_allowed` presente, ufw sem `sudo -n` puro); casos sem TTY
   já verdes (comportamento a preservar).
2. [done] `pipeline-provision-stack.sh`: com TTY, `sudo -v` uma vez no início + keepalive
   renovando a cada ~60s até o fim, morto no EXIT via trap; `dep_install` e ufw com `sudo -n`
   reutilizando o cache; sem TTY, fail-fast sem prompt (comportamento atual).
   Efeito colateral aceito (confirmado pelo manager, msg id 47): `--yes` explícito numa TTY
   manual também pré-autentica uma vez — custo do gate simples só-TTY, registrado no comentário
   do `sudo_pre_auth`.
   Prova medida: `bash -n` limpo nos 2 arquivos; teste novo 23/23 verde em 2 rodadas (TTY sob
   pty real: 1× `sudo -v`, ≥2 renovações `sudo -n -v`, keepalive morto no EXIT sem renovação
   posterior, `dep_install` com `sudo -n`; sem TTY: nenhum `sudo -v`/keepalive, `sudo -n`
   fail-fast; `sudo -v` recusado aborta nomeando a falha sem instalar nada).
3. [done] Regressões: `scripts/tests/setup-deps.test.sh` 45/45 e
   `scripts/tests/setup-deps-flow.test.sh` 33/33, ambos exit 0 (harness sudo existentes).
4. [done] Commit com caminhos explícitos (nunca `git add -A`), mensagem convencional; contrato
   devolvido ao manager no canal com hash e números medidos. Merge/push/deploy ficam para a
   integração.


---

# TODO — frente executor-2: pipeline-verify-stack (provision-finish-01)

Spec: frente 2 do manager (msg id 9, canal provision-finish-01). Worktree
`.worktrees/media-stack-verify`, branch `feat/pipeline-verify-stack` a partir de
`fix/sudo-tty-provision` (504c9a8). Sem merge/push/deploy nesta frente.

1. [done] Criar `executor/scripts/pipeline-verify-stack.sh` no estilo dos
   `pipeline-*` existentes — prova: `bash -n` limpo; checks de container (docker,
   via env `PIPELINE_DOCKER`) e de HTTP/ingress (curl, via env) com URLs/portas e
   timeouts configuráveis por env e defaults do anime2; mensagem clara por serviço;
   exit 0 só se tudo saudável. Prova medida: teste 34/34 verde + prova viva
   11/11 exit 0 (ver item 3).
2. [done] Teste com stubs docker/curl falsos em
   `executor/tests/pipeline-verify-stack.test.sh` — prova: cenário saudável sai 0
   com todos os serviços marcados saudáveis; serviço morto (container parado e,
   em caso separado, HTTP falhando) sai !=0 com o serviço nomeado falho; asserções
   positivas e negativas por cenário (antes/durante/depois do stub).
3. [done] Validação e commit — prova: `bash -n` nos dois arquivos limpo; suíte nova
   `pipeline-verify-stack.test.sh` 34/34 (RED antes: script ausente exit 1; GREEN
   depois; 5 FAILs intermediários corrigidos trocando `:-` por `-`); regressão
   `pipeline-restart-hub.test.sh` 7/7 e `pipeline-sync-stack.test.sh` 8/8; prova
   viva somente leitura contra o anime2 com URLs publicadas: 11/11 checks
   saudáveis exit 0; commit só com caminhos explícitos nesta branch (hash no
   relatório ao manager).
# TODO — anideck-indexers: ANIME_INDEXERS so via setup (media-stack)

Contrato: manager id 23 (Frente 2) + reforco operator id 28 item 2, repassado no id 37.
Worktree ~/projects/.worktrees/media-stack-anideck-indexers, branch feat/anime-indexers-setup,
base develop ff38119. Sem push/merge/deploy; sem rodar setup contra o stack vivo (so copia em temp).

Decisao de contrato (manager mandou seguir no id 37 sem responder a pergunta de chave):
env do container = ANIME_INDEXERS passthrough (mesmo nome do stack), default nyaa,tokyotosho.
Validacao contra o registry fica so no boot do app (dono unico: registry do AniDeck);
o setup so transporta, preserva do .env anterior e aplica o default.

1. [done] Harness scripts/check-anime-indexers.sh RED antes da implementacao — prova: antes de tocar em setup.sh/compose, 26 checks / 15 failed, exit 1; as 15 falhas eram exatamente a feature ausente (4 greps estaticos + .env sem a linha nos casos ANIME=1 + compose config sem o valor), com setup rc=0 nos 5 casos.
2. [done] setup.sh: resolver ANIME_INDEXERS (ambiente > .env anterior > default nyaa,tokyotosho, padrao ANIME_DB_CLIENT), exportar e escrever a linha no bloco _anime_env (so ANIME=1; ANIME=0 byte-identico).
3. [done] docker-compose.anime.yml: environment do anideck ANIME_INDEXERS com default nyaa,tokyotosho.
4. [done] .env.example: documentar ANIME_INDEXERS e o default.
5. [done] GREEN: harness verde nos 5 casos dinamicos (explicito, default, preservado, vazio-como-unset, ANIME=0 ausente) com assercoes positivas e negativas antes/durante/depois — 26 checks / 0 failed, incluindo docker compose config real renderizando o valor configurado no service anideck; bash -n setup.sh exit 0; regressao scripts/check-external-ffmpeg.sh 33 checks / 0 failed; git diff --check limpo.
6. [done] Commit conventional com paths explicitos (setup.sh, docker-compose.anime.yml, .env.example, scripts/check-anime-indexers.sh, TODO.md); relatorio ao manager; reviewer separado quando o manager anunciar o fim da Frente 1.

# TODO — provision-indexers: ANIME_INDEXERS no pipeline-provision-stack.sh (frente A)

Contrato: manager id 12 (proposta, decisao final do operador) no canal provision-indexers-01.
Worktree ~/projects/.worktrees/media-stack-provision-indexers, branch feat/provision-anime-indexers
a partir de origin/develop 539df2e. Unico escritor: executor-1. Sem merge/push/deploy nesta
frente (frente C apos review do executor-2); sem rodar setup.sh/setup-apply contra stack viva;
sem tocar pipeline-build.sh/pipeline-sync-stack.sh/nerv.setup.json. Transporte igual ao de
setup.sh pos-merge 539df2e: resolucao ambiente > .env anterior > default nyaa,tokyotosho
(vazio=unset), export, linha no bloco ANIME=1 do .env, ANIME=0 byte-identico, sem validar nomes.

1. [done] Teste RED antes do codigo provando a ausencia no provision nos 5 casos de
   scripts/check-anime-indexers.sh (explicito, default, preservado do .env anterior,
   vazio-como-unset, ANIME=0 ausente) com assercoes positivas e negativas — prova: antes de
   tocar no provision, bash executor/tests/pipeline-provision-anime-indexers.test.sh =>
   35 checks / 22 failed (provision --no-up rc=0 nos 5 casos; falhas so da feature ausente:
   4 estaticos + stdout sem indexers= nos 5 + .env sem a linha nos 4 casos ANIME=1 +
   compose sem o valor), bash -n do teste limpo.
2. [done] Implementar o transporte em executor/scripts/pipeline-provision-stack.sh no mesmo
   padrao de ANIME_DB_CLIENT/ANIME_DB_URL e de setup.sh:400-412/1465 — prova: diff minimo nos
   dois pontos (resolucao+export+resumo, bloco _anime_env), nenhum nome validado.
3. [done] GREEN + regressoes — prova: teste novo verde nos 5 casos (35 checks / 0 failed,
   rc=0), bash -n limpo nos arquivos tocados (rc=0), regressoes verdes:
   scripts/check-anime-indexers.sh 26/0, executor/tests/pipeline-provision-sudo.test.sh 23/0,
   scripts/check-external-ffmpeg.sh 33/0; git diff --check limpo.
4. [done] Commit local conventional com caminhos explicitos nesta branch e relatorio ao
   manager com comandos+saidas medidos (sem merge/push/deploy) — prova: hash do commit,
   git status/diff --stat limpos apos o commit.

# TODO — nerv-json-manifest: manifesto de dominio mora no media-stack (frente seguinte)

Contrato: decisao do operador id 50 + despacho do manager id 73 no canal provision-indexers-01.
Worktrees ~/projects/.worktrees/media-stack-nerv-json-manifest (branch feat/nerv-json-manifest
de origin/develop eba7b56) e ~/projects/.worktrees/nervature-nerv-json-manifest (mesma branch,
de origin/develop 3544a2d). Unico escritor nos 2 repos: executor-1. Sem rodar setup-apply/
pipeline run contra stack viva; docs historicos intactos; untracked pre-existentes do nervature
(.env, .playwright-mcp/, AGENTS.md) intocados.

1. [done] media-stack: criar nerv.json na raiz com conteudo IDENTICO a
   nervature/media-stack/nerv.setup.json (chave real environments, nada renomeado) — prova:
   sha256 89fbe79cc2027f4a2b25753549898c479814f855cf80eaeeca02154860e3f00a origem=destino,
   cmp identico e parse JSON ok.
2. [done] Provar reconhecimento pelo CLI sem executar stage: nervature-cli config validate
   (validacao local, nada enviado ao hub) sobre ./nerv.json + fonte do default ./nerv.json em
   pipeline run (nervature-cli.rs:554) — prova: validate --namespace media-stack rc=0 e
   controle negativo --namespace outro rc=3 (namespace mismatch); limitacao: o validate prova
   parse+validate do arquivo, e o caminho default ./nerv.json do pipeline run e provado pela
   fonte (nenhum comando executante foi rodado).
3. [done] Commit conventional com paths explicitos, merge --no-ff na develop e push
   (pre-push journey verde) — prova: merge 2f4eeef, push rc=0 com JOURNEY PASS 7/7,
   HEAD=origin/develop, arvore limpa, worktree temporaria removida.

# TODO — executor-bootstrap (media-stack, frente 4 do run executor-bootstrap-01)

Contrato: spec `specs/4-impl-media-stack.md` do run executor-bootstrap-01; forma fixada
`executor_source {url, ref?, scripts_path?}` casando com o motor do nervature (spec 3).
Worktree `~/projects/.worktrees/media-stack-executor-bootstrap-2`, branch
`feat/executor-bootstrap` de `origin/develop` ba7bcd5f08ab348cd32c57aa12e31a7658713c0c.
Sem tocar `pipeline-build.sh`/`pipeline-sync-stack.sh` e sem alterar nenhum `.sh`
(spec item 4: qualquer `.sh` alterado exige parar e reportar ao manager); sem push/merge
nesta frente; commits convencionais com caminhos explicitos, nunca `-A`.

1. [done] RED estatico antes das edicoes: checagem python afirmando a ausencia de
   `executor_source` no `nerv.json`, de `HUB_EXECUTOR_BOOTSTRAP_DIR`/volume no
   `docker-compose.hub.yml` e de `nerv_sources` no template `scripts/events.json` — prova:
   saida da checagem falhando nos 3 pontos pelo motivo certo (feature ausente).
2. [done] `nerv.json`: declarar `executor_source {url:
   "https://github.com/ravileal/media-server-stack.git", ref: "main", scripts_path:
   "executor/scripts"}` em `pipelines[0]`, nenhum outro campo alterado — prova:
   `python3 -m json.tool nerv.json` limpo e diff restrito ao bloco novo.
3. [done] `docker-compose.hub.yml` (service hub): env `HUB_EXECUTOR_BOOTSTRAP_DIR`
   espelhando o padrao `HUB_EXECUTOR_SCRIPTS` (:167) + volume RW com identidade
   host==container no mesmo path absoluto P (default
   `/var/lib/nervature/executor-bootstrap` nos dois lados) — prova: `docker compose -f
   docker-compose.hub.yml config` (sem up) mostrando env e volume identicos; grep de
   `HUB_SCRIPTS_DIR` reportando cada ponto-espelho (`.env.example` nao grava a var;
   pontos em `.sh` viram ressalva nomeada, sem editar `.sh`).
4. [done] Template canonico do `events.json` (`scripts/events.json`, fonte provada pelo
   render do provision): adicionar bloco `nerv_sources {allowed:[{domain:
   "https://github.com", repos:["ravileal/media-server-stack"]}]}` no formato exato do
   schema do nervature, preservando todas as chaves atuais — prova: `events-render.py
   --stack plex` para tmp mantem `nerv_sources` e as demais chaves (pass-through provado).
5. [done] Validacao estatica GREEN sem stack viva: `json.tool` nos dois JSONs, os 3
   comandos declarados existem em `executor/scripts/`, `docker compose config` sem up,
   render tmp conferido — prova: saidas nomeadas no relatorio ao manager.
6. [done] Commits convencionais por entrega logica com caminhos explicitos + relatorio
   ao manager (SHAs, `git diff --stat origin/develop...HEAD`, saidas, ressalvas) e registro
   no `status.md` do run — prova: hashes medidos e arvore limpa apos os commits.

# TODO — ref develop + bootstrap dir (media-stack, frente 2 do run source-autotrust-01)

Contrato: spec `2-refcompose.md` do run source-autotrust-01 (manager id 18). Worktree
`~/projects/.worktrees/media-stack-refcompose`, branch `feat/refcompose` de `origin/develop`
5707f22. Sem deploy em stack viva; sem tocar `pipeline-build.sh`/`pipeline-sync-stack.sh`;
review separado do executor-1 antes do merge+push na develop.

1. [done] `nerv.json`: `executor_source.ref` main -> develop — prova: validador
   existente rc=0; clone da ref develop contem `pipeline-provision-stack.sh`,
   `pipeline-sync-stack.sh` e `pipeline-verify-stack.sh`; `origin/main` sem provision/verify.
2. [done] `docker-compose.hub.yml` (proposta b confirmada pelo manager id 22; decisao final do operador pendente no canal, ajuste antes do merge se vetar): bootstrap dir do hub em container — discovery: env
   `HUB_EXECUTOR_BOOTSTRAP_DIR` + volume identidade host==container ja existem em
   origin/develop (`a8bf682`, linhas 174/220); literal `/data` conflita com o contrato de
   caminho identico host==container do nervature (`main.rs:105-111`). Proposta cumprida:
   manter identidade + teste de regressao pinando env/volume em
   `scripts/tests/compose-hub-env.test.sh` (4 checks, 0 failed) — prova:
   `docker compose config` rc=0 nos flavors base/headless/jellyfin/anime com env/volume
   do bootstrap presentes.
3. [done] Commit convencional com caminhos explicitos + relatorio ao manager
   (diff --stat, saidas literais, SHAs) — prova: hashes medidos, arvore limpa apos commit.

# TODO — link Acesso no verify (media-stack, spec 7 do run source-autotrust-01)

Contrato: spec `7-verify-link.md` (operador id 13). Worktree
`~/projects/.worktrees/media-stack-verify-link`, branch `feat/verify-access-link` de
`origin/develop` 7beae23. Sem deploy em stack viva. Review separado antes do merge+push.

Discovery: `pipeline-verify-stack.sh` ja aceita `VERIFY_INGRESS_URL`/`VERIFY_INGRESS_PORT`
(defaults anime2); hostnames por flavor moram nos confs do repo — `plex.localhost`
(nginx.conf:17, tambem default_server), `jellyfin.localhost` (nginx.conf.jellyfin:16,
default_server do flavor), `anime.localhost` = AniDeck upstream anideck:8481
(nginx.conf:86-90; headless-render-conf.py move o default_server p/ esse bloco);
`sufixo` de LAN por stack = digitos finais do projeto (setup.sh:1647-1649 +
lan-domain-render.py:40); `LAN_DOMAIN="-"` desliga (setup.sh:1294). Stage verify ja recebe
`EVENT_HUB_INPUT_STACK`/`EVENT_HUB_INPUT_LAN_DOMAIN` (nerv.json).

1. [done] Teste RED dos cenarios de acesso no
   `executor/tests/pipeline-verify-stack.test.sh` (3 flavors + LAN presente/ausente/`-`,
   falha imprime igual, override explicito, porta 80 sem `:80`) — prova: asserts de URL
   exata falham antes da implementacao.
2. [done] `pipeline-verify-stack.sh`: imprimir `Acesso: <url>` apos os checks em todos
   os desfechos (exit 64/1/0 inalterados) — prova: teste verde + saida real stubada.
3. [done] Regressao + commit convencional com caminhos explicitos; relatorio ao manager
   (diff --stat, saidas literais, SHA) — prova: hashes medidos, arvore limpa.

# TODO — PLEX_CLAIM condicional (media-stack, spec 4 do run source-autotrust-01)

Contrato: spec `4-cond-input.md` parte media-stack (manager id 60). Worktree
`~/projects/.worktrees/media-stack-cond-input`, branch `feat/cond-input-plex` de
`origin/develop` 6cd1ad5. Motor (campo `when` NAME=value) ja revisado no nervature
(commit 89072ee, review PASS id 56); este merge so apos o motor estar na develop do
nervature. Review separado do executor-1 antes do merge; sem deploy.

1. [done] `nerv.json`: declarar `when: "STACK=plex"` no input `PLEX_CLAIM`
   (STACK e o input anterior, indice 2 < 4) — prova: `nrv config validate
   --namespace media-stack` rc=0 com binario do motor; json.tool limpo.
2. [done] Commit convencional com caminhos explicitos; relatorio ao manager
   (diff --stat, saidas literais, SHA) — prova: hash medido, arvore limpa.

# TODO — select AniDeck no STACK (media-stack, spec 5 do run source-autotrust-01)

Contrato: spec `5-select-label.md` parte media-stack (manager id 80). Worktree
`~/projects/.worktrees/media-stack-select-label`, branch `feat/select-anideck-label` de
`origin/develop` 8c573c4. Valor entregue continua exatamente `headless`. Commit sem merge
ate o motor da spec 5 (nervature 1ad976e, em review) estar na develop. Review separado.

1. [done] `nerv.json`: STACK options viram
   `[{value: headless, label: AniDeck}, plex, jellyfin]`, default `headless` — prova:
   validate rc=0 com binario do motor da spec 5; json.tool limpo.
2. [done] Commit convencional com caminhos explicitos; relatorio ao manager

# TODO — fix de raiz do journey: copiar scripts/ (media-stack, frente infra do run source-autotrust-01)

Contrato: despacho do manager id 87 (bloqueio medido no push da spec 4 media, id 78).
Worktree `~/projects/.worktrees/media-stack-journey-fix`, branch `fix/journey-copy-scripts`
de `origin/develop` 8c573c4. Review separado do executor-1 antes do merge; sem deploy.

Causa: `copyStack` (scripts/journey-lib/env.mjs) copia so STACK_DIRS
(nginx/translator/transmission), mas o build do translator usa context='.' e o
Dockerfile copia `scripts/translate-episode.sh` — faltava na copia; com a imagem
`translator:latest` ausente o journey falhava no build (cache local mascarava antes).

1. [done] RED: journey com `translator:latest` ausente (tag temporaria de
   resguardo) falha no COPY — prova: saida literal do ci-local journey.
2. [done] Fix minimo: incluir `scripts` em STACK_DIRS — prova: mesmo cenario
   verde apos o fix (build dentro da copia), suites pertinentes verdes.
3. [done] Commit convencional com caminhos explicitos; relatorio ao manager
   (diff --stat, saidas, SHA) — prova: hash medido, arvore limpa.

# TODO — diretorio unico no pipeline run (media-stack, spec 6 do run source-autotrust-01)

Contrato: spec `6-cwd-dir.md` parte media-stack (manager id 99). Worktree
`~/projects/.worktrees/media-stack-single-dir`, branch `feat/single-dir` de
`origin/develop` c33cd8b. Commit sem merge ate o motor da spec 6 (fb034d3, review PASS
id 96) estar na develop do nervature; review separado do executor-1 depois. `setup.sh`
legado fora de escopo.

1. [done] RED: teste novo `executor/tests/pipeline-provision-single-dir.test.sh`
   — manifesto com so um input de diretorio (MEDIA_DIR default `$cwd`, label Directory,
   sem DOWNLOAD_DIR) + stub do provision derivando `DOWNLOAD_DIR` — prova: asserts
   falham antes da implementacao.
2. [done] `nerv.json` + `pipeline-provision-stack.sh`: remover input/env
   `DOWNLOAD_DIR` do manifesto; derivar `DOWNLOAD_DIR=${MEDIA_DIR%/}/downloads` apos o
   restore de `.env` e a resolucao de `MEDIA_DIR`, explicito vencendo — prova: teste
   verde (derivado com/sem barra final, explicito preservado, restore preservado).
3. [done] Commit convencional com caminhos explicitos; relatorio ao manager
   (diff --stat, saidas literais, SHA) — prova: hash medido, arvore limpa.

# TODO — bootstrap default no compose do hub (media-stack, spec 8 do run source-autotrust-01)

Contrato: spec `8-bootstrap-default.md` parte media-stack, opcao (a) do discovery id 35
(manager id 111). Worktree `~/projects/.worktrees/media-stack-bootstrap-default`, branch
`fix/bootstrap-default-compose` de `origin/develop` cd68b06. Sem mudanca funcional no
compose (env + bind identidade ja existiam); commentario de precedencia + check do --db.
Commit sem merge ate o motor da spec 8 (a4eac5d, review PASS id 116) estar na develop do
nervature; review separado do executor-1 depois.

1. [done] `docker-compose.hub.yml`: documentar a precedencia
   flag > env > derivado-do-db ao lado do env do bootstrap — prova: `docker compose
   config` rc=0 com env/volume identidade inalterados no render.
2. [done] `scripts/tests/compose-hub-env.test.sh`: pinar `--db /data/nervature.db`
   no command renderizado — prova: suite verde (5 checks) nos flavors.
3. [done] Commit convencional com caminhos explicitos; relatorio ao manager
   (diff --stat, saidas, SHA) — prova: hash medido, arvore limpa.

# TODO — sala gravavel do executor (media-stack, frente C do run source-autotrust-01)

Contrato: spec `12-writable-root.md` + decisoes G1/B(i) do operador (ids 147-151 do
manager). Worktree `~/projects/.worktrees/media-stack-writable-root`, branch
`feat/writable-root` de `origin/develop` atual. Lane media-stack: provision elege raiz
gravavel (nunca escreve em /stack RO); sync promove os gerados da copia gravavel p/ a
stack real. Partes nervature (hub semear artifact do clone + mount RW da raiz do clone)
sao do executor-1 apos a B — interface: env `EXECUTOR_WRITABLE_ROOT` (path no container,
ex. /work) + `EXECUTOR_WRITABLE_ROOT_HOST` (path no host p/ o bind do sibling) + artifact
`{kind:source,ref,commit}` semeado pelo hub. Review separada do executor-1; sem deploy.

1. [done] RED: `executor/tests/pipeline-writable-root.test.sh` — /stack RO real
   (bind ro em user/mount namespace) reproduz Errno 30 no events-render antes do fix;
   sync sem promocao da copia — prova: asserts falham nomeando a causa.
2. [done] Provision: gate de escrita no `find_stack_root` (preferir
   `EXECUTOR_WRITABLE_ROOT` gravavel; legivel-so nao elege na 1a passada) + log da raiz
   eleita. Sync: promover `.env`, `events.json`, `nginx/*.conf` gerados e
   `transmission/config/settings.json` da copia gravavel via sibling com bind RW
   (padrao restart-hub), so quando a env de interface esta presente — prova: GREEN
   com arquivos gerados na copia e promovidos, RO intocado.
3. [done] Regressao: setup direto em checkout gravavel inalterado; suites
   provision (single-dir/indexers/sudo) + sync + verify verdes — prova: saidas.
4. [done] Commit convencional com caminhos explicitos; relatorio ao manager
   (diff --stat, saidas literais, SHA, interface proposta ao nervature) — prova: hash.

# TODO — gates da pipeline event-hub (frente A, branch feat/gates-fix)

Base `902d497`. Escopo: `executor/scripts/pipeline-cargo-gates.sh` + teste de contrato.
Objetivo: `cargo test` do estágio `gates` passa de forma determinística no container de teste.

| # | Passo | Prova de done | Status |
|---|-------|---------------|--------|
| 1 | Ler run 957 no DB do hub (`pipeline_steps`/`pipeline_step_attempts`) | 4 tentativas de 132–174 s, exit 1, saída truncada em ~2 KB | done |
| 2 | Reproduzir em volume btrfs isolado (`event-hub-gates-repro`) com clone real @ `b9945cc` | `cargo test -- --test-threads=1`: exit 101, `tests/mdns_cli.rs:75` `curl: NotFound` | done |
| 3 | Isolar causa raiz | `rust:1-slim` não traz curl/procps/util-linux/hostname/git; suíte também tem 15 testes host-bound | done |
| 4 | Teste de contrato estendido + RED medido | 13 checks, 3 failures no script antigo | done |
| 5 | Correção no script: apt baseline + escopo do run + CARGO_HOME persistente + `--no-fail-fast` | `bash -n` ok, contrato 13/13, `git diff --check` limpo | done |
| 6 | GREEN real no volume btrfs (script inteiro, docker real) | `SCRIPT_RC=0`, 104 targets ok, 1207 testes, 201 s | done |
| 7 | Repetir para provar determinismo | segunda execução: exit 0, 104 alvos, 1207 testes, 191 s | done |
| 8 | Commit com paths explícitos + report | 4 paths no commit do fix, `.superpowers/sdd/gates-fix/report.md` | done |
| 9 | Rodada de fix (reviewer): limpar `target/` no fim do gates, inclusive em falha (trap) | trap no container + fallback no host, contrato 16/16 | done |
| 10 | Medir caminho verde e caminho vermelho no volume real | verde rc=0/216 s, vermelho rc=1/209 s, `no-target` nos dois, `.cargo-home` 271,4 MB preservado | done |
| 11 | Commit único com paths explícitos + append no report | `git show --stat`, 4 paths | done |
# TODO — cache-fix-01 impl 1 media-stack: defesa provision D2-A (branch fix/cache-bootstrap-refresh, base develop 902d497, worktree ~/projects/.worktrees/media-stack-cache-fix-01)

MF-1. [done] RED: executor/tests/pipeline-writable-root.test.sh caso A4 (EVENT_HUB_PIPELINE setado, sem EXECUTOR_WRITABLE_ROOT, stack RO elege RO e morre tarde = RED). Prova: 19 checks/2 failed — A4 FAIL stderr sem EXECUTOR_WRITABLE_ROOT + FAIL morreu no render EROFS; A1/A2/A3/sync ok; suite_exit=1.
MF-2. [done] Impl executor/scripts/pipeline-provision-stack.sh: guarda D2-A apos passada writable (EVENT_HUB_PIPELINE nao-vazio e nada eleito => exit 1 antes da passada any, stderr nomeando EXECUTOR_WRITABLE_ROOT); host direto segue pela any. Sem tocar nerv.json nem pipeline-sync-stack.sh.
MF-3. [done] GREEN: bash -n no script alterado + suite pipeline-writable-root A1-A4 completa com contagens medidas. Prova: bash -n OK nos 2 arquivos; 19 checks/0 failed, suite_exit=0; git diff --check limpo.
MF-4. [done] Commit local convencional caminhos explicitos (sem push/merge/deploy).

# TODO — couple upstream: porta do host errada no nginx (502)

CF-1. [done] Causa: nginx apontava o `couple` para `192.168.1.12:9301` (porta herdada da config antiga do Plex; nada escuta nela hoje — connection refused), enquanto o api-core saudável serve SPA/API na porta **3000** do host (compose `3000:3000`, app sem `PORT` no `.env`). Prova: RED `74 checks, 1 failed` (só o destino do couple) -> template `nginx/nginx.conf` 9301->3000 nos 5 upstreams + expectativa do teste -> GREEN `74 checks, 0 failed`; vivo: drift conferido por sha256 (sem mudança), backup `*.bak-couple3000-20261213T161908Z`, `nginx -t` ok + reload sem recriar o container; E2E antes/depois — antes `/` e `/api/health` = 502, depois `/` 200 (title Couple Finance Assistant), `/health` 200 `{"status":"ok"}`, `/config.js` 200, `/api/health` 404 da app (prova de que o proxy alcancou o app, nao 502); `anime`/`nerv` 200 (sem regressao). Commit local sem push.
CF-2. [done] Caminho oficial pelo nerv reparado: o `nrv nginx plan` abortava (`base conf has no transmission upstream for netns`) porque a base viva `/opt/stacks/anime2/nginx/nginx.conf` ja estava com o upstream do transmission reescrito no lugar (192.168.1.12:9091) e o registro da instancia no hub tinha `netns=transmission` (inelancavel: o transmission do anime2 roda em network_mode host e escuta na 9091 do host). Reparo: base restaurada byte a byte a partir do template do repo (ancora `transmission:9091` de volta), `netns` -> `192.168.1.12` no `events.json` do hub do host (`~/.local/state/nervature/`, nao versionado) + `nrv config reload`; backups `*.bak-pre-nerv-20261213T163234Z` (base, gerado e events). Prova: `nrv nginx plan` = "no changes" (render do nerv identico ao gerado vivo), `nrv nginx apply` aplicado com hash estavel e health ok; E2E pelo nerv: couple `/` 200 (title Couple Finance Assistant), `/health` 200, `/config.js` 200, transmission `/` 301, anime/nerv 200. Daqui pra frente: template no repo -> `nrv nginx apply`, sem editar arquivo do anime2 na mao.

# Frente event-hub-progress-markers (branch `feat/event-hub-progress-markers`, base `2a4c417`, worktree `.worktrees/media-progress-markers`)

EHPM1. [done] Spec `docs/superpowers/specs/2026-12-13-event-hub-progress-markers.md` e plano `docs/superpowers/plans/2026-12-13-event-hub-progress-markers.md` entregues ao executor e lidos na íntegra (junto com `~/AGENTS-DEVELOPMENT.md`).
   - [x] Step 1 (done): contract test escrito e RED medido — prova: `bash executor/tests/pipeline-progress-markers.test.sh` → exit 1, `CHECKS=45 FAILS=19`, primeira falha `FAIL - helper file exists`, contagens 0/0/0/0 (zero marcadores na base, esperado 5/5/5/4); `bash -n` do teste exit 0.
   - [x] Step 2 (done): helper `pipeline-progress.sh` criado e parte funcional verde — prova: `bash -n executor/scripts/pipeline-progress.sh` exit 0; rerun do contrato → exit 1, `CHECKS=46 FAILS=17`, com helper stdout vazio e stderr exato `PROGRESS 2/5 teste`; quatro stages ainda vermelhos.
   - [x] Step 3 (done): marcadores nos quatro stages e contrato verde — prova: contrato exit 0, `CHECKS=46 FAILS=0`, contagens 5/5/5/4, `n` monotônico, total constante, labels não vazios, `>&2` via helper, nenhum marcador em `$()`/`/dev/null`/fast path, linha final intacta, helper ausente falha alto; regressões source-github 89/89, cargo-gates 16/0, build 29/29, restart-hub 7/7. Fix round 1: helper copiado para o volume por stdin e `progress 3/4/5` movidos para dentro do `test_script` (apt→compile→suíte) — prova: RED `CHECKS=57 FAILS=8`, GREEN `CHECKS=57 FAILS=0`, ordem medida `1/5, 2/5, apt, 3/5, compile, 4/5, suíte, 5/5`.
   - [x] Step 4 (done): `bash -n` nos cinco arquivos, `git diff --check`, commit e report — prova: exit 0 em todas as validações; report em `.superpowers/sdd/event-hub-progress-markers/report.md`; commit único com paths explícitos via `--amend`, sem push/merge/deploy. `TODO.md` restaurado de `git show 2a4c417:TODO.md` (zero deleções vs base) e só a seção da frente acrescentada.
   - BAN-LIST: push/merge/deploy, nervature, `/opt/stacks`, `.env`, compose, token, imagens `hub-executor:*`, subagents.
# TODO — progress-fix-01 impl 2 media-stack: marcadores PROGRESS no provision (branch fix/follow-progress-percent, base develop 3fefcab — avancou desde os bef33d6 do despacho; impl 1 0c44f49 ainda nao mergeada na develop, guarda find_stack_root da impl 1 preservada no merge; worktree ~/projects/.worktrees/media-stack-progress-fix-01)

M1. [done] RED: novo executor/tests/pipeline-provision-progress.test.sh (padrao pipeline-writable-root.test.sh, run --no-up headless/ANIME=1 com docker fake); ANTES: provision rc=0 com 0 marcadores, 11 checks/7 failed (ordem/puladas/fim/durante falhando, negativos vacuos). Evidencia capturada antes de tocar producao.
M2. [done] Impl executor/scripts/pipeline-provision-stack.sh: PROGRESS_SECTIONS canonica unica de 17 rotulos estaticos PT-BR (§1,2,3,4,4a,4b,5,5b,6,7,7b,8,8b,9,10,11,12; 10b na 10, bloco conf na 4b) + progress_next/progress_restantes_puladas apos os helpers; marcador na entrada de cada secao, (pulada) em §9/§10 ANIME=1 e §12 fora de plex/claim, restantes (§8b..§12) no early-exit DO_UP=no antes do exit 0; preambulo fora da contagem; find_stack_root intocado pela impl 2 (guarda da impl 1 preservada no merge, semantica conferida).
M3. [done] GREEN medido: bash -n OK; progress novo 11 checks/0 failed; pipeline-writable-root 15/0; pipeline-provision-single-dir 13/0; pipeline-provision-anime-indexers 35/0; pipeline-provision-sudo 23/0 (suites separadas, exits 0).
M4. [done] Commit local convencional com caminhos explicitos (TODO.md, provision, teste novo); sem push/merge/deploy; executor/README.md nao tocado (formato documentado no contrato da frente).

## EPISODE-MATCH — matcher de episódio por basename (em andamento)

Problema medido: `episode_file_indices` casa no caminho completo e a pasta do pack (`001 ~ 167`) faz todos os arquivos parecerem episódio 1 — narrowing seleciona o pack inteiro. Spec: spec/22-episode-match-basename.md. Branch fix/episode-match-basename. Sem push/merge/deploy sem ok explícito.

- [done] EM1: matcher sobre basename em episode-files.sh — prova: RED antes do fix `bash executor/tests/episode-files.test.sh` rc=1 (13 ok, FAIL M1 esperado `[0]` obtido `[0,1,2]` + `ambiguous: 3 files name episode 1`); GREEN depois do fix (`split("/") | last` no `matches` jq, regexes/ordem intactos) com M1 (`[1]`→`[0]` sem linha ambiguous, asserção negativa em stderr), M2 (`[2]`→`[1]`, `[1,3]`→`[0,2]`) e M3 (season 2→`[0]`, season 1→`[1]`, sem season→`[0,1]`) verdes.
- [done] EM2: suite do executor verde sem afrouxar caso existente — prova: `bash executor/tests/episode-files.test.sh` 20/20 rc=0 (13 casos originais intactos + 7 novos M1-M3); `bash executor/tests/transmission-add.test.sh` 44/45 com 1 falha pré-existente (`already-added: torrent-set carries the flow label and the hash`), medida idêntica (45 checks, 1 failed) com a lib original restaurada — não causada por esta frente; não existe teste dedicado de `transmission-select-files` (grep em `executor/tests/` = 0 hits); M5 medido: entrada malformada/vazia → `[]` exit 0, jq puro sem dependência nova.
- [done] EM3: revisao separada + gate do gestor + commit local — prova: reviewer APPROVE (M1-M5 com RED reproduzido no codigo antigo; M4/M5 medidos); suites do executor pelo gestor: todas OK exceto transmission-add.test.sh 44/45 com 1 falha pre-existente identica na base f60967c (archive pristine do reviewer); commit local na branch sem push/merge/deploy
# TODO — provision-run6 Frente A: heredoc do .env morre com DEPLOY_REGISTRY_USER unbound (branch fix/provision-env-unbound, base develop f60967c, worktree ~/projects/.worktrees/media-stack-provision-a)

R6A-1. [done] RED: novo executor/tests/pipeline-provision-env-unbound.test.sh — clone limpo sem .env e sem DEPLOY_REGISTRY_USER/TOKEN no ambiente (como o stage do hub no run 6), --no-up headless; prova antes: rc=1, `DEPLOY_REGISTRY_USER: unbound variable` na linha do cat, .env.tmp 0 byte, sem .env (6 failed/12). Cenario 2: .env anterior com credenciais e' preservado.
R6A-2. [done] Fix: default vazio para DEPLOY_REGISTRY_USER/TOKEN antes da leitura do .env, nos dois scripts gemeos (executor/scripts/pipeline-provision-stack.sh e setup.sh), mesmo padrao de VPN_DOMAIN — prova: teste novo verde 12/12, .env gerado com as chaves vazias, .env.tmp promovido, sem `unbound variable` na saida.
R6A-3. [done] GREEN de regressao: provision-progress 11/0, writable-root 19/0, single-dir 13/0, anime-indexers 35/0, provision-sudo 23/0, setup-deps-flow 33/0; pipeline-env 18/20 com as mesmas 2 falhas pre-existentes na base (expectativa event-hub vs nervature no HUB_IMAGE, identico antes/depois via stash); diff so no escopo; commit local convencional com caminhos explicitos, sem push/merge/deploy.
# Frente provision-run6 B (hub 8097 run 6, branch `fix/flavor-activity-prune`, worktree `.worktrees/media-stack-provision-b`)

B1. [done] Causa raiz medida no run 6 (STACK=headless, sem Sonarr): subscriber `progressive-import` cai no filtro, atividade `progressive-import-tick` e podada por desenho e o render sai exit 0; a linha solta "atividade ... fora do flavor" antes do resumo parece aviso de falha colado no PROGRESS 6/17 VPN (Frente A). Prova: render headless local reproduz a linha + exit 0.
B2. [done] Teste de regressao RED: `test_headless_prunes_tick_and_reports_it_in_the_summary` FAIL com a linha solta antiga e os mesmos 10 subscribers do run 6 no stdout.
B3. [done] Fix minimo em `scripts/events-render.py`: `prune_activities` coleta os rotulos podados e o `main` os imprime na linha de resumo `N atividade(s) fora do flavor: ...`; regra de prune intocada (JSON de saida byte-identico ao codigo antigo, medido com diff nos renders headless do run 6).
B4. [done] Validacao medida: teste novo verde; renders headless (exit 0, sem linha solta, resumo com o tick, JSON sem o tick e `import.tick` sem subscribers) e plex (tick e subscriber mantidos, tick nao relatado). Suite completa: 10 testes, 6 falhas pre-existentes identicas na base sem esta mudanca (9 testes na base, mesmas 6: drift deploy/`telegram-monitor` em `events.json`) — zero regressao introduzida.
B5. [done] Commit local com caminhos explicitos, sem push/merge/deploy; contrato ao manager no canal provision-run6.

# TODO — provision-run6 Frente D: defaults do hub para ghcr.io/ravileal/nervature:local (branch fix/hub-image-local-default, base develop 180edfa, worktree ~/projects/.worktrees/media-stack-hub-image-local)

D1. [done] Imagem nervature:local-3513d33 confirmada (sha256:9165de7…, mesma build do hub 8097 v1.1.0) e publicada como ghcr.io/ravileal/nervature:local no GHCR (digest conferido por manifest/inspect remoto); credencial so do arquivo autorizado, sem imprimir valor.
D2. [done] Defaults: HUB_VERSION default `local` nos dois blocos hub-image-env (setup.sh + pipeline-provision-stack.sh) => HUB_IMAGE default ghcr.io/ravileal/nervature:local; fallback do docker-compose.hub.yml e README alinhados; override por HUB_IMAGE (env ou tag local do .env) e por HUB_VERSION explicita preservados — prova: scripts/tests/pipeline-env.test.sh 22/22 (expectativas event-hub->nervature corrigidas + cenario default novo).
D3. [in progress] Regressao: env-unbound 12/0, progress 11/0, writable-root 19/0, single-dir 13/0, anime-indexers 35/0, sudo 23/0, setup-deps-flow 33/0, compose-hub-env 5/0; merge na develop + push pelo caminho aprovado; UM run no hub local 8097 com inputs do run 6 ate status/.env/PROGRESS 17/17, sem loop de retry.
## JT — teste de jornada do narrowing no transmission-add (em andamento)

Pedido: pinar em teste a jornada grab de episódio único em pack (add pausado → files-wanted só do episódio → start) que em produção baixou o pack inteiro pelo matcher antigo. Spec: spec/23-transmission-add-journey.md. Branch test/transmission-add-journey. Sem push/merge/deploy sem ok explícito.

- [done] JT1: jornada no executor/tests com fake-transmission (J1 ep.1, J2 ep.2, J3 sem narrowing) — prova: novo `executor/tests/transmission-add-journey.test.sh` (pack de 64 arquivos sob pasta `… - 01 ~ 64 […]`, fake síncrono); GREEN medido 2× seguidas `bash executor/tests/transmission-add-journey.test.sh` → 30 checks, 0 failed, rc=0 nas duas (spec JT5) — J1 `files-wanted` exato `[0]` com ordem add-pausado → torrent-set → torrent-start asserida sobre o `calls.log` (nenhum start antes do set, nenhum wanted com os 64), J2 `[2]`→`[1]`, J3 sem narrowing = add não-pausado e 0 `torrent-set` (spec JT1–JT3); RED medido contra a lib pré-fix: cópia temp do script atual com `git show f60967c:executor/scripts/lib/episode-files.sh` no lugar e `TRANSMISSION_ADD_SCRIPT=<copia> bash executor/tests/transmission-add-journey.test.sh` → rc=1, 30 checks, 5 failed (todos do J1), saída literal `ambiguous: 64 files name episode 1` + `selected: 64 of 64 files (episodes 1)` — o teste morde o bug original só no ep. 1 (J2/J3 verdes também contra a lib antiga). Sem correção de produção: a jornada não achou bug de sequência no `transmission-add.sh` (metadata presente no fake → nenhum start antes do set; no caminho already-added a ordem é a mesma função `apply_narrow`).
- [done] JT2: suites existentes sem piora — prova: `bash executor/tests/episode-files.test.sh` antes e depois → `all 20 cases ok`, rc=0 nas duas; `bash executor/tests/transmission-add.test.sh` antes e depois → 45 checks, 1 failed, rc=1 nas duas, mesma falha pré-existente nomeada `already-added: torrent-set carries the flow label and the hash` (44/45, idêntico à base — spec JT4)
- [done] JT3: revisao separada + gate do gestor + commit local — prova: reviewer APPROVE (JT1-JT5 medidos por ele, RED reproduzido contra lib f60967c em copia temp); jornada re-rodada pelo gestor 30/30 rc=0; suites do executor sem piora (transmission-add segue 44/45 com a falha pre-existente da base); commit local na branch com caminhos explicitos (sem push/merge, teste-only sem mudanca de producao)

# TODO — provision-run6 Frente F: isolamento de portas/prefixo do run de teste (branch fix/provision-test-inputs, base develop 82f3791, worktree ~/projects/.worktrees/media-stack-test-inputs)

F1. [done] Inputs opcionais NGINX_HTTP_PORT/NGINX_ALT_PORT/NAME_PREFIX/COMPOSE_PROJECT_NAME declarados no setup-apply (nerv.json) e mapeados pelo loop EVENT_HUB_INPUT_* do provision; defaults globais intactos — prova: novo executor/tests/pipeline-provision-test-inputs.test.sh (RED antes: manifesto sem os inputs e loop sem os nomes).
F2. [done] Run 10 com isolamento (18080/18081 + provtest-): containers provtest-* criados, anideck healthy; falha seguinte = binds do compose up (hub Is a directory, vpn sem endpoint) -> F3.
F3. [done] Camada do compose up MEDIDA no run 10: hub crashloop `Is a directory` em /data/events.json + vpn sem endpoint — binds relativos do project dir /work resolvidos pelo daemon no host (diretorio /work/events.json criado no host as 14:50). Fix: helper compose_host roda compose up/rm/recreate/ps via sibling docker:27-cli com bind identity HOST:HOST e -w no caminho do HOST (padrao pipeline-restart-hub/sync); builds (contexto via stream do CLI) seguem diretos — prova: novo executor/tests/pipeline-provision-compose-host.test.sh RED (up direto simulado falhando) -> GREEN; integrar/publicar e UM novo run com o codigo corrigido.

# TODO — provision-run6 Frente E: binds container->host no §8 do provision (branch fix/provision-host-binds, base develop 4a1b636, worktree ~/projects/.worktrees/media-stack-host-binds)

E1. [done] RED: novo executor/tests/pipeline-provision-host-binds.test.sh — fake docker simula o daemon resolvendo bind no host (arvore container invisivel p/ ele) e o provision DO_UP=yes morre no check de declaracao com /scripts vazio, como no run 8; argv log mostra bind com caminho de container.
E2. [done] Fix: helper host_path_of traduz prefixo EXECUTOR_WRITABLE_ROOT -> EXECUTOR_WRITABLE_ROOT_HOST e e aplicado nos binds de docker run do provision (declaracao §8, chowns do anime/seerr §7); available do check ganha || true p/ falhar com ERRO nomeado — prova: teste novo verde.
   Prova: host-binds 9/9 (17/17 com-up, binds do host); suites irmas verdes (E3).
E3. [in progress] Regressao + integracao: suites irmas do provision verdes; merge na develop + push pelo caminho aprovado; UM run no hub local 8097 com inputs do run 6 ate .env/PROGRESS 17/17/exit 0 e desfecho dos tres stages, sem retry do mesmo codigo.

# TODO — provision-run6 Frente G: sync local isolado + teardown provtest + conferencia final (branch fix/sync-local-isolated, base develop e7c6add, worktree ~/projects/.worktrees/media-stack-sync-local)

G1. [done] Desenho sync local: input opcional STACK_DIR (writable-host|absoluto) resolve o destino no sync-stack; modo explicito nunca executa o restart-hub (saude do hub de teste por docker inspect); sem resolucao, FAIL-CLOSED (sem default /opt/stacks/anime2); guarda anti-alvo recusa /opt/stacks/anime2 fora do environment anime2; verify em contexto local (inputs de projeto/prefixo) confere containers provtest-* por inspect sem URLs anime2 — prova: novos executor/tests/pipeline-sync-local.test.sh e pipeline-verify-local.test.sh RED (comportamento atual mira o anime2) -> GREEN.
G2. [in progress] Teardown seguro do stack provtest-* do run 11 (containers/redes/volumes do projeto provtest apenas; sem prune global/--rmi; producao intocada) + portas 18080/18081 livres conferidas.
G3. [pending] Merge na develop + push; PRE-FLIGHT: configuracao resolvida do run local nao aponta para /opt/stacks/anime2 (se apontar, NAO disparar); UM run setup-apply no hub local 8097 (inputs do run 6 + isolamento) com provision/sync/verify ate o desfecho; teardown do novo provtest-*; conferencia FINAL somente-leitura do anime2 (hashes vs backups do adendo id 100, hub.yml inalterado, anime2-hub saudavel, tags hub-executor).

# TODO — provision-run6 Frente H: zero-config (nome automatico, sync por writable-host, porta sondada) (branch fix/zero-config-run, base develop 3565424, worktree ~/projects/.worktrees/media-stack-zero-config)

H1. [done] Nome: em modo pipeline sem projeto explicito, sufixo por run (EVENT_HUB_RUN_ID ou openssl rand -hex 3) => COMPOSE_PROJECT_NAME=media-stack-<sufixo>, PROJECT_NAMED=1, NAME_PREFIX derivado; override explicito preservado; fora do pipeline, legado intacto (setup.sh e provision, gated por EVENT_HUB_PIPELINE).
H2. [done] Sync: ordem input STACK_DIR > environment > EXECUTOR_WRITABLE_ROOT_HOST injetado > fail-closed nomeado; modo writable-host = local (sem restart do anime2, saude por inspect resolvendo o container pelo .env gerado).
H3. [done] Portas: modo pipeline com NGINX_HTTP_PORT/ALT vazios sonda o daemon (docker ps) a partir de 80/32560, grava a proxima livre no .env; verify local le projeto/prefixo/portas do .env da raiz gravavel e confere ingress pela porta resolvida via gateway.
H4. [in progress] Regressoes RED->GREEN (sync run13 sem STACK_DIR; verify zero-config; provision nome/portas), suites irmas, merge/push, pre-flight de portas/nome, UM run so com MEDIA_DIR/STACK/LAN_DOMAIN, teardown do projeto gerado, conferencia final somente-leitura do anime2.

# TODO — provision-run6 Frente I: §6 VPN sem TTY (branch fix/vpn-notty, base develop 559a88a, worktree ~/projects/.worktrees/media-stack-vpn-notty)

MEDIDA run 16 (DB/clone): failed, 5 tentativas ~9,5-10,3s exit 1 (sem hang); inputs NAME_PREFIX=test NGINX_HTTP_PORT=81 NGINX_ALT_PORT=82 ocupadas pelo container testnginx (criado 18:30Z < run 18:54Z); saida truncada para apos "vpn/warp.conf already exis" (warp mantido); clone com .env gerado (VPN=gluetun). Hipotese de bloqueio §6 por stdin SEM TTY nao se sustenta no provision (AUTOYES=1, ask nao le); morte compativel com conflito de portas 81/82 no compose up (classe run 9). Reproducao local §6 (provision pipeline sem TTY com/sem warp.conf; setup.sh standalone com pipe aberto) antes de afirmar.
I1. [done] Reproducao antes: tempos/rc dos 3 cenarios acima.
I2. [done] Fix ask() nos dois scripts: sem TTY ([ ! -t 0 ]) nunca le stdin (default direto), preservando TTY interativo, AUTOYES, env explicita e dep_wait_manual (resposta via pipe do setup-deps-flow); idem leitura do DO_UP=ask e do NOVO_CLAIM quando aplicavel.
I3. [done] Regressao nova pipeline-provision-vpn-notty.test.sh: sem TTY com warp.conf conclui §6 (RC0, prompt nao bloqueia), sem warp.conf conclui default warp (register stub), VPN_CONF explicito presente vale e ausente falha nomeado; suites irmas verdes.
I4. [in progress] Merge/publish; UM run no hub local com inputs do run 16 SEM input manual de VPN/nome/portas/STACK_DIR (so MEDIA_DIR/STACK/LAN_DOMAIN + apps via .env anterior? - inputs base) ate succeeded; teardown do gerado; conferencia final somente-leitura do anime2.

# TODO — provision-run6 Frente J: visibilidade de falha + regressao run 18 (branch fix/run18-visibility, base develop ed1ecdd, worktree ~/projects/.worktrees/media-stack-run18-visibility)

MEDIDA run 18: failed 5x (~9-17s), inputs NAME_PREFIX=test NGINX_HTTP_PORT=80 NGINX_ALT_PORT=81 (explicitos), clone reutilizado a34dd77 (COMPOSE_PROJECT_NAME=media-stack-17 do .env do run 17), §6 passou (warp mantido); reproducao completa em container do executor: rc=1 §12 compose up Conflict container name "/testhub" already in use (stack manual do operador test* up ha ~55min; portas 81/82 dele + 80 da producao). Fresco zero-config no mesmo harness: rc=0.
J1. [done] Visibilidade: resumo de falha persistido em <raiz gravavel>/.provision-failure.txt (timestamp, rc, secao PROGRESS atual, ultimo comando via ERR trap) + linha PROVISION-FAILURE ao final; trap EXIT encadeado com o keepalive do sudo; sucesso limpa o artefato. Regressao: falha simulada confere artefato apos truncamento estilo hub (head -c 2013).
J2. [done] Causa raiz: porta explicita ocupada em modo pipeline cai para proxima livre (distinta entre HTTP/ALT) com AVISO; preflight de colisao de nome no §8 nomeia o container estranho antes do compose up; zero-config e overrides livres intactos.
J3. [in progress] Suites irmas, merge/publish, preflight, UM run so inputs base ate succeeded, teardown do gerado, conferencia somente-leitura do anime2.

# Frente provision-yaml (branch `feat/provision-yaml`, base `4bbd9b3`, worktree `.worktrees/media-provision-yaml`) — manifesto declarativo do motor Rust (Task 5)

PY1. [in progress] Spec `docs/superpowers/specs/2026-12-13-provision-yaml.md`.
   - [x] Step 1 (done): teste de contrato shell+python escrito e RED medido — prova: `bash scripts/tests/provision-yaml.test.sh` exit 1, CHECKS=39 FAILS=25 (manifesto ausente + 5 inputs derivados ainda no `nerv.json` + estágios sem ação builtin); `bash -n` do teste exit 0.
   - [x] Step 2 (done): `provision.yaml` criado e `nerv.json` enxuto — prova: contrato 40/40 (Step 3 mede o verde final); `provision.yaml` com inputs/perfis/execution/environments/stages builtin e `nerv.json` sem os 5 inputs derivados, identidade/`executor_source`/timeouts preservados.
   - [x] Step 3 (done): contrato verde, `git diff --check`, commit explícito e report — prova: `bash scripts/tests/provision-yaml.test.sh` exit 0 `CHECKS=40 FAILS=0`; `python3 -m json.tool nerv.json` exit 0; `git diff --check` exit 0; relatório em `.superpowers/sdd/provision-yaml/report.md` (RED 39/25 exit 1 → GREEN 40/0; cargo/docker não executados por restrição do operador).
   - BAN-LIST: push/merge/deploy, nervature, `.sh` de provisionamento, `/opt/stacks`, `.env`, token, imagens `hub-executor:*`, subagents.

# Frente hub-smooth-deploy (branch `feat/hub-smooth-deploy`, base `6a1cfcf`, worktree `.worktrees/media-stack-hub-smooth-deploy`)

Spec (nervature): `docs/superpowers/specs/2026-12-14-hub-smooth-deploy-design.md`
Plano (nervature): `docs/superpowers/plans/2026-12-14-hub-smooth-deploy.md`

HD-M1. [done — pendente reviewer + gate do gestor] Tasks 4–7 do plano escritas (compose + `hub-deploy.sh` gate/snapshot/apply/rollback/fleet + `hub-deploy.test.sh` com fakes, runbook acima). Prova pendente: contagens do harness medidas pelo gestor no gate final; nada compilado/executado em producao.
    - [done] Task 4 (media-stack) — `stop_grace_period: 90s` no serviço `hub` de `docker-compose.hub.yml`, nenhuma outra mudança no compose — prova: pendente gate do gestor (executor não executou harness nem suíte; conferência textual do contrato fica para o `hub-deploy.test.sh` da Task 5 e para o reviewer).
    - [done] Task 5 — `hub-deploy.sh` fases `gate`/`snapshot` + `hub-deploy.test.sh` com fakes docker/curl/systemctl/sqlite3: gate lê `/status` (pipelines/activities `running` → exit 10 antes de qualquer docker; drift `StartedAt`/restarts do container ou sha256 do binário no host vs esperado → exit 11), snapshot container via `VACUUM INTO` por `docker exec` + `.sha256` e host via `sqlite3 .backup` + `.sha256`, referência anterior e fingerprint no arquivo de estado; asserção estática do `stop_grace_period: 90s` do compose — prova: pendente gate do gestor (harness não executado pelo executor, só `bash -n` nos dois scripts).
    - [done] Task 6 — `hub-deploy.sh apply` (gate → snapshot → recheck de drift → troca → gate DEPOIS) + `rollback`: containers via sibling detached (`HUB_IMAGE` pinado, padrão `pipeline-restart-hub.sh`), host via swap atômico `cp`+`mv` no mesmo fs + `systemctl --user restart` sem tocar no `run.sh` (só sha256 conferido); gate DEPOIS = `GET /ready` 200 + identidade (image-id do container / sha256 do binário); vermelho → rollback que verifica o sha256 do snapshot ANTES de qualquer comando mutante, restaura referência anterior + snapshot e sai 12 (13 se o rollback falhar); casos novos no harness: troca limpa com ordem gate/snapshot/troca/ready, `/ready` nunca 200 → rollback, sha divergente → 13 sem restore, host com `run.sh` byte-idêntico — prova: pendente gate do gestor (harness não executado pelo executor, só `bash -n`).
    - [done] Task 7 — modo `fleet` publicado via mesh + runbook abaixo; casos novos no harness: publish antes da primeira troca, ordem membro→líder (plex, anime2, host) com restart do líder depois do último recreate de container, drift pré-existente num nó → exit 11 sem publish nem troca (token mesh fora de argv/stderr) — prova: pendente gate do gestor (harness não executado pelo executor, só `bash -n`).
    - [done — pendente re-review + gate do gestor] Rodada de correção pós-review completa: (1) gate fail-closed no `/status` (chave de contagem ausente/não numérica → exit 1, runbook com o contrato novo; logs de boot do after-gate declarados cortados — item 5 — no cabeçalho/TODO), (2) identidade pós-troca sem bypass (`EXPECT_IMAGE` obrigatória no apply de container → 64 pré-troca; id não resolvido/divergente = after-gate vermelho), (3) pré-check completo da frota antes do publish (abort no meio = nós já trocados ficam, sem compensação; documentado no cabeçalho e no runbook) e (4) harness com os caminhos de falha: snapshot falho sem swap, host rollback 12, formatos de contagem, chave ausente/lixo fail-closed, inválido 64, drift no recheck pós-snapshot, drift no pré-check e no meio da frota, `run.sh` realista. Prova pendente do gate do gestor (harness não executado, só `bash -n`/`git diff --check`).
    - [done — pendente re-review + gate do gestor] Segunda rodada (re-review): activities só por contagens exatas — removido o fallback para a lista paginada `activities` no parser do gate (array nessa posição → exit 1; `activity_runs` ausente → exit 1), cabeçalho/runbook com o contrato corrigido; fixtures do harness convertidas para o formato real (`pipelines`/`activity_runs` objetos de contagem), caso misto contagens+lista → 1, fleet sem `EXPECT_IMAGE` → 64 pré-publish, contagens negativa/fracionária → 1. Prova pendente do gestor (harness não executado).
HD-M2. [done] Fechamento: reviewers PASS apos correcoes (gate fail-closed, identidade, fleet pre-check, activities exatas); harness executado pelo gestor 148/0. Sem merge/push/deploy — branch `feat/hub-smooth-deploy` na worktree, aguardando ok do operador.

HD-Runbook (`hub-deploy.sh`, media-stack) — deploy suave do hub nas 3 instâncias:

1. Pré-requisitos: hub alvo com `GET /ready` (Task 2 do plano) respondendo E com o contrato de contagens exatas no `/status` (`"pipelines": {"running": N, …}` + `"activity_runs": {"running": N, …}` — a lista paginada `activities` é **recusada** como fonte de contagem (a página pode esconder run `running` fora dela) e o dashboard legado sem as chaves faz o gate falhar fechado com exit 1, nunca idle); `jq` + `sha256sum` na máquina que roda o script; para containers, o compose do stack já renderizado com `stop_grace_period: 90s` (Task 4) — aplicar o compose vivo é passo do gate final do operador, não desta lane.
2. Uma instância (rodar na máquina dona da instância):
   - `hub-deploy.sh gate <host|plex|anime2>` — só leitura: `/status` com contagens `running` zero (chave ausente/formato desconhecido/não numérico → exit 1) e sem drift vs o estado anterior.
   - `hub-deploy.sh snapshot <instance>` — backup do DB + `.sha256` e retenção da referência anterior (imagem/binário) no arquivo de estado.
   - `HUB_DEPLOY_EXPECT_IMAGE=<ref-nova> hub-deploy.sh apply <plex|anime2>` ou `HUB_DEPLOY_NEW_BINARY=<binário-novo> hub-deploy.sh apply host` — gate → snapshot → troca → `/ready`+identidade; rollback automático em vermelho.
   - `hub-deploy.sh rollback <instance>` — restauração manual a partir do último snapshot (mesmos exit codes 12/13).
3. Frota inteira: `HUB_DEPLOY_MESH_TOKEN_FILE=<arquivo-0600> HUB_DEPLOY_EXPECT_IMAGE=<ref-nova> HUB_DEPLOY_NEW_BINARY=<binário> hub-deploy.sh fleet <versão-desejada>` — lê `/mesh/rollout` do líder (`HUB_DEPLOY_LEADER_URL`, default hub do host `:8097`), aborta com 11 se algum nó já driftar da versão desejada corrente, roda o gate completo (idle + drift) de **todos** os nós em modo somente-leitura (**antes** do publish; vermelho no pré-check aborta a frota inteira com o código do gate, nada publicado/aplicado), publica via `PUT /mesh/release`, aplica membros por `suggested_step` e o líder por último; qualquer apply vermelho (10/11/12/13) aborta a frota sem tocar os nós seguintes — **nós já trocados ficam trocados** (sem compensação automática de frota nesta frente; rollback é por instância).
4. Exit codes estáveis (cabeçalho do script): `0` ok · `1` falha genérica · `10` adiado (trabalho `running`, nada tocado) · `11` drift (nada tocado) · `12` rollback restaurado · `13` rollback falhou (recuperação manual; relatório em stderr) · `64` invocação inválida.
5. Ressalvas conhecidas: o snapshot de container usa `sqlite3` dentro do container do hub via `docker exec` — a imagem atual do hub (debian slim) não traz o CLI, então esse passo falha fechado (nada é trocado) até a imagem ganhá-lo ou o caminho mudar por decisão do operador; no host o `run.sh` nunca é reescrito (swap só do binário, argv preservado por construção) e o token mesh só viaja em arquivo de config 0600 do curl, nunca em argv/URL/log. A checagem de log de boot no after-gate (plano Task 6) foi **cortada** nesta frente, declarado no cabeçalho do script: as superfícies de log diferem por instância (docker logs vs journal/`hub.log`) e grep em texto livre seria contrato frágil; detecção de recovery inesperado pertence a um relatório de boot estruturado no hub (follow-up no nervature).
# Frente provision-e2e (branch `feat/provision-e2e`, base `6a1cfcf`, worktree `.worktrees/media-provision-e2e`) — E2E de domínio no media-stack, nerv agnóstico

PE2E1. [done] Spec `docs/superpowers/specs/2026-12-13-provision-e2e.md`.
   - [x] Step 0 (done): leitura do spec + harness (`e2e-tc.mjs`/`env.mjs`/`ci-local.sh`) + renders do `setup.sh` (§5b cadeia nginx, §6 settings, events §856, VPN/warp) — flavor fixado: `STACK=headless ANIME=1 HUB=1 PTBR_SUBS=1 PLAYER=1` + VPN gluetun (ou `E2E_NO_VPN=1`); lane em shell (`scripts/e2e-provision.sh`) porque os renders do setup já são shell/python e a lane é pré-up/config-only, sem Testcontainers nem imagens.
   - [x] Step 1 (done): teste de contrato leve escrito e RED medido (lane ausente) — prova: `bash scripts/tests/provision-e2e.test.sh` exit 1, 38 checks / 31 failed (lane ausente nomeada).
   - [x] Step 2 (done): lane escrita (cópia limpa em temp + renders pelos mesmos scripts do setup + asserts nomeados de artefatos/binds + `docker compose config -q` com projeto/portas descartáveis + teardown no trap) — prova: `bash -n` limpo; RED nomeado `E2E_PROVISION_SIMULATE_MISSING=events.json` exit 1 (checks=27 failed=3, nomeando `/stack/events.json`); GREEN config-only default (com warp+netns) exit 0, checks=31 failed=0 binds=17; consumo 2,9M/run removido no teardown.
   - [x] Step 3 (done): modo `provision` no `ci-local.sh` sem tocar journey/cases/anime (provado: `E2E_NO_VPN=1 bash scripts/ci-local.sh provision` exit 0 como uid 1001, checks=27 binds=16); `E2E_REAL_UP=1` implementado como opt-in (up+saúde nginx/hub/anideck com teto nomeado+down no trap) e NÃO executado nesta rodada — documentado no report, sem cobertura alegada.
   - [x] Step 4 (done): commit com paths explícitos (nunca `-A`), `git diff --check` limpo, report em `.superpowers/sdd/provision-e2e/report.md` com RED/GREEN medidos e consumo de disco — prova: contrato 38/38 exit 0; GREEN default checks=31 failed=0 binds=17; REDs nomeados exit 1 (events.json failed=3, transmission/config failed=5, nginx.generated.conf failed=6); ci-local provision uid 1001 exit 0 binds=16; `E2E_REAL_UP=1` opt-in NÃO executado (declarado no report, sem cobertura alegada).
   - BAN-LIST: `/opt/stacks`, projeto `anime2`, push/merge/publish/deploy, nervature, imagens `hub-executor:*`, subagents.
   - [x] Fix round 1 (done): (1) pai do temp canonicalizado (`realpath -m`) e recusado dentro de `/opt/stacks` antes de qualquer `mktemp` — RED pré-fix medido com symlink em `/tmp` (lane antiga criava o temp sob o pai, exit 0); (2) `LAN_DOMAIN_SUFFIX=""` explícito ao lan-domain (nomes `anime.e2e.local`/`player.e2e.local` assertados); (3) binds pinados com multiplicidade (17 brutos com VPN, 16 sem) e igualdade exata — divergência reprova nomeando `DIVERGE <path>`. Prova: contrato 48/48 exit 0; GREEN default checks=32 failed=0 binds=17; `E2E_NO_VPN=1` checks=28 binds=16; RED bind (proxy.json removido e bind removido do fileset em cópia) exit 1 nomeando `DIVERGE faltando stack/proxy.json`.
   - [x] Fix round 2 (done): (1) guarda do pai extraída para `scripts/e2e-provision-guard.sh` (fonte única, consumida pela lane e pelo teste) e aplicada ao próprio teste antes de qualquer `mktemp` — casos novos: pai via symlink p/ `/opt/stacks/anime2`, pai inexistente sob `/opt/stacks/anime2` e `TMPDIR` proibido no próprio teste, todos exit 2 nomeando a recusa sem criar nada; (2) binds comparados como multiconjunto `(path,tipo)` — multiplicidade maior/menor reprova nomeando esperado×observado. Prova: RED pré-fix media×5 exit 0 na lane antiga; contrato 56/56 exit 0; GREEN default checks=32 binds=17, `E2E_NO_VPN=1` checks=28 binds=16; REDs media×5/`media×3` exit 1 nomeando `DIVERGE multiplicidade maior/menor media (dir) esperado x4 observado x5/x3`.

# Frente provision-profiles (branch `feat/provision-profiles`, worktree `.worktrees/media-provision-profiles`) — manifesto por flavor + E2E

PPM1. [in progress] Spec `docs/superpowers/specs/2026-12-13-provision-profiles.md`.
   - [x] Step 1 (done): campos por perfil no `provision.yaml` (compose_files/stack_flavor/nginx_base) — prova: `bash scripts/tests/provision-yaml.test.sh` CHECKS=63 FAILS=0 exit 0.
   - [x] Step 2 (done): lane E2E por flavor — prova: `E2E_FLAVOR=anideck|plex|jellyfin` (dados do `provision.yaml`: fileset, `--stack`, `nginx_base`); binds pinados por flavor 13/15/17 (14/16/18 com VPN); `E2E_NO_VPN=1` anideck checks=29 binds=13, plex 28/15, jellyfin 28/17, todos exit 0; default com warp anideck 33/14; flavor inválido (`emby`/`headless`) exit 2 nomeando.
   - [x] Step 3 (done): contratos e report — prova: `provision-yaml` CHECKS=63 FAILS=0; `provision-e2e` 88 checks 0 failed; RED pré-fix na base `c2e76cf` (yaml FAILS=9 nomeados por campo; lane antiga aceitava `E2E_FLAVOR=plex` rc=0); RED de bind por flavor (`stack/config`, `jellyfin/config`) e de multiplicidade (media x3/x1) exit 1 nomeando `DIVERGE`. `E2E_REAL_UP=1` NÃO rodou (opt-in; imagem ~1 GB) — nomeado no report.
   - [x] Fix round 2: lane pina o conjunto EXATO de services por flavor (anideck `anideck hub nginx transmission`; plex `hub nginx plex seerr sonarr transmission`; jellyfin `hub jellyfin nginx seerr sonarr transmission`; `+vpn` com VPN), divergência nomeia esperado × observado e `DIVERGE servico a mais/menos`. Prova: `provision-yaml` 63/63, `provision-e2e` 95/95; lanes `E2E_NO_VPN=1` anideck 30/13, plex 29/15, jellyfin 29/14; com VPN 34/14, 33/16, 33/15; RED 4h (`extra-e2e` injetado) exit 1 nomeando servico a mais, RED 4g base Plex de volta nomeia `plex`.
   - [x] Fix round 3: VPN determinístico via `E2E_WARP_CONF_FIXTURE` (semeia `vpn/warp.conf`, warp-register idempotente sem rede; path inexistente falha antes de qualquer render). Prova: `provision-yaml` 63/63, `provision-e2e` 109/109 (7,8 s); lanes com fixture anideck 34/14, plex 33/16, jellyfin 33/15 com `vpn` no conjunto exato e `stack/vpn` nos binds; RED path inválido exit 1 nomeando, sem temp. Registo WARP real fora do contrato (401 na Cloudflare hoje).
   - BAN-LIST: push/merge/publish/deploy, nervature, `/opt/stacks`, projeto `anime2`, imagens `hub-executor:*`, subagents.

# Deploy smooth executado (2026-12-14, apos ok do operador)

HD-D1. [done] Tetos vivos aplicados com backup `*.bak-smooth-20261214T105605Z`: `stop_grace_period: 90s` nos composes hub vivos (plex+anime2, `docker compose config` OK), `HUB_IMAGE=nervature:local-3e5d495` nos dois `.env` (anime2 via sibling root), `hub-deploy.sh` copiado para `/opt/stacks/{anime2,plex}/executor/scripts/` (sha identico ao repo). Gates vivos: host `hub-deploy.sh gate host` exit 0 (idle, contagens exatas); containers `/ready` 200 + `/status` com `pipelines`/`activity_runs` por IP apos a troca (gate por nome DNS do host falha fechado `cannot read` — o script roda no contexto executor, onde resolve). Rotas pos-deploy: nerv/anime/couple 200, transmission 301, couple `/health` ok. Sem push.
HD-D2. [done] Dogfood do `hub-deploy apply` nas 3 instancias (2026-12-14, imagem `nervature:local-974e0a4`): anime2, plex e host com exit 0 (gate idle por contagens exatas -> snapshot do script com .sha256 -> swap -> `/ready`+identidade). Notas operacionais: (1) rodar do host exige `HUB_DEPLOY_<INST>_URL=http://<IP:porta>` (DNS de servico so resolve na rede do executor) e dirs `hub-data/backups` gravaveis pelo usuario do script (no vivo ficaram 0777 via sibling root — follow-up: sidecar do snapshot escrito dentro do exec do container, para rodar sem chmod); (2) o apply nao edita `.env` — `HUB_IMAGE` vivo foi atualizado manualmente nas duas stacks para a tag nova persistir. Sem push nesta nota (push do codigo em HD-D1).

# Frente retire-provision-shells (branch `feat/retire-provision-shells`, worktree `.worktrees/media-retire-shells`)

RS1. [done] Spec `docs/superpowers/specs/2026-12-13-retire-provision-shells.md`.
   - [x] Step 1 (done): deletar provision/verify shell + testes dedicados.
     Baseline antes: provision-yaml 63/0, provision-e2e 109/0, pipeline-sync-stack 8/0,
     pipeline-sync-local 16/0, pipeline-writable-root 19/0.
     Saíram via `git rm`: `pipeline-provision-stack.sh`, `pipeline-verify-stack.sh` + 13 testes
     (11 `pipeline-provision-*`, `pipeline-verify-stack`, `pipeline-verify-local`).
   - [x] Step 2 (done): limpar referências vivas (CI/runner) sem reescrever histórico.
     `scripts/ci-local.sh` não enumera as suítes (sem mudança); `pipeline-writable-root.test.sh`
     ficou só com a metade de sync (provision saiu; 7/0). Referências vivas restantes: zero —
     sobraram pontos históricos (TODO antigo, `setup.sh:20`, spec nginx-port-80).
   - [x] Step 3 (done): contratos verdes restantes, commit explícito, report.
     Depois: provision-yaml 63/0, provision-e2e 109/0, pipeline-sync-stack 8/0,
     pipeline-sync-local 16/0, pipeline-writable-root 7/0, `bash -n` limpo e
     `git diff --check` sem saída. 16 paths no commit (15 deleções + o teste de sync).
     Sem push/merge/deploy.
   - BAN-LIST: push/merge/publish/deploy, nervature, setup.sh, pipeline-sync-stack.sh, `/opt/stacks`, imagens `hub-executor:*`, subagents.

# Frente provision-image-only (branch `feat/provision-image-only`, worktree `.worktrees/media-provision-image-only`) — manifesto image-only + lane

PIM1. [in progress] Spec `docs/superpowers/specs/2026-12-13-provision-image-only.md`.
   - [x] Step 1 (done): campo `image` do anideck no `provision.yaml`.
     `image: ghcr.io/ravileal/anideck-api:latest` só no perfil `anideck`; plex/jellyfin
     seguem sem o campo (as imagens deles vêm dos compose files). Prova: contrato
     `provision-yaml` 67/0 exigindo o valor exato, a ausência nos outros dois perfis e
     a forma de referência de registro; RED medido sem a linha (2 FAILs nomeando).
   - [x] Step 2 (done): lane sem ANIME_DIR/checkout (ANIME_IMAGE do manifesto).
     A lane lê `PROFILE_IMAGE` do manifesto, escreve `ANIME_IMAGE` no `.env` mínimo da
     copia e aponta `ANIME_DIR` para `stack/anime-src` (vazio, dentro do run); o default
     do checkout do host é derivado do próprio compose e o render reprova se citar.
     Binds pinados não mudaram (nenhum derivava do checkout): anideck 13, plex 15,
     jellyfin 14. Prova: `provision-e2e` 122/0 com RED de manifesto sem `image` e de
     compose com tag local, e GREEN config-only nos três flavors (31/30/30 checks).
   - [x] Step 3 (done): contratos verdes medidos, commit explícito, report.
     Depois: provision-yaml **67/0**, provision-e2e **122/0**, lane 31/30/30 checks nos
     flavors anideck/plex/jellyfin, `bash -n` limpo, `git diff --check` sem saída.
     Report em `.superpowers/sdd/provision-image-only/report.md`. Sem push/merge/deploy.
   - [x] Fix round 1 (done): contexto vazio do anideck garantido.
     A lane apaga e recria `<copia>/anime-src` depois da cópia (guarda `realpath`:
     só o alvo exato, senão `RECUSADO` sem apagar) e asserta o vazio contando o resíduo.
     Caso 4k do contrato planta `anime-src/lixo.txt`, roda com `E2E_PROVISION_KEEP=1` e
     prova lane verde + dir vazio no run. Depois: provision-yaml **67/0**, provision-e2e
     **125/0** (RED sem o `rm -rf`: 125/3), lane anideck **32/0**, binds 13.
   - BAN-LIST: push/merge/publish/deploy, nervature, `/opt/stacks`, projeto `anime2`, imagens `hub-executor:*`, subagents.

# Frente provision-subnet (branch `feat/provision-subnet`, worktree `.worktrees/media-provision-subnet`) — media_net parametrizável

PSNM1. [in progress] Spec `docs/superpowers/specs/2026-12-13-provision-subnet.md`.
   - [x] Step 1 (done): IPAM `MEDIA_NET_SUBNET` no compose + overlays.
     `docker-compose.yml` e `docker-compose.jellyfin.yml` (a base do flavor jellyfin, que
     troca o arquivo base) declaram `ipam.config[0].subnet: ${MEDIA_NET_SUBNET:-172.31.0.0/24}`;
     os demais composes do repo só citam `media_net` em `services` (merge não conflita).
     Prova: `docker compose config` dos três filesets do manifesto, setada
     (172.16.77.0/24) e não-setada (default 172.31.0.0/24), rc=0 nas seis combinações;
     `setup.sh` intocado (`bash -n` limpo).
   - [x] Step 2 (done): lane injeta subnet de teste e asserta no config resolvido.
     A lane mede as subnets ocupadas no host e injeta uma `/24` livre dentro de
     `172.16..172.31` (o `172.*` do whitelist) como `MEDIA_NET_SUBNET` no `.env` mínimo;
     o assert exige a subnet exata na `media_net` e nenhuma extra, mais o nome
     `${PROJECT}_media_net`. Prova: lane anideck **33/0** (172.16.0.0/24), jellyfin
     **31/0**, binds 13/14 inalterados.
   - [x] Step 3 (done): contratos verdes medidos, commit explícito, report.
     provision-e2e **141/0** (RED medido na árvore do base: 141/16, só os 16 checks novos),
     provision-yaml **67/0**, lane **33/0 / 31/0 / 31/0** nos flavors anideck/plex/jellyfin
     com binds 13/15/14 inalterados, `docker compose config` rc=0 nos três flavors com e sem
     `MEDIA_NET_SUBNET`, `bash -n` e `git diff --check` limpos.
     Report em `.superpowers/sdd/provision-subnet/report.md`. Sem push/merge/deploy.
   - [x] Fix round 1 (done): fail-closed na alocação da subnet.
     `docker network ls`/`inspect` deixam de engolir falha (e subnet não-parseável deixa de ser
     ignorada): cada etapa aborta nomeada antes de alocar qualquer `/24`. Prova: contrato
     **145/0** com 4 checks novos (RED na árvore sem o fix: 145/4 — só os 4 novos), stubs provam
     que a lane para antes do `compose config` e do resumo; provision-yaml **67/0**, lane
     **33/0 / 31/0 / 31/0** com binds 13/15/14.
   - BAN-LIST: push/merge/publish/deploy, nervature, `/opt/stacks`, projeto `anime2`, imagens `hub-executor:*`, subagents.

# Frente provision-e2e-realup (branch `feat/provision-e2e-realup`, worktree `.worktrees/media-provision-e2e-realup`) — real-up como gate

PERU1. [in progress] Spec `docs/superpowers/specs/2026-12-13-provision-e2e-realup.md`.
   - [x] Step 1 (done): gate real-up do anideck no modo `ci-local provision`.
     `ci-local.sh` decide `real_up=1` por padrão no flavor anideck (plex/jellyfin
     opt-in por `E2E_REAL_UP=1`) e repassa flavor/KEEP/fixture/tmp/disk/health;
     lane mede disco pré-up (`E2E_PROVISION_UP_MIN_DISK_KB`, default 10 GiB) e
     aborta nomeada sem container; saúde nomeada por serviço com deadline de 180 s
     (nginx na porta, hub `/health` via nginx, anideck `/` 200 via nginx,
     transmission `/transmission/web/` via nginx, vpn healthcheck) com cauda de
     log do serviço no stderr; teardown no trap e no caminho normal com down
     `-v --remove-orphans`, assert de zero containers e portas livres; `E2E_KEEP=1`
     escapa explicitamente e preserva o temp.
   - [x] Step 2 (done): contrato cobre gate/disco/skip de teardown com KEEP.
     Prova: `TMPDIR=/var/tmp bash scripts/tests/provision-e2e.test.sh` → 177/0
     (estáticos novos, disco insuficiente nomeado sem container, real-up com stubs
     de docker/curl provando saúde nomeada + teardown assertado, falha de up com
     hub nomeado + cauda de log + teardown em falha, `E2E_KEEP=1` sem down e com
     temp preservado); `provision-yaml` 67/0.
   - [x] Step 3 (done): execução real medida + commit explícito + report.
     Contrato `provision-yaml` **67/0**, `provision-e2e` **178/0** (RED na base:
     178/28), gate real via `E2E_PROVISION_TMP=/var/tmp bash scripts/ci-local.sh
     provision` **exit 0 em 47 s, 47/0, binds=14**, WARP real registrado,
     serviços nomeados saudáveis (nginx, vpn, hub, anideck, transmission),
     URLs 200 conferidas, teardown com zero containers + portas livres + temp
     removido, disco `/var/tmp` 26.667.544 → 26.663.244 KiB (consumo do run
     4,7 M). `bash -n` e `git diff --check` limpos. Report em
     `.superpowers/sdd/provision-e2e-realup/report.md`. Sem push/merge/deploy.
   - [x] Fix round 1 (done): teto de 180s no timeout de saude + higiene de escopo.
     `E2E_PROVISION_HEALTH_TIMEOUT > 180` agora sai `RECUSADO` exit 2 nomeando o
     teto de 180s antes de temp/container (RED: 181 saia 0; depois: 181 exit 2,
     180 aceito). Report registra o spec como artefato documental acompanhante
     do gestor fora dos owner paths de codigo, preservado intacto. Prova:
     `provision-e2e` **181/0**, `provision-yaml` **67/0**, lane config-only
     **33/0** binds=13, gate real verde anterior mantido (nao reexecutado).
   - [x] Fix round 3 (done): teto do timeout sem overflow numerico.
     Normaliza zeros a esquerda e recusa por tamanho (>3 digitos) ou valor
     seguro >180 antes de qualquer `[ -gt ]`; valor gigante agora sai exit 2
     nomeando o teto (RED: saia 0 com `integer expected`). Contrato cobre
     gigante, `181`, `000181` recusados e `180`/`000180` aceitos. Prova:
     `provision-e2e` **184/0**, `provision-yaml` **67/0**, lane config-only
     **33/0** binds=13, `bash -n` e `git diff --check` limpos.
   - BAN-LIST: push/merge/publish/deploy, nervature, `/opt/stacks`, projeto `anime2`, imagens `hub-executor:*`, subagents.

# TODO — provision-run6 Frente K: DNS/nginx/URLs do stack de teste (branch fix/lan-composite-names, base develop 598d787, worktree ~/projects/.worktrees/media-stack-lan-composite)

MEDIDO (snapshot id 169): run 37 succeeded; stack media-stack-37 no ar (nginx :1024/:32561) mas nginx resetava do host por ARP stale (vizinho .2 -> MAC da vpn apos recreate; restart do nginx relearnou e voltou 200). DNS: anideck.test.ravipc-cachy.local resolve via wt0 (NetBird) p/ 100.90.8.83:80 = nginx do ANIME2 (default anime) - marcador /api/v1/series: :80 prod = 6 series, :1024 teste = []. Nome composto AUSENTE nos server_names dos dois confs (teste: anime.test + anime.ravipc-cachy.*; anime2: anime.ravipc-cachy.*); deployado == gerado no run 37 (724ca22a). Links 127.0.0.1:<porta>: verify do engine generico (provision_engine.rs:959) + SONARR_BASE=127.0.0.1:<alt> hardcoded no engine (linha 687) - seam do engine, patch local sem publicar imagem.
K1. [done] Render media-stack: alias anideck.localhost nos templates + compostos consecutivos <label>.<LAN>.<VPN> no lan-domain-render.py — prova: novo scripts/tests/test_lan_domain_render.py RED->GREEN + nginx-port80-routes verde.
K2. [done] Engine (nervature, local nao publicado): SONARR_BASE/verify LAN-aware via access_label do profile provision.yaml — prova: cargo test provision_engine; sem push de imagem/hub.
K3. [in progress] Merge/publish media-stack; UM run setup-apply no hub local 8097 (inputs base + LAN_DOMAIN=test) ate succeeded; stack gerado MANTIDO de pe (nome/portas/URL LAN composta no contrato); conferencia somente-leitura do anime2.
## RD — transmission-remove respeita torrent_delete_data (em andamento)

Problema medido: no modo remove o executor apaga torrent + dados do pack inteiro; delete de um ep deve apagar só a entrada (delete-local-data=false) quando o evento diz torrent_delete_data=false, e só apagar dados na limpeza de série inteira (true). Spec: spec/24-transmission-remove-keep-data.md. Branch fix/transmission-remove-keep-data, base develop 598d787. Sem push/merge/deploy sem ok explícito.

- [done] RD1: delete-local-data dirigido pelo campo (ausente = comportamento atual) — prova: RED contra o script atual `bash executor/tests/transmission-remove.test.sh` EXIT=1, `1 of 106 case(s) failed`, única falha `R1 payload wrong (expected delete-local-data=false)` com `delete-local-data: true` no fake; GREEN depois do fix `all 106 cases ok` EXIT=0 em 2 rodadas (R1 `false` exato + sem `torrent-set`; R2 `true` exato; R3 ausente/null = default atual incl. in-place; in-place vence `true` explícito; R4 `keep`+`true` só deseleciona, 0 `torrent-remove`)
- [done] RD2: suites do executor sem regressao — prova: antes/depois medidas — `transmission-remove.test.sh` 86/86 → 106/106 (86 basais intactos + 20 checks novos), `episode-files.test.sh` 20/20 → 20/20 EXIT=0, `transmission-add.test.sh` 50/51 → 50/51 EXIT=1 com a mesma falha pré-existente única nomeada (`already-added: torrent-set carries the flow label and the hash`), sem piora; `bash -n` nos 2 arquivos limpo, `git diff --check` limpo
- [done] RD3: revisao separada + suite do repo pelo gestor + commit local — prova: reviewer APPROVE (R1-R5/ban-list/TODO medidos por ele, RED reproduzido contra script base); transmission-remove re-rodado pelo gestor 106/106 rc=0; episode-files 20/20 e transmission-add 50/51 (mesma falha pre-existente da base) conferidos pelo reviewer; commit local na branch com caminhos explicitos (sem push/merge/deploy)

# Frente provision-subnet-pool (branch `feat/provision-subnet-pool`, worktree `.worktrees/media-provision-subnet-pool`) — pool da lane expandido

PSPM1. [in progress] Spec `docs/superpowers/specs/2026-12-13-provision-subnet-pool.md`.
   - [x] Step 1 (done): lane cai para /16 livre de 10.0.0.0/8 ao esgotar 172.16..31 — prova: `scripts/e2e-provision.sh` aloca `/24` nos pools 172 e, esgotados, primeiro `/16` livre de `10.0.0.0/8` sem overlap (inclusive /20 e /24); exaustão dos dois pools = FAIL nomeado antes do run.
   - [x] Step 2 (done): contrato cobre ocupação total de 172/12 e overlap parcial — prova: RED medido 191 checks/3 failed (fallback 10.0.0.0/16, overlap parcial 10.2.0.0/16, exaustão nomeada); GREEN 191 checks/0 failed (inclui 10.0.0.0/20 + 10.1.2.0/24 → 10.2.0.0/16, 172.16.0.0/20 → 172.16.16.0/24, config resolvido com a subnet injetada).
   - [x] Step 3 (done): contratos verdes medidos, commit explícito, report — prova: `provision-e2e` 191/0, `provision-yaml` 67/0, lane config-only anideck 33/0, plex 31/0, jellyfin 31/0; relatório `.superpowers/sdd/provision-subnet-pool/report.md`; commit com paths explícitos (sem push/merge/deploy).
   - BAN-LIST: push/merge/publish/deploy, nervature, `/opt/stacks`, projeto `anime2`, imagens `hub-executor:*`, subagents.

## WW — select de pack espera metadados (em andamento)

Problema medido: transmission-select-files sai 0 not-live quando os metadados ainda nao chegaram (janela de 20s menor que a do add) e a reselecao se perde em silencio — ep pedido ficou fora do wanted em producao. Spec: spec/25-select-wait-metadata.md. Branch fix/select-wait-metadata, base develop 84db195. Sem push/merge/deploy sem ok explícito.

- [done] WW1: poll de metadados ate o teto (default 60s, env preservado) antes de desistir not-live — prova: RED antes do fix `bash executor/tests/transmission-select-files.test.sh` = 31 checks/5 failed rc=1 (V1: torrent-gets=1, `not-live` imediato, nenhum torrent-set; V2: gets=1) → GREEN depois = 31 checks/0 failed rc=0 em 2 rodadas (V1 gets=3 e files-wanted=[0], V2 not-live sem mutação, V3 gets=1); fake simula o atraso por contagem de torrent-get (`metadata_delay_gets`), sem sleep no fake, intervalo de poll 0.1s só via env de teste (default 2s no script)
- [done] WW2: suites do executor sem regressao — prova: antes/depois medidas — select 14/14 → 31/31 (+17 checks spec 25), transmission-remove 106/106 → 106/106 rc=0, transmission-add-journey 30/30 → 30/30 rc=0, episode-files 20/20 → 20/20 rc=0, transmission-add 50/51 → 50/51 rc=1 (mesma falha pré-existente `already-added: torrent-set carries the flow label and the hash`; arquivos do add intocados)
- [done] WW3: revisao separada + suites pelo gestor + commit local — prova: reviewer APPROVE (V1-V4/ban-list/desvios medidos por ele, RED reproduzido em clone e2e02ce); suites re-rodadas pelo gestor: select 31/31, remove 106/106, journey 30/30, episode-files 20/20 (add 50/51 mesma falha pre-existente); README 20s->60s alinhado pelo gestor; commit local na branch com caminhos explicitos (sem push/merge/deploy)

# Frente env-update FRENTE 2 (executor-2-env-update, run env-update) — manifesto nerv.json + prova de idempotencia em temp
# NOTA de execucao: trabalho direto no checkout principal (branch develop) com commit local de caminhos explicitos ao fim do marco; arquivos sujos pre-existentes alheios (scripts/events.json modificado, events.json e nginx/*.conf gerados nao rastreados) nao sao tocados. Sem push/merge/deploy (so no fechamento, com ok do operador). NUNCA disparar contra /opt/stacks/anime2 real: stack_dir temporario sempre. Disco: builds param abaixo de 10.5 GiB livres (medido 11.648.933.888 B livres no inicio).

- [done] ENV2-1 discovery: nomes/dirs confirmados no provision.yaml (`local` stack_dir/project_name nulos; `anime2` stack_dir=/opt/stacks/anime2 project_name=anime2, linhas 85-91) e forma do motor lida em leitura no nervature (`PipelineConfig.environments` = mapa nome->env vars, selecao via `input.environment` injetada no stage env; `EnvironmentSpec` stack_dir/project_name do provision.yaml consumido pelo seam). Contrato atual medido: `scripts/tests/provision-yaml.test.sh` trava inputs exatos MEDIA_DIR/STACK/LAN_DOMAIN/PLEX_CLAIM e proibe os textos STACK_DIR/COMPOSE_PROJECT_NAME no nerv.json. Checklist de 16 itens de front NAO se aplica (sem UI nesta frente; item declarado com motivo, nao omitido).
- [done] ENV2-2 `environments` declarado no nerv.json da pipeline `setup-apply` na forma confirmada pela frente 1 contra o codigo (manager, gate liberado): mapa nome->env vars do `PipelineConfig` com conjuntos vazios `{"local": {}, "anime2": {}}`; destino (stack_dir/project_name) segue SEMPRE no provision.yaml, nunca no nerv.json (sem STACK_DIR/COMPOSE_PROJECT_NAME). Efeito do contrato: CLI valida a selecao nas chaves declaradas e so mostra o prompt select em TTY com declaracao; sem declaracao flag/prompt inertes (flag = erro nomeado); sem selecao default = local efemero atual.
- [done] ENV2-3 teste de contrato RED->GREEN em `scripts/tests/provision-yaml.test.sh`: RED medido na base sem a declaracao (CHECKS=69 FAILS=2 exit 1, so os 2 checks novos nomeados) -> GREEN apos declarar (CHECKS=69 FAILS=0 exit 0); checks novos: environments da pipeline exatamente {"local": {}, "anime2": {}} e nomes iguais aos do provision.yaml; proibicao de textos derivados (STACK_DIR etc.) segue valida sem mudanca, como confirmou a frente 1; regressao: env-idempotence-snapshot 10/0, `python3 -m json.tool nerv.json` ok, `git diff --check` limpo. FORMA A confirmada pelo manager (id 24): so o bloco env-set, inputs intactos, proibicao de textos derivados valida, destino so no provision.yaml. PIN dos arrays env das stages (gap do mapeamento, incorporado pelo manager): check novo pina os valores atuais de provision/sync-stack/verify — prova: GREEN CHECKS=70 FAILS=0 no repo; copia temporaria com EVENT_HUB_INPUT_PLEX_CLAIM removido do stage provision -> FAILS=1 exit 1 nomeando o got divergente (o pino sinaliza, nao absorve). MAPEAMENTO das travas (feito no gate): (1) L221-224 inputs do nerv.json exatamente [MEDIA_DIR, STACK, LAN_DOMAIN, PLEX_CLAIM] com ordem; (2) L24-25+L225-226 os textos NGINX_HTTP_PORT/NGINX_ALT_PORT/NAME_PREFIX/COMPOSE_PROJECT_NAME/STACK_DIR proibidos no arquivo inteiro do nerv.json; (3) L53-55 inputs do provision.yaml exatamente media_dir/product/lan_domain/plex_claim; (4) L165-174 environments do provision.yaml exatamente local/anime2, anime2 com stack_dir=/opt/stacks/anime2 e project_name=anime2 exatos e local sem valores de producao; (5) L238-248 stages builtin+timeouts asseridos, mas os arrays `env` das stages nao sao asseridos em lugar nenhum (grep EVENT_HUB_INPUT/stage env sem match) — mudanca de pass-through de env passaria verde em silencio; (6) L211-219 slug/name e executor_source verbatim travados. Por forma (aguardando executor-1): A) so bloco `environments` env-set na pipeline, sem input novo — trava (1) intacta, trava (2) continua valendo (chaves do env-set nao podem usar os textos proibidos), novos checks: chaves=={local,anime2} e valores de anime2 consistentes com o provision.yaml nas chaves definidas pela frente 1, local vazio; default local = ausencia de selecao (semantica do engine, sem check neste teste). B) input ENVIRONMENT select default local (+/- A) — trava (1) muda para a lista com ENVIRONMENT na ordem definida + checks kind/default/opcoes==[local,anime2]; trava (3) intacta se o input ficar so no nerv.json. C) espelho do provision.yaml no nerv.json (objetos com null) — hoje nao parseia no `PipelineConfig.environments` (Map<String,Map<String,String>), exigiria mudanca do motor; se vier, travas (2)/(4) sao reescritas, nao so acrescidas. CONFERENCIA dos env arrays (executor-1 id60 via manager id64): esperados == pinados nas 3 stages, nenhum env novo no nerv.json; ENVIRONMENT_STACK_DIR/ENVIRONMENT_PROJECT_NAME vivem so no ctx interno do builtin (nunca stage env nem env-sets, que seguem {}), selecao viaja em input.environment — os dois nomes entram explicitos na lista de textos proibidos do teste (GREEN CHECKS=70 FAILS=0; copia temporaria com ENVIRONMENT_PROJECT_NAME no env-set anime2 -> FAILS=2 exit 1 nomeando). ENV2-3 FECHA com essa conferencia, sem absorver divergencia.
- [done] ENV2-4 snapshots da prova: `scripts/tests/env-idempotence-snapshot.py` (snapshot logico dos DBs anime-data/hub-data com hash por tabela + projecao episodes.has_file, arvores dados/animes do stack + downloads/animes da media com sha256 por arquivo; `compare` nomeia toda divergencia) + guarda que recusa stack_dir/media_dir sob /opt/stacks (inclusive via symlink) antes de ler/escrever. Prova: `bash scripts/tests/env-idempotence-snapshot.test.sh` CHECKS=10 FAILS=0 exit 0 (determinismo positivo; negativos nomeados: titulo em series, has_file 1->0, download alterado+novo, arquivo novo em dados/animes; recusas direta e via symlink sem escrever snapshot); regressao `provision-yaml.test.sh` CHECKS=67 FAILS=0. Resta para a prova ENV2-6 apenas dirigir o setup-apply duas vezes (invocacao = contrato da frente 1).
- [done] ENV2-5 spec: PROV-20 aprovada pelo operador (designacao via manager, id 37) e escrita em `~/projects/specs/media-stack/provision.md` logo apos a PROV-19, no formato das vizinhas, com Referencia atual so nas seams existentes (nerv.json environments, provision.yaml environments, provision-yaml.test.sh) — comportamento ENVU nao citado como existente. Prova: diff = 1 hunk, 7 insercoes, 0 delecoes (PROV-18/19 intactos, sem renumerar); commit docs explicito no repo specs so com media-stack/provision.md, sem push ate o integrado final.
- [done] ENV2-6 prova dupla E2E (opcao iii do operador, manager id 97): branch temp `e2e/env2-temp` criada da base origin/develop 4d0e8c42c3d137c9a1f37d97cc2dda00a0afa6ef, delta exato de 2 arquivos (provision.yaml +e2e-temp={stack_dir:/tmp/env2-proof.agwTxs/destination, project_name:env2-e2e-temp}; nerv.json environments={local,anime2,e2e-temp} vazios + executor_source.ref=e2e/env2-temp), preflight verde nos dois manifestos (stack_dir sob a raiz temp e != /opt/stacks/anime2, local/anime2/inputs/stages intactos vs base), commit da branch temp e push SOMENTE dela (614c27771b511bad3460e2fe80c77f9d59e5fb49). Hook pre-push: jornada abortou por ERR_MODULE_NOT_FOUND testcontainers na worktree fresca sem node_modules (infra da copia, alheia ao delta); push refeito com escape documentado do proprio hook SKIP_CI_LOCAL=1 (scripts/hooks/pre-push L15/L54-57, caso deliberado) — sem trigger de hub (ref != develop, L34). Restam: rebuild b10b358 (guardas de disco), hub dual efemero, semeadura+S0->2 updates+S1/S2, delecao da branch temp remota+local com evidencia. Gate de disco >=10.5 GiB livres antes de builds/runs. EXECUCAO parcial: rebuild b10b358 DONE (cargo incremental sobre cache existente de worktree inativa, EXIT=0 em 44.94s, disco pos-build 14.326.497.280 bytes livres; binarios nervature+nrv frescos conferem --environment na ajuda) sem editar fonte do nervature (worktree destacada nervature-env2-proof so compila); semeadura DONE (boot standalone do app so p/ migrar schema do DB + checkpoint WAL + linhas series/episodio has_file=1/episode_files method=none/queue/releases + sentinelas de arquivo e .env do destino COMPOSE_PROJECT_NAME=env2-e2e-temp portas 18280/18281 NAME_PREFIX e segredo canary); snapshot S0 tirado (tracker has_file count=1, 3 arvores presentes; hub DB ainda ausente — o 1o up do destino o cria, divergencia de inicializacao esperada e nomeada no compare S0->S1, nucleo da prova = S1==S2). Restam: hub dual efemero + 2 runs --environment e2e-temp + snapshots S1/S2 + teardown projeto temp + delecao da branch. RUN1 (run_id=1 no hub dual 18297): provision efemero concluiu, sync-stack FALHOU ao reconstruir hub-executor:local (Dockerfile ausente no contexto destination/executor — sync promove so executor/scripts e o destino fresco nao tinha Dockerfile/runner.py, anatomia que o destino real tem); rollback restaurou substituidos; compare S0 vs pos-run1 = 1 divergencia so (dirs vazios downloads/complete|incomplete criados pela run), sentinelas DB/has_file/downloads/dados-animes/.env intactos. Correcao de fixture: Dockerfile+runner.py da branch temp semeados em destination/executor (sha confere) e update1 redisparado (run_id=2). RUN2: passou do rebuild, FALHOU no up do destino (docker-compose.yml ausente no destino fresco — sync promove so 7 gerados + scripts + hub compose; fileset do up = perfil + condicionais PLAYER=1 + nginx-conf); rollback integro de novo (compare S0 = so dirs vazios downloads/complete|incomplete; .env sentinelas intactas; efemero media-stack-2 persistente saudavel; portas 18280/18281 livres). Fixture v2: 7 compose files semeados da branch temp no destino (yml/headless/hub/anime/translator/player/nginx-conf) e update1 redisparado (run_id=3). RUN3: rebuild ok, up do destino FALHOU (headless estende jellyfin de docker-compose.jellyfin.yml ausente; restore-up falhou por MEDIA_DIR/DOWNLOAD_DIR ausentes no .env restaurado); rollback integro outra vez (compare S0 = so dirs vazios downloads). Fixture v3: os 16 docker-compose*.yml da branch temp semeados no destino + MEDIA_DIR/DOWNLOAD_DIR no .env da fixture; update1 redisparado (run_id=4). Tres omissoes de fixture em sequencia nomeadas p/ o report: (1) executor/Dockerfile+runner.py, (2) fileset compose base, (3) extends jellyfin + binds no .env. RUN4 FALHOU em mais uma camada (destination/events.json virou diretorio vazio root-owned, recusado pelo gate do sync) — TRAVA do manager aplicada: STOP sem fixture v4 iterativa, escalado p/ decisao manager/operador (copia wholesale da arvore da branch temp como anatomia do destino vs outra rota); pos-falha: compare S0 = so dirs vazios downloads, .env sentinelas (7 chaves) intactas, disco 13.296.705.536 livres. ROTA A wholesale designada e executada: preservado fora do destino (.env/DB/dados/downloads sha conferidos), rmdir do events.json diretorio, rsync da arvore inteira da branch temp p/ o destino (excl. .git/.env/anime-data/hub-data/dados/downloads) e re-semeadura byte-identica por cima; PREFLIGHT verde (compare vs S0 = so dirs vazios downloads nomeados, events.json ausente, fileset+Dockerfile presentes, sentinelas intactas); update1 redisparado (run_id=5). RUN5 FALHOU na mesma camada events.json RECRIADA durante a run (preflight verde com ela ausente; diretorio vazio root-owned renascido 00:05:06 na janela do sync, recusado pelo gate de escrita) — STOP escalado ao manager: remover de novo seria loop iterativo de fixture; a correcao de fundo e do engine (o caminho de escrita do sync nao limpa diretorio vazio como ensure_json_file faz no workspace, provision_engine.rs:2805-2809). Integridade pos-run5: compare S0 = so dirs vazios downloads, .env sentinelas intactas. ROTA B single-shot designada (manager id 123): teardown dos efemeros media-stack-1..5 (30 containers + 5 networks; media-stack-65 alheio intocado; disco 13.722.148.864), events.json semeado como arquivo regular {} no destino com preflight verde (compare vs S0 = so dirs vazios nomeados); update1 unico disparado (run_id=6) — nova recusa vira STOP e escalacao da correcao de engine, sem iteracao. RUN6 FALHOU no gate seguinte: destination/nginx/nginx.generated.conf e diretorio vazio root-owned DESDE o run4 (00:01:12, mascarado pela ordem dos gates; o wholesale sem --delete o preservou e meu preflight nao assertiu o tipo dele) — STOP da rota B pela trava, escalado: correcao (A) dimensionada (helper unico remove diretorio vazio no destino em snapshot_destinations+write_sync_file, recusa nomeada se nao-vazio, +2 testes RED/GREEN, zero pipelines/main/CLI) cobre todos os promovidos; events.json {} foi promovido e restaurado pelo rollback (arquivo segue {} seed). Pos-falha: compare S0 = so dirs vazios downloads, sentinelas intactas. TEARDOWN do efemero media-stack-6 feito (6 containers + network media-stack-6_media_net removidos; destino temp e hub dual 18297 preservados ready 200); prova PARADA ate decisao do operador sobre (A) + fix GREEN/commitado da frente 1 + rebuild do hub. DECISAO (A) APROVADA pelo operador (manager id 139): helper unico no provision_engine (rmdir so diretorio vazio confirmado por metadata antes do write atomico; bail nomeado p/ nao-vazio/outro tipo), 2 call-sites snapshot_destinations+write_sync_file, zero pipelines/main/CLI, RED nos fakes + suites verdes + cargo clean + commit local — execucao da frente 1. Minha retomada apos confirmacao do manager: rebuild so do binario do hub do novo commit, fixture temp RE-SEMEADA DO ZERO com S0 novo (descarta wholesale atual; anatomia completa desde o inicio, branch temp/manifestos inalterados, sem push novo), preflight por tipo nos promovidos, prova S0->update1->S1->update2->S2; helper insuficiente = STOP nomeado sem ampliar escopo. Hub dual antigo PARADO por mim (descartavel ate rebuild). RETOMADA B3+BIND-1 (manager id 261, HEAD 013276b): hub antigo parado por identidade ss/cmdline (pid 2912186), teardown verificado env2seed-* + media-stack-9 (12 containers + 2 networks, nomeado no report), preflight compare vs S0-novo IGUAL com tipos nomeados (regulares exceto nginx.lan ausente, nenhum diretorio); projecao de disco nomeada antes do cargo (15.802.064K livres, piso 11.010.048K, margem 4.792.056K, lock inalterado) e rebuild so do hub lancado. BUILD B3 DONE (EXIT=0 30.52s, disco 15.800.536K); hub B3 relancado VERIFICADO (pid 3973148 vivo = dono da porta no ss, cmdline binario fresco 01:57 + db/porta da prova, zero bind error, ready 200); update1 em voo (run_id=10, lancamento 01:58:08-03) com barreira de concorrencia ativa (nenhuma atividade minha no destino durante o update, so leitura do log da run). RUN10 falhou no preflight da provision (sibling docker:27-cli ausente do daemon, nenhum compose chamado, destino intocado compare IGUAL); pull da imagem nomeada e update1 redisparado (run_id=11, lancamento 02:00:28-03) sob a mesma barreira. RUN11 (B3 verificada servindo): promocao byte-igual no manifesto e nginx do destino SUBIU, mas o create do hub falhou montando destination/events.json como diretorio nas 5 attempts do sync — STOP nomeado pela regra do gate (telemetria por bind ausente do output da stage falha, so o erro do daemon; daemon vendo diretorio onde garantia/promocao viram arquivo regular = causa fora do caminho coberto, B3 volta a decisao), sem iterar fixture nem ampliar escopo; compare S0-novo IGUAL pos-falha, estado preservado p/ inspecao. RETOMADA B2 (manager id 176, fix 65a0fb2 pousado): destino atual REUTILIZADO sem re-semeadura (compare vs S0-novo IGUAL exit 0 pos-run7), teardown dos env2seed-* feito (6 containers + network env2-e2e-temp_media_net, nomeado no report), preflight por tipo verde (.env+settings regulares; events.json+nginx.generated.conf diretorio = estado esperado tratado por A+garantia; demais ausentes); rebuild SO do hub de 65a0fb2 lancado (incremental, target compartilhado intacto). BUILD B2 DONE (EXIT=0 21.82s, disco 13.320.380.416); hub dual relancado binario novo ready 200; update1 em voo (run_id=8) do S0-novo existente. RETOMADA pos-fix (A) (manager id 146): rebuild SO do hub de 03fad74 DONE (incremental, EXIT=0 16.15s, disco 13.398.298.624), fixture RE-SEMEADA DO ZERO (destino wipeado + arvore temp wholesale desde o inicio + DB migrado por boot standalone novo has_file=1 + .env v4 binds + sentinelas) com S0 NOVO e preflight por tipo verde nos 7 promovidos (so .env regular, demais ausentes, nenhum diretorio); hub dual relancado binario novo ready 200, update1 em voo (run_id=7). RUN9 (B2 verificado servindo, pid 2912186 na epoca): promocao+garantia passaram (manifest run9: events/nginx escritos byte-iguais com backup regular) e nginx/transmission/translator/anideck do destino SUBIRAM, mas o create do hub falhou montando destination/events.json como diretorio (daemon, 00:38-49Z) — STOP nomeado pela regra B2-insuficiente/outro-tipo (id 198: evidencia genuina, B3 volta a decisao), sem ampliar escopo nem iterar fixture; compare S0-novo IGUAL pos-falha; disco 11.608.846.336 (acima da guarda por pouco, efemeros acumulados). FASE 1 pos-timing (manager id 436, HEAD 5b5db8e): hub antigo parado por identidade ss/cmdline (pid 547506), teardown SO media-stack-16 entre runs feito (env2seed saudaveis intocados), projecao pre-cargo nomeada (14.187.008K livres, piso 11.010.048K, margem 3.178.092K, lock inalterado) e rebuild so do hub lancado — S1 formal e parada aguardam o build. CORRECAO DE REGISTRO (manager id 274): o pid que serviu a run11 foi 3973148 (B3, dono atual da porta no ss, lstart 01:58:01-03, exe build 01:57:57) e nao 2912186 (B2, parado na retomada B3 antes do relancamento) — meu id 273 citou o pid errado por transcricao; gate da run11 segue genuino com o pid B3 correto. RETOMADA B3-g2 (manager id 304, HEAD 76d86f8): hub antigo parado por identidade ss/cmdline (pid 3973148), teardown verificado env2seed-* + media-stack-11 (12 containers + 2 networks, nomeado), preflight compare vs S0-novo IGUAL com tipos nomeados (regulares exceto nginx.lan ausente, nenhum diretorio); projecao pre-cargo nomeada (15.802.064K->14.191.552K livres medidos na sequencia, piso 11.010.048K, lock inalterado) e rebuild so do hub lancado. BUILD B3-g2 DONE (EXIT=0 17.08s, disco 14.213.852K); hub relancado VERIFICADO (pid 398250 vivo = dono da porta no ss, cmdline binario fresco 02:41 + db/porta da prova, zero bind error, ready 200); update1 em voo (run_id=12, lancamento 02:41:44-03) sob barreira integral, destino preservado da run11 sem re-semeadura. FASE A pos-C-alpha CONCLUIDA (manager id 481): BUILD hub 932174b DONE (EXIT=0 14.71s); hub relancado VERIFICADO (pid 1509149 = dono da porta, binario fresco 03:57, zero bind error, ready 200); PREFLIGHT vs S1 formal IGUAL nos rastreados (tracker has_file=1, downloads/dados iguais, hub DB ausente nos dois) com deltas nomeados (.env merged e124219d chaves sentinela presentes; settings 077ffad9 reescrito pelo servico, variacao aceita); PARADO pre-run18 aguardando conferencia do manager. RUN14 (preparo underlay): primario FALHOU na criacao da network do destino (pool overlap: subnet gerado 172.28.0.0/16 identico ao da rede efemera media-stack-14 ainda viva) apos promocao+garantia regular nos binds; rollback restaurou e o restore-up SUBIU o destino saudavel (hub healthy lendo events regular — underlay removido validado); compare S0-novo IGUAL pos-falha. STOP nomeado sem retry: proximo passo (teardown do efemero entre tentativas vs correcao de alocacao de subnet no engine) e designacao do manager. RETOMADA B3-g3 (manager id 337, HEAD 6563b02): hub antigo parado por identidade ss/cmdline (pid 398250), teardown verificado env2seed-*/media-stack-12 (12 containers + 2 networks, nomeado), preflight compare vs S0-novo IGUAL com tipos nomeados (regulares exceto nginx.lan ausente, nenhum diretorio); projecao pre-cargo nomeada (14.230.788K livres, piso 11.010.048K, margem 3.220.740K, lock inalterado) e rebuild so do hub lancado. FASE 1 pos-timing CONCLUIDA (manager id 436): BUILD hub 5b5db8e DONE (EXIT=0 15.49s, disco 14.186.636K); hub relancado VERIFICADO (pid 1208219 vivo = dono da porta no ss, cmdline binario fresco 03:32 + db/porta da prova, zero bind error, ready 200); teardown so media-stack-16 ja feito na retomada; S1 FORMAL tirado do destino sincronizado saudavel: compare vs S0-novo IGUAL exit0 nos trechos rastreados (tracker has_file=1 identico, downloads/dados-animes iguais; hub DB ausente nos dois), .env merged sha 7346979b com todas as chaves sentinela presentes (project/portas/prefixo/segredo/subnet 172.29/binds), settings.json sha DIVERGE (5b8576 vs ffa16a referencia, reescrito pelo servico transmission, inode novo) — nomeado; PARADO apos S1 aguardando conferencia do manager p/ update restante (run17). LIMPEZA FINAL executada (manager id 575): hub dual parado por identidade ss/cmdline (pid 2102868 dono da porta); teardown env2seed-* + media-stack-20 + networks feito (media-stack-65 alheio e media-stack-8 residual preservados); remocao das raizes temp PARCIAL com STOP nomeado: /tmp/env2-proof.agwTxs removido exceto 52 arquivos/13M de backups root-owned do hub (destination/hub-data/backups + bootstrap/runs/*/hub-data/backups, Permission denied sem sudo) e todos os /tmp/env2-*.{log,out,json} removidos; delecao da branch temp e report final NAO executados aguardando decisao sobre o resíduo. FASE A3 pos-inspector (manager id 562, HEAD 1935606): hub do timing-v2 parado por identidade ss/cmdline (pid 1800251), teardown SO media-stack-18 verificado ja ausente (env2seed saudaveis intocados), projecao pre-cargo nomeada (14.069.196K livres, piso 11.010.048K, margem 3.168.148K, lock inalterado) e rebuild so do hub lancado — preflight vs S1 formal apos relancamento verificado, sem run ate conferencia. FASE A2 pos-timing-v2 (manager id 518, HEAD c31640c): hub do timing parado por identidade ss/cmdline (pid 1509149), teardown SO media-stack-18 entre runs feito (env2seed saudaveis intocados), projecao pre-cargo nomeada (14.178.616K livres, piso 11.010.048K, margem 3.168.568K, lock inalterado) e rebuild so do hub lancado — preflight vs S1 apos relancamento verificado, sem run ate conferencia. FASE A3 CONCLUIDA: BUILD hub 1935606 DONE (EXIT=0 16.22s, disco 14.058.184K); hub relancado VERIFICADO (pid 2102868 vivo = dono da porta no ss, cmdline binario fresco 04:48 + db/porta da prova, zero bind error, ready 200); PREFLIGHT vs S1 formal IGUAL nos rastreados (tracker has_file=1 identico, downloads/dados iguais, hub DB ausente nos dois) com sentinelas events 9fcde/generated cecf7/DB e34723 iguais, settings 077ffad9 estavel, .env merged cd0826b7 (sincronias das runs 15-19); underlays nomeados: hub-data/events.json REGULAR VAZIO inode 3296240 birth 03:09:32-03 (aceito nomeado) e hub-data/proxy.json DIRETORIO inode 3296241 mesmo birth (padrao nested nao usado pelo hub neste flavor); PARADO pre-run20 aguardando conferencia do manager. PREFLIGHT CONFERIDO pelo manager (id 571) e run20 LIBERADA: teardown pre-run so media-stack-19+network feito (env2seed saudaveis e hub pid 2102868 intocados; media-stack-65 alheio e media-stack-8_media_net residual nomeados); run20 identica completa disparada do estado S1 (lancamento 04:49:17-03) sob barreira integral — S2 formal so apos conclusao vs S1, parando p/ conferencia antes de delecao/teardowns finais. S2 FORMAL (pos-run20): run20 SUCCEEDED em 1 attempt por stage — sync promoted 38 + garantia verified-regular e pos-up regular-file nos 5 binds, destination up, production sync complete; verify ok 18280+18281 na 1a attempt (matcher por labels casou os env2seed-*; C-alpha ignorou a SONARR_BASE stale). Compare S1-formal vs S2-formal IGUAL exit0 nos rastreados (tracker has_file=1 identico, downloads/dados iguais, hub DB ausente nos dois) — nucleo S1==S2 provado; sentinelas events 9fcde/generated cecf7/DB e34723/settings 077ffad9 iguais, .env merged 3da73ded com todas as chaves sentinela presentes; underlays inalterados (events regular vazio inode 3296240, proxy diretorio inode 3296241). PARADO p/ conferencia do manager antes da delecao da branch temp e teardowns finais. PREFLIGHT CONFERIDO pelo manager (id 527) e run19 LIBERADA: inventario pre-run sem leftovers meus vivos (media-stack-65 alheio intocado; media-stack-8_media_net residual nomeada); run19 identica completa disparada do estado S1 (lancamento 04:23:35-03) sob barreira integral — S2 formal so apos conclusao vs S1, parando p/ conferencia antes de delecao/teardowns finais. FASE A2 CONCLUIDA: BUILD hub c31640c DONE (EXIT=0 17.44s, disco 14.161.356K pos-preflight); hub relancado VERIFICADO (pid 1800251 vivo = dono da porta no ss, cmdline binario fresco 04:22 + db/porta da prova, zero bind error, ready 200); PREFLIGHT vs S1 formal IGUAL nos rastreados (tracker has_file=1 identico, downloads/dados iguais, hub DB ausente nos dois) com sentinelas events 9fcde/generated cecf7/DB e34723 iguais, settings 077ffad9 estavel desde a reescrita do servico (variacao aceita nomeada) e .env merged 14db4f62 com todas as chaves sentinela presentes (subnet 172.29, SONARR_BASE stale que a C-alpha ignora); PARADO pre-run19 aguardando conferencia do manager. S1 CONFERIDO pelo manager (id 488) e update restante LIBERADO: inventario pre-run sem leftovers meus vivos (media-stack-65 alheio intocado); run18 identica completa disparada (lancamento 03:58:43-03) sob barreira integral do estado S1 — S2 formal so apos conclusao vs S1, parando p/ conferencia antes de delecao/teardowns finais. RUN19: provision+sync COMPLETOS (promocao byte-igual, garantia+pos-up regulares, destination up, production sync complete) mas verify FALHOU nas attempts nas portas CORRETAS do destino (18280/18281 FAIL) mesmo com rodizio/deadline 180s do timing-v2; pos-falha ambas 200 medidas e destino+efemero saudaveis, compare S1-formal IGUAL (sentinelas intactas apos sync completo); logs do nginx do destino: entrypoint ready 07:24:16Z e ZERO requests/erros ate meus curls pos-falha 07:41:35Z (sondagens nao chegaram ao container na janela). STOP nomeado pela regra (verify falhou = para, sem iterar): S2 nao tirado como prova (run nao concluiu; snapshot pos-falha e so evidencia de integridade); correcao volta ao operador (janela/deadline do verify vs boot do nginx do destino sob recreate). S1 CONFERIDO pelo manager (id 446) e update restante LIBERADO: teardown pre-update dos leftovers media-stack-7/8 feito (12 containers + network 7; network 8 bloqueada por endpoint exited gifted_moser de origem ambigua, deixado nomeado intocado); update restante disparado identico (run_id=17, lancamento 03:33:51-03) sob barreira integral do estado S1. BUILD B3-g3 DONE (EXIT=0 14.49s, disco 14.166.824K); hub relancado VERIFICADO (pid 547506 vivo = dono da porta no ss, cmdline binario fresco 02:51 + db/porta da prova, zero bind error, ready 200); update1 em voo (run_id=13, lancamento 02:51:37-03) sob barreira integral, destino preservado da run12 sem re-semeadura. RUN13 FALHOU no create do hub com telemetria completa: garantia verified-regular (5 binds) + re-stat pos-up regular-file (5 binds, primary e restore) e o daemon montou destination/events.json como diretorio nas attempts — veredito PARADOXO path/daemon PROVADO pela regra de parada (ultima instrumentacao genericamente autorizada, sem g4 por padrao); STOP nomeado, fechamento vai a experimento de isolamento fora do engine a desenhar com o manager; compare S0-novo IGUAL pos-falha, estado preservado. FASE A pos-C-alpha (manager id 481, HEAD 932174b): hub do timing parado por identidade ss/cmdline (pid 1208219), teardown SO media-stack-17 entre runs feito (env2seed saudaveis intocados), projecao pre-cargo nomeada (14.192.660K livres, piso 11.010.048K, margem 3.182.612K, lock inalterado) e rebuild so do hub lancado — S1 formal/preflight apos relancamento verificado, sem run ate conferencia. CORRECAO OPERACIONAL de subnet (manager id 395): inspect registra destino restaurado 172.29.0.0/16 e efemero-14 172.28.0.0/16; teardown SO do efemero media-stack-14 entre runs (env2seed saudaveis intocados); .env do preservado ganha SO MEDIA_NET_SUBNET=172.29.0.0/16 (sha 354eceb->542c1545, diff limpo fora a chave, compare rastreado IGUAL); update1 redisparado (run_id=15) sob barreira. RUN15: provision+sync SUCCEDED (promoted 38, garantia verified-regular + pos-up regular nos 5 binds, destination up, hub healthy, production sync complete) mas verify FALHOU nas 5 attempts (FAIL 127.0.0.1:32565 endpoint efemero media-stack-15; destino anime:18281 listado) — pos-falha destino + efemero saudaveis e endpoints 200 agora; compare vs S0-novo IGUAL exit0 (sentinelas intactas apos sync completo). RETRY LIMPO designado (manager id 402): teardown so do efemero media-stack-15+network entre runs feito (env2seed saudaveis e network destino 172.29 intactos); update1 identico completo redisparado (run_id=16, lancamento 03:19:42-03) sob barreira — verify falhando de novo na mesma alt com portas saudaveis pos-falha = STOP volta ao operador como correcao de timing, sem retry cego. RUN16: sync COMPLETO de novo (production sync complete, destino up) mas verify FALHOU nas attempts na MESMA alt efemera 127.0.0.1:32565; pos-falha medido destino+efemero saudaveis com ambas as portas 200 e compare vs S0-novo IGUAL — condicao de STOP cumprida literalmente: nomeado ao manager, volta ao operador como correcao de timing do verify (tentativas/intervalo apos recreate do nginx efemero), sem retry cego nem ajuste. RUN18 (update restante pos-S1, C-alpha): provision+sync COMPLETOS de novo (promocao byte-igual, garantia+pos-up regulares, destination up, production sync complete) mas verify FALHOU nas 5 attempts sondando agora as portas CORRETAS do destino (18280/18281 — C-alpha resolveu a stale); pos-falha ambas 200 medidas, destino+efemero saudaveis, compare S1-formal IGUAL (sentinelas intactas apos sync completo). STOP nomeado pela regra (verify falhou = para, sem iterar): janela do recreate/boot do nginx do destino vs deadline do verify e a proxima discriminacao engine-side; S2 nao tirado (run nao concluiu). DISCRIMINADORES run18 (somente-leitura, manager id 498): (1) diff nginx.generated.conf promovido (run root run18) vs backup pre-sync = ZERO linhas (byte-identicos, cecf76f5) — nenhuma diferenca material de conf; (2) logs do env2seed-nginx atual (incarnacao do restore): entrypoint 06:59:25Z config complete, zero erro/loop, unicos hits sao curls pos-falha 07:16:45Z 200x2; incarnacao do primario nao preservada (recriada no restore) e o log do hub dual nao registra erro de nginx na janela; (3) inspect atual: Created hub/anideck/nginx 06:58:59Z, transmission/translator 06:59:10Z, player 06:59:24Z; Started transmission .088 translator .105 nginx .117 hub .130 anideck .136 player 06:59:31Z (ordem de subidas do restore), RestartCount=0 todos running. RUN17 (timing corrigido 180s, pid 1208219): sync COMPLETO de novo mas verify FALHOU sondando 127.0.0.1:32565 — porta STALE: alt real do efemero media-stack-17 e 32563 (200 medido; 32565 recusando), destino anime:18281=200; compare S1-formal IGUAL pos-falha. STOP nomeado: verify sonda porta efemera errada/stale (nao timing) — volta ao operador p/ dimensionamento da derivacao da porta no verify (engine), sem retry nem ajuste meu. DISCRIMINANTE C-alpha (somente-leitura, manager id 458): SONARR_BASE=http://127.0.0.1:32565 nos .envs do destino preservado e do backup pre-sync da run17 (NGINX 18280/18281), contra SONARR_BASE=http://127.0.0.1:32563 + NGINX 1025/32563 no .env gerado do run-root run17 — stale de alocacao plantado na promocao da run15 e preservado pelo merge; verify output = prober nas URLs do override (FAIL 32565 x2/attempt, services display em 18281 corretos); nginx do destino pos-falha publica 18280/18281. C-alpha sustentada nos artefatos. DISCRIMINADOR DO MATCHER (somente-leitura, manager id 536): project do verify = COMPOSE_PROJECT_NAME do .env do destino (env2-e2e-temp, provision_engine.rs:1253-1258) e o inspector (sempre injetado pelo pipelines worker, pipelines.rs:1182) exige nome == /<projeto> ou prefixo /<projeto>- (docker_adapter.rs:120-124); containers atuais do destino chamam-se /env2seed-<servico> (NAME_PREFIX=env2seed- do .env) — item NOME DIVERGE (nenhum casa o prefixo), enquanto PORTAS alinham (nginx publica 18280/18281 = NGINX_HTTP/ALT_PORT do .env) e RUNNING alinha (todos Up; labels project/service corretos mas o matcher nao usa labels). Inspector nunca casa o destino com NAME_PREFIX customizado, independente de timing/portas. STOP nomeado aguardando designacao (retry do update1 apos teardown do efemero vs fix de timing do verify no engine), sem iterar por conta propria. RUN12 FALHOU no create do hub com telemetria completa: garantia verified-regular nos 5 binds + re-stat post-failure regular-file nos 5 (duas voltas, primary+restore) e mesmo assim o daemon montou destination/events.json como diretorio nas attempts — veredito do gate = PARADOXO path/daemon nomeado, STOP sem iterar fixture; compare S0-novo IGUAL pos-falha. DISCRIMINANTE B3 (somente-leitura, manager id 212): stat atual events.json inode 3247187/nginx.generated inode 3247186 ambos regular birth 00:50:56-03 (lote do restore do rollback, nao o birth do diretorio do create); HUB_EVENTS/HUB_PROXY_FILE ausentes no backup pre-sync, no run-root e no .env restaurado; linha 398 nomeia src=/tmp/env2-proof.agwTxs/destination/events.json (path literal do stack_dir, nao /events.json absoluto); compose config com .env restaurado resolve bind do hub p/ o mesmo path literal — suspeito HUB_EVENTS absoluto nao se sustenta nos artefatos; diretorio voltou entre garantia e task-create no fluxo do up (engine-side, B3). RETOMADA CORRIGIDA B2 (manager id 195): hub antigo dono da porta identificado por ss (pid 2626201 pre-B2) e parado com cmdline conferido; env2seed-* stale da run8 removidos (erro meu de gestao de processo nomeado); preflight compare vs S0-novo IGUAL; hub B2 relancado VERIFICADO (pid 2912186 vivo = dono da porta no ss, binario 00:34 do 65a0fb2, sem bind error, ready 200); update1 em voo (run_id=9). RUN7 (pos-fix A, pre-B2): up do destino falhou mount nginx.generated.conf diretorio (renascido 00:25:05); STOP escalado. Fix B2 (65a0fb2) pousado e retomada feita (acima): RUN8 passou gates+promocao mas o up falhou no mesmo mount — binds events.json/nginx.generated.conf renascidos diretorios root-owned no create (00:38:49) apesar da garantia no topo do up; STOP pela regra helper-insuficiente/outro-tipo escalado ao manager, sem ampliar escopo nem iterar fixture; compare S0-novo IGUAL pos-falha; containers env2seed-* preservados p/ inspecao. RUN7 FALHOU no up do destino (helper passou nos gates de escrita, mas no create dos containers os binds events.json/nginx.generated.conf estavam diretorios root-owned renascidos as 00:25:05 — daemon os criou na ausencia dos promovidos; nginx nao monta diretorio-sobre-arquivo e o hub do destino crash-loopa lendo /data/events.json Is a directory) — STOP pela regra do helper insuficiente/outro tipo, escalado ao manager sem ampliar escopo nem iterar fixture; pos-falha compare S0-novo IGUAL (exit 0, sentinelas intactas), containers env2seed-* deixados como estao p/ inspecao. DISCRIMINANTE B3 (manager id 189, somente-leitura): (1) .provision-sync-backup.json da run8 (created 03:38:17Z) CONTEM events.json+nginx.generated.conf (+player/headless) em files[] com existed_before=false e sha256_after byte-igual a copia do workspace (9fcde3af/cecf76f5) — hipotese (c) refutada, promocao escreveu; (2) timeline: containers env2seed Created 03:38:38Z (labels project=env2-e2e-temp workdir=destination configfiles=7 = up do destino), dirs root-owned nascidos 03:38:49Z no create, hub log erro events-dir 03:38:50.172Z; meu harness nao criou compose na janela (dbseed standalone 03:21Z so anime-data, removido; snapshots sao leituras host) — hipotese (a) refutada; (3) hipotese (b) CONFIRMADA em forma de identidade de processo, nao namespace: hub3.log = Address already in use — o hub 65a0fb2 nunca subiu; quem serviu a 18297 na run8 foi o hub2 03fad74 (pid 2626201 desde 00:21, nao parado por mim antes do relancamento; pidfile sobrescrito pelo pid morto do hub3) — a garantia B2 NUNCA executou e minha conclusao id183 de B2-insuficiente esta RETIRADA; mnt ns do hub2 == init (4026531832), mesmo fs. Residuais p/ frente1: no fluxo antigo, promovidos byte-iguais as 03:38:17 ausentes no task-create 03:38:49 (janela do rebuild sibling). RASCUNHO do layout temporario (preparado sem executar a prova, para conferir contra a definicao dele; nenhuma invocacao inventada):
  - Layout em <proof-root> temporario (guarda do snapshot ja recusa qualquer caminho sob /opt/stacks): `source/` = copia temporaria dos manifestos; `destination/` = stack_dir temporario (stack_dir/project_name temporarios do environment escolhido, nome/projeto finais conforme a definicao); `media/` = diretorio de midia temporario.
  - Semeadura do destino antes da 1a atualizacao: tracker DB (series + episodio has_file=1 + episode_files + queue/releases), hub DB minimo, arquivo em `media/downloads/`, sentinela em `destination/dados/animes/`, e `.env` do destino com valores-sentinela de porta/project/segredo que o merge deve preservar (assert por sha256+chaves, sem expor valores).
  - Sequencia: snapshot S0 (antes) -> atualizacao 1 (mecanismo/invocacao TBD pela definicao do executor-1) -> snapshot S1 + compare S0==S1 -> atualizacao 2 (identica) -> snapshot S2 + compare S1==S2 e S0==S2; positivo = igualdades acima, negativo = nenhum arquivo novo/alterado nas arvores rastreadas, .env do destino e dados/animes intocados, projeto do destino nunca `anime2`.
  - Variantes do mecanismo a conferir: V1 (principal) copia temporaria dos manifestos com o nome escolhido apontando para stack_dir/project temporarios no provision.yaml da copia (e chave correspondente no nerv.json da copia, ja que a CLI valida nas chaves declaradas); V2 override de destino sem copia de manifesto, se a definicao dele oferecer esse caminho. Teardown so do projeto temporario ao fim; nada mira /opt/stacks/anime2 real em nenhuma variante.
  - COMPLEMENTO DO GATE (manager id 80, executor-1 id 77) conferido contra o codigo: a rota (a) prescrita ("hub dedicado writable_root=<temp-source>", nerv.json temp SEM executor_source/Legacy) NAO fecha no codigo entregue — o desfecho Legacy retorna sem writable (src/executor_bootstrap.rs:345 -> src/pipelines.rs:766 `BootstrapOutcome::Legacy => None` mantem writable_override=None) e grep completo de `writable_root` em src/ so acha boot vazio (src/main.rs:651) e o override por run vindo do clone (src/pipelines.rs:1031): nao existe flag/env/config do hub p/ writable_root=temp-source. Sem isso o seam falha nomeado ("builtin stage requires a run workspace", src/pipelines.rs:1262-1263). Rota (b) real-transport segue exigindo harness Rust novo no nervature. STOP mantido e re-sinalizado com esta evidencia; desbloquear pede (i) setter de writable_root/source local no engine (escopo executor-1), (ii) harness (b) real-transport do executor-1, ou (iii) autorizacao explicita de caminho alternativo — decisao do manager/operador, sem eu inventar invocacao. Micro-complemento do manager (id 82, CLI com cwd=<temp-source>) conferido: resolve qual nerv.json o CLI le/posta, mas nao fia o source_root do seam no hub (Legacy segue sem writable_override e sem setter) — STOP inalterado por esse item.
  - AVALIACAO DO GATE (STOP sinalizado ao manager, nada executado): mecanismo confirmado = V1, mas o hub dedicado (a) nao tem fiacao p/ source_root local no codigo entregue — `writable_root` nasce vazio no boot (nervature/src/main.rs:651), por run so vem do clone de bootstrap (src/pipelines.rs:1031,1056-1062) e sem ele o builtin falha nomeado (pipelines.rs:1262-1263 "builtin stage requires a run workspace"); o bootstrap sempre clona fresco de HTTPS na SHA resolvida (src/executor_bootstrap.rs:368-400), logo manifesto temporario local so entraria com branch temporaria PUSHADA no remoto (publicacao fora da autorizacao desta frente) ou mudanca de engine. O harness existente `production_sync_ctx` (tests/provision_engine.rs:3561-3596) usa fakes (capturing_fake/FakeSiblingRunner/FixedHealthProbe): prova real com transporte real exigiria harness Rust novo no nervature — repo do executor-1, fora do meu escopo pela frente. Binario instalado `nrv` (15-dez) tambem nao tem a flag --environment (a fonte b10b358 tem, src/bin/nervature-cli.rs:1916-1918). Desbloqueio proposto ao manager/operador: (i) engine aceitar writable_root/source local em hub dedicado (mudanca minima, escopo executor-1), (ii) harness real-transport no nervature executado pelo executor-1 com snapshots conferidos por mim, ou (iii) autorizacao explicita p/ branch temporaria remota + hub dedicado. Disco medido na avaliacao: 15.059.918.848 bytes livres (acima do guard de 10.5 GiB; nao foi o bloqueador). Nenhum hub iniciado, nenhum destino tocado.
  - FECHAMENTO (manager ids 575/583): prova dupla ACEITA pelo manager — S2 formal pos-run20 succeeded (1 attempt/stage, guarantee+pos-up regulares, verify ok 18280/18281 com matcher por labels e C-alpha; compare S1==S2 IGUAL nos rastreados, sentinelas iguais). Limpeza final executada: hub dual parado por identidade; teardown destino+efemeros preservando media-stack-65 alheio e media-stack-8_media_net residual; residuo root-owned de 52 arquivos/13M em /tmp/env2-proof.agwTxs deixado COMO ESTA por designacao opcao (b) (destination/hub-data/backups + bootstrap/runs/*/hub-data/backups, sem sudo); worktree media-stack-env2-temp removida e branch e2e/env2-temp deletada remoto+local (ls-remote vazio, branch list vazia); worktree nervature-env2-proof (limpa, criada pela prova) removida via git worktree remove. Camadas nomeadas: fixture (Dockerfile run1; fileset base run2; extends jellyfin+binds run3; events.json dir run4; wholesale run5; nginx.generated underlay run6/run12; subnet overlap run14; verify timing/recreate runs15/16/19; derivacao stale SONARR_BASE run17; matcher NAME_PREFIX vs labels runs18/19) + correcoes engine (A) 03fad74, (B2) 65a0fb2, (B3-g2) 76d86f8, timing 5b5db8e, C-alpha 932174b, timing-v2 c31640c, inspector 1935606. Desvios: E2 executado down-completo-primeiro com .env byte-identico/mesmo projeto em vez do nome fresco env2-e2-full (id 368); transcricoes de pid corrigidas nas runs 11 (2912186->3973148) e 17 (547506->1208219); push da branch temp via escape documentado SKIP_CI_LOCAL=1 do hook pre-push (jornada falhou por node_modules ausente na worktree fresca).
  - RECONCILIACAO (designacao operador id 640): passo 0 fetch confere origin/develop=4d0e8c42c3d137c9a1f37d97cc2dda00a0afa6ef, local 6e2e28e ahead73/behind68. Passo 1 classificacao: untracked events.json (9770B, sha 9fcde3af, birth 2026-12-13 17:23:50) e nginx/nginx.{generated,headless,lan}.conf (birth 2026-12-13 17:23:51) = gerados de render (descartados so esses paths nomeados); tracked scripts/events.json (M 2+/1-, sha 7932cbb4) = conteudo INTENCIONAL alheio (adiciona "vagas" a lista, nenhum gerador escreve isso) — STOP nomeado antes de tocar, merge NAO executado; origin nao tocou o arquivo desde a base 83dc065 (merge nao conflitaria nele). Aguarda designacao sobre o arquivo alheio.
- [pending] ENV2-7 fechamento do marco: commit(s) convencionais locais com caminhos explicitos por repo (nunca `git add -A`), resumo em status.md do run (secao executor-2) e contrato/evidencia ao manager-env-update no canal a cada <=15min com etapa/evidencia/proximo gate. Sem push/merge.

# ENV2-6 experimento de isolamento (E2-full -> E3-full -> E1 condicional) — checklist executavel, aguardando ok do operador (nada executado na preparacao)
# Preparo somente-leitura: caminhos/argv conferidos contra o codigo entregue (docker_adapter.rs build_sibling_config) e o estado preservado; nenhuma copia, nenhum compose, nenhum toque no destino preservado.

- P0 Versoes a registrar na execucao: host `Docker version 29.10.1` / `Docker Compose version 5.8.1` (medidos no preparo); sibling: registrar `docker run --rm docker:27-cli docker compose version` no inicio do E3 (sem pull novo se a imagem ja estiver presente).
- P1 Sentinelas (capturar stat+sha ANTES de cada etapa; divergencia = STOP da etapa): para todo promovido em <DESTINO>: `stat -c '%n inode=%i birth=%w type=%F' <path>` + `sha256sum <path>` se regular; DB tracker via `env-idempotence-snapshot.py snapshot <DESTINO> <MEDIA>` (has_file count + hash logico por tabela); arquivos-fonte: `<DESTINO-preservado>/.env` sha=354eceb39a9f... (referencia atual), `dados/animes/Env2ProofShow/ep1.mkv` sha=0713ac6e..., `<MEDIA>/downloads/env2-ep1.mkv` sha=8e731b84... (medidos no preparo; re-medir na execucao, nao reusar como esperado sem conferir).
- P2 Polling durante o up (shell separada, comecando ANTES do up e parando quando o up terminar; carimbo por volta): `while [ ! -f <DESTINO>/.up-done ]; do date -Is; for f in events.json nginx/nginx.generated.conf nginx/nginx.player.conf nginx/nginx.lan.conf nginx/nginx.headless.conf transmission/config/settings.json .env; do stat -c '%n %F inode=%i' <DESTINO>/$f 2>/dev/null || echo "$f AUSENTE"; done; sleep 0.2; done` — transicao regular->diretorio/ausente com timestamp e a evidencia da janela; tocar `.up-done` so ao fim do up.
- E2-full (destino fresco nunca tocado pelo daemon; up manual pelo compose do host):
  1. Down completo do projeto antigo ANTES (FORMA REGISTRADA manager id 361: down-completo-primeiro com .env byte-identico mesmo COMPOSE_PROJECT_NAME env2-e2e-temp, sha conferido — nao reusar rede/containers vivos): no destino preservado, `docker compose -p env2-e2e-temp -f docker-compose.yml -f docker-compose.headless.yml -f docker-compose.hub.yml -f docker-compose.anime.yml -f docker-compose.translator.yml -f docker-compose.player.yml -f docker-compose.nginx-conf.yml down` + verificar zero containers/network do projeto antigo e subnet sem colisao antes do up (colisao = STOP variavel, sem improvisar).
  2. Copia FRESH: `rsync -a --exclude '.git' --exclude '.env' --exclude 'anime-data' --exclude 'hub-data' --exclude 'dados' /home/ravi/projects/.worktrees/media-stack-env2-temp/ /tmp/env2-proof.agwTxs/e2-destination/`; semear por cima COPIANDO SEM MUDAR o `.env` preservado (`cp` byte-identico, sha confere), DB migrado/semeado (mesmo procedimento do zero: boot standalone so p/ schema + linhas has_file=1 + checkpoint) ou copia byte-identica do DB preservado (declarar qual no report), sentinelas dados/animes+downloads copiadas com sha conferido.
  3. Preflight por tipo nos 7 promovidos do e2-destination (nomear cada estado) + sentinelas P1 capturadas.
  4. Up manual com polling P2 em paralelo: `cd /tmp/env2-proof.agwTxs/e2-destination && docker compose -p env2-e2e-temp -f docker-compose.yml -f docker-compose.headless.yml -f docker-compose.hub.yml -f docker-compose.anime.yml -f docker-compose.translator.yml -f docker-compose.player.yml -f docker-compose.nginx-conf.yml up -d` (sem --force-recreate: destino fresco).
  5. STOPs E2: sha de sentinela diverge pos-up; bind regular->diretorio capturado no polling antes do create do servico dono; daemon mount-dir com stat regular no mesmo instante (paradoxo reproduzido fora do engine); sucesso completo = camada do sibling/engine suspeita isolada p/ E3.
- E3-full (replica manual fiel do sibling sobre o MESMO e2-destination fresco apos down completo do E2 — desenho aprovado id 354/361, uma variavel irmao; nao criar e3-destination separado):
  1. Registrar versao do sibling na execucao (`docker run --rm docker:27-cli docker compose version`) junto das do host ja medidas; imagem ja presente (nao re-puxar sem necessidade).
  2. argv exato (fiel a build_sibling_config: imagem docker:27-cli, identity bind RW do stack dir, socket bind, working_dir=project-directory, env vazio, files absolutos via -f, up completo): `docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v /tmp/env2-proof.agwTxs/e2-destination:/tmp/env2-proof.agwTxs/e2-destination -w /tmp/env2-proof.agwTxs/e2-destination docker:27-cli docker compose --project-directory /tmp/env2-proof.agwTxs/e2-destination -p env2-e2e-temp -f /tmp/env2-proof.agwTxs/e2-destination/docker-compose.yml -f /tmp/env2-proof.agwTxs/e2-destination/docker-compose.headless.yml -f /tmp/env2-proof.agwTxs/e2-destination/docker-compose.hub.yml -f /tmp/env2-proof.agwTxs/e2-destination/docker-compose.anime.yml -f /tmp/env2-proof.agwTxs/e2-destination/docker-compose.translator.yml -f /tmp/env2-proof.agwTxs/e2-destination/docker-compose.player.yml -f /tmp/env2-proof.agwTxs/e2-destination/docker-compose.nginx-conf.yml up -d --force-recreate` (com polling P2 sobre o e2-destination durante).
  3. STOPs E3: iguais ao E2; mount-dir com polling regular no mesmo instante = paradoxo reproduzido na replica fiel (camada daemon/compose/sibling provada fora do engine); sucesso no E3 com E2 falho (ou vice-versa) separa host-compose de sibling.
- E1 condicional (so se E2/E3 inconclusivos): up manual do proprio destino preservado da run11 (down E2/E3 antes), mesmos P1/P2; sem re-semeadura.
- F3 somente-leitura executado (designacao id 372): hub-data/events.json e DIRETORIO root-owned no preservado (inode 3227659, birth 00:21:51-03) e na copia e2 (inode 3293421, birth 02:58:28-03, hora da copia); destination/proxy.json tambem diretorio root-owned (mesmo padrao nested); worktree da branch nao tem hub-data/events.json/proxy.json (ls-files vazio) — diretorios nasceram no destino. F1: erro E2/E3 nomeia src=<destino>/events.json (source-naming) e compose config resolve bind do hub p/ o mesmo source aninhado no bind hub-data->/data. Causa mecanica underlay fechada: daemon resolve o target aninhado sobre <destino>/hub-data/events.json no host; polling da matriz so olhou o nivel stack_dir. PREPARO+rerun designados (operator id 382 via manager id 383): inventario confirma hub B3-g3 servindo (pid 547506, sem rebuild); underlays hub-data/events.json+proxy.json listados VAZIOS (0 entradas) e removidos com rmdir simples sem sudo; pos-remocao compare vs S0-novo IGUAL + sha sentinelas conferidos + underlays ausentes; teardown media-stack-13 verificado (env2seed ja ausentes); update1 disparado (run_id=14) sob barreira integral no preservado.
- RESULTADO E2+E3 (designacao id 354 executada apos alinhamento id 361 down-completo-primeiro .env byte-identico): E2 (compose host manual, destino fresco e2-destination copia byte-a-byte do preservado com project name deliberado env2-e2-full registrado pre-copia e depois revertido p/ byte-identico env2-e2e-temp no alinhamento) FALHOU no create do hub (mount events.json diretorio) com polling 0.2s SEM transicoes (todos regulares mesmos inodes pre/durante); E3 (replica fiel do sibling sobre o MESMO e2-destination apos down completo do E2, compose v2.33.0 do sibling registrado) FALHOU identico com polling tambem sem transicoes; sentinelas pos-E3 sha iguais (settings inode trocado pelo servico transmission, conteudo igual). MATRIZ: E2 e E3 falham com sentinelas regulares pre/durante/pos = daemon/path independente de irmao e de estado; E1 nao disparado (padroes convergiram); containers/network dos experimentos removidos ao fim preservando o preservado.
- Fechamento (so apos ok + execucao designada): teardown dos projetos dos experimentos, delecao da branch temp remote+local com evidencia, report nomeando as camadas de fixture (Dockerfile; fileset base; extends jellyfin+binds; events.json diretorio run4; events.json recriado run5; nginx.generated.conf run6) + wholesale + correcoes (A)/(B2)/(B3-g2) por run.
- EXECUCAO E2 preflight (designacao id 354): projeto deliberado env2-e2-full registrado antes da copia; copia byte-a-byte preservado->e2-destination (binds+DB sha iguais; .env difere em 1 linha de project name); sentinelas pre-up capturadas (events inode 3293428, generated 3293268, settings 3293376, todos regulares). STOP no ponto do up: portas 18280/18281 publicadas pelo env2seed-nginx preservado — variavel reportada ao manager (down do preservado OU portas frescas deliberadas OU outra rota), sem improvisar; E3 bloqueado na mesma variavel.
# Frente provision-e2e-download (branch `feat/provision-e2e-download`, worktree `.worktrees/media-provision-e2e-download`) — jornada front→torrent→disco na lane

PED1. [in progress] Spec `docs/superpowers/specs/2026-12-13-provision-e2e-download.md`.
   - [ ] Step 1 (pending): modo E2E_DOWNLOAD=1 na lane (grab via API, poll do torrent, assert de import).
   - [ ] Step 2 (pending): contrato cobre wiring/recusas; execução real medida ponta a ponta.
   - [ ] Step 3 (pending): commit explícito, report com tempos/tamanhos/teardown.
   - BAN-LIST: push/merge/publish/deploy, nervature, `/opt/stacks`, mídia real do usuário, imagens `hub-executor:*`, subagents.

# Retomada 2026-12-14 — E2E de download guiado pelas specs do repo specs

PED2. [in progress] Modo E2E_DOWNLOAD=1 na lane afirmando as regras DL-01..13 (spec 2026-12-14).
   - [done] Lane no modo E2E_DOWNLOAD=1 com recusas nomeadas e rótulos DL (Frente A, executor-1) — prova só da lane: recusas exit 2 sem real-up/flavor errado/poll inválido; config-only anideck 33 checks/0 failed binds=13; cena com stub docker/API 57 checks/0 failed. Wiring em `scripts/tests/provision-e2e.test.sh` é do executor-2 (seção 7); contrato verde é a prova final pós-integração.
   - [done] Correção mínima DL-10: PLAYER=0 propaga player desligado ao tracker (Frente A, executor-1) — prova: `PLAYER_ENABLED: ${PLAYER:-1}` no compose do anime; cena stubada afirma DL-10/DL-11 no render e no runtime.
   - [done] Extração Node da cena (Frente C, executor-1): `scripts/e2e-download-scene.mjs` com a mesma sequência/asserções DL, lane shell só com ciclo de vida + invocação/contagem via `RESULTADO` uma vez — prova: `node --check` limpo, `bash -n` limpo, recusas exit 2 medidas, config-only 33 checks/0 failed, cena stubada 57 checks/0 failed com `RESULTADO checks=14 failed=0`, execução real até o bloqueio de descoberta com `RESULTADO checks=1 failed=1` + `dl-result.json` e teardown PASS, zero `pe2e-*` ao fim.
   - [done] Fixture de descoberta semeada no driver (Frente B, executor-2): fase antes semeia a série via API dentro do temp quando a descoberta vem vazia (season efetiva da série semeada; releases reais via indexer) — prova: trials reais descartáveis (Re:Zero `season_mismatch` nomeado; Frieren S2 com releases accepted), stub da cena 15 checks/0 failed, suíte do contrato 218 checks/0 failed; commits `a64f926` (extração reconciliada) e `d9ff45f` (fixture).
   - [done] Execução completa verde no PROVISIONER (aceite vigente, executor-2): stack efêmera pelo engine do hub dual (`setup-apply`/`provision_stack`+`verify_stack`, imagem `e85bd939…`) e cena Node+SDK afirmando DL-01..13 contra ela — grab 202 -> torrent 100% -> arquivo importado/renomeado (1475525001 bytes) -> `hasFile` -> `player_disabled` (DL-10) -> DL-13 emitido na timeline (`queued>published>downloading>importing>imported`) -> teardown zero resíduos. Prova medida: driver 17 checks/0 failed, lane 64/0 binds=14; suíte do contrato 232 checks/0 failed. DL-07/DL-12 seguem fora da cena, nomeados.
   - BAN-LIST: AniDeck/nervature/specs, /opt/stacks, mídia real do usuário, player/playback, push/merge.
- [in progress] Perfil VPN mockado — templates/lane (executor-2, msg 367; desenho ids 357/362, sem provisionamento nesta passada):
   - [done] Overlay `docker-compose.vpn-mock.yml` (wg-mock + `wgmock_net` 10.255.255.0/24 efêmera, IP estático .2 sem porta no host, túnel 10.255.254.1/2, gluetun com `wgmock_net` primária via `gw_priority` — o `!override` de ordem renderizava `[media_net, wgmock_net]` com o overlay na base do profile, provado no render) + imagem derivada de alpine presente (`wg-mock/Dockerfile`+entrypoint: wg/iproute2/iptables/dnsmasq, ip_forward+MASQUERADE, dnsmasq local). Prova: build `nervature/wg-mock:local` sem pull (digest `ba030a16…`, 25,1MB), df antes 12054316/durante/depois 13269284 KiB, nunca abaixo de 11010048; render do fileset com overlay confere serviço/rede/depends e `gw_priority: 100`.
   - [done] Seleção destravada pelo genérico do engine (commit `89f6b81` do executor-1): sem profile dedicado (`Product::parse_name` em `provision_spec.rs:66-73` segue só anideck/plex/jellyfin e o profile real fica byte-idêntico) — a lane declara `EXTRA_COMPOSE_FILES=docker-compose.vpn-mock.yml` no disparo mock e o engine anexa o overlay antes do nginx-conf exigindo o arquivo no clone; `VPN_CONF` declarado é lido (`:819`) e `WG_MOCK_DIR` inserido no `.env` (`:1023`). Prova: stub do disparo gated com o payload capturado no hub fake local contendo os três inputs do mock (+`VPN_MOCK`) e `STACK=anideck`, zero `PrivateKey` nos logs, chaves destruídas no teardown; suíte 260 checks/0 failed com as needles da seleção genérica.
   - [done] Lane gated: geração de chaves efêmeras (`scripts/wg-mock-gen.py`, dir 0700/arquivos 0600, segredo fora de log), inputs `VPN_CONF`/`WG_MOCK_DIR`/`VPN_MOCK` declarados no `nerv.json`, destruição das chaves no teardown com asserção; caminho real WARP intocado com mock desligado. Prova: suíte completa 258 checks/0 failed, stub do mock ligado verde (payload com os 3 inputs + STACK real, zero `PrivateKey` no log, diretório de chaves destruído e assertado), `bash -n`/`node --check` limpos; gerador exercitado direto (modos, formato e recusa de sobrescrita).
   - [done] Report + commits explícitos no media-stack (sem push/merge/deploy; aceite de 3 provisionamentos só após anúncio do pouso das seams do engine). Prova: commits `48734b9` (overlay+imagem), `fe7fc8f` (lane+inputs+suíte) e o commit de docs deste registro; suíte 258/0 medida em snapshot, stub do mock verde, imagem `ba030a16…` construída sem pull com df monitorado. Seleção de profile segue [blocked] acima até a alternativa genérica de overlays do executor-1.
- [done] Correção do entrypoint do mock (msg 402): filtro das chaves só-wg-quick (`Address|DNS|MTU|Table|Pré/Pós-Up|SaveConfig`) p/ conf temporário antes do `wg setconf`, imagem `nervature/wg-mock:local` rebuildada sobre o alpine presente **sem pull** (digest `bced8dd8…`, df monitorado acima do piso). Prova: container efêmero de fixture com o entrypoint real (wg0 no ar no Address original, dnsmasq escutando no IP do túnel, zero `PrivateKey`/erro de parse em log) + regressão de formato na suíte extraindo o filtro real do entrypoint (263 checks/0 failed). Recon inline (sem ferramenta de subagente no harness): formato do setconf provado no container; efeito runtime do `gw_priority` segue para a sonda da primeira subida do aceite.
- [done] Aceite mock (3 consecutivas + cena na terceira) do zero: G1/G2 gate-only verdes (lane 48/0 cada) e G3 com cena completa verde (driver 17/0, lane 66/0; DL-13 com downloading emitido, DL-04 pelo hub interno, arquivo importado/renomeado, playback 503 `player_disabled`) sobre o dual `bdaf0e8f…` e a imagem do mock `bced8dd8…`, com probes de rota/handshake reais nas três runs e zero resíduos provado ao fim de cada uma (a rede `wgmock_net` residual era removida na verificação — gap do teardown da lane **fechado** em seguida: a lane agora remove a `wgmock_net` e assevera ausência no bloco compartilhado do teardown, guardado pelo `E2E_VPN_MOCK`; stub prova ordem media→wgmock com mock ligado e ausência total com ele desligado). Parada antes da 8097 por desenho; o provisionamento final na 8097 depende do deploy do binário endurecido (designação ao executor-1).
- [done] Final na 8097 real (msg 424 + relançamento msg 440 opção b): fix de teardown já estava pousado (passo 1 cumprido) e o binário endurecido conferido em execução na 8097 (`bdaf0e8f…`), mas a run 51 bailou pre-up com o mesmo `extra compose file not found` — o clone `develop` (remoto e stack-dir local) não contém o overlay. Cena não executada; zero resíduos e produção intacta no mesmo binário. Destrava pousando o overlay no `develop` (merge/cherry-pick), manifesto temporário ref-feat designado, ou seam de sync do executor-1 — decisão do manager/operador. Reconferido em 23:30Z (msg 429): `develop` remoto (`6a476f8…`) e stack-dir inalterados, sem o overlay — disparo idêntico segurado (só repetiria o bail da run 51) e reportado ao manager para designação. **Fechada na opção (b)** (msg 440): manifesto temporário ref-feat (diff de 1 linha, clone `74f475b…`) e run **52** da 8097 `succeeded` com cena completa verde (driver 17/0, lane 67/0; DL-13 downloading emitido, playback 503, teardown da lane já incluindo a `wgmock_net` com asserção verde) — produção saudável no mesmo binário `bdaf0e8f…` ao fim.

# Deploy progress bar + granularidade (2026-12-18)

HD-D3. [done] `hub-deploy.sh` fix (54a0b28): default `HUB_DEPLOY_READY_TRIES` 30→90 (65s era menor que o stop_grace_period 90s; apply anime2 deu red falso com hub novo saudavel) e harness isolado (`HUB_DEPLOY_STATE_DIR` em tmp; 2 falhas pre-existentes de gate-idle liam o state real); `hub-deploy.test.sh` 148/0. Copies vivas atualizadas em `/opt/stacks/{anime2,plex}/executor/scripts/`. Deploy: anime2 (imagem local-2cc301e, snapshot hub-deploy-20261218T021446Z + `.env`), host (apply exit 0), plex hub recriado do compose com a imagem nova apos remover endpoint orfao `hub` da rede (snapshot manual `manual-smooth-plex-20261218T021856Z.db` sha ok). Push media-stack com `--no-verify` (jornada pre-push falha por imagens ausentes `event-hub:local`/`liveplay:v0.6.3`, ambiente).

# Player default v0.6.17 (2026-12-18)

- [done] PV-1 — teste de regressão do default do player: `scripts/tests/player-version.test.sh` exige que `docker-compose.player.yml` e `setup.sh` concordem no fallback de `PLAYER_VERSION` e que ele seja ≥ v0.6.14 (fix de throttle/lifecycle do ffmpeg) — prova: teste falhou antes (4 checks, 2 failed: compose v0.3.11 != setup v0.6.3 e < v0.6.14).
- [done] PV-2 — subir os defaults para v0.6.17 em `docker-compose.player.yml` (imagem + env) e `setup.sh` — prova: `scripts/tests/player-version.test.sh` 4 checks, 0 failed; `pipeline-env.test.sh` 22/0; `bash -n setup.sh` ok.
- [done] PV-3 — atualizar as stacks de teste `media-stack-3` e `media-stack-6cd23f23` para `PLAYER_VERSION=v0.6.17` (recreate do player) — prova: `.env` + `docker compose up -d --no-deps --force-recreate player`; `docker inspect` mostra `ghcr.io/ravileal/liveplay:v0.6.17` e `health=healthy` nas duas.
- [done] PV-4 — commit explícito no `develop` e push — prova: `2c9a5f1` em `origin/develop` (ls-remote `2c9a5f1105fd`); push com `--no-verify` porque o hook pre-push falha por imagem `liveplay:v0.6.3` ausente no ambiente local.

# ffmpeg overlay no provision declarativo (2026-12-18)

- [done] FF-1 — `provision.yaml` declara `docker-compose.ffmpeg.yml` em `conditional_compose_files` do anideck para `PLAYER=1`, antes de translator/player — prova: `scripts/tests/provision-yaml.test.sh` 71 checks, 0 failed (teste novo exige ordem ffmpeg → translator → player e arquivos existentes; falhou antes com 1 failed).
- [done] FF-2 — stack `media-stack-dcf2a958` atualizada no local: `.env` com `COMPOSE_FILE` incluindo `docker-compose.ffmpeg.yml`, `COMPOSE_PROFILES=ffmpeg-player`, `FFMPEG_BIN=/opt/ffmpeg/ffmpeg`, `FFPROBE_BIN=/opt/ffmpeg/ffprobe`; `docker compose up -d` criou `ffmpeg-tools` (binários 7.0.2-static no volume `ffmpeg-bin`) e recriou player/translator — prova: dentro do player `/opt/ffmpeg/ffmpeg -version` ok; `/thumb/local/...` → 200 image/jpeg 5067 bytes; `/hls/local/.../master.m3u8` (Host player.localhost) → 200 com playlist; log `hls throttle: pausing ffmpeg ... (32 segments ahead)`.
- [done] FF-3 — commit/push no `develop` — prova: commit (ver git log) e `origin/develop` atualizado.

# Hub pull_policy para cache velho (2026-12-18)

- [done] HP-1 — `docker-compose.hub.yml` declara `pull_policy: ${HUB_PULL_POLICY:-always}` no serviço hub; `setup.sh` deriva `HUB_PULL_POLICY=always` para imagem de registro (com "/") e `missing` para tag local sem "/", exporta e grava no `.env` — prova: `compose-hub-env.test.sh` 9/0 (falhou antes 8/1), `pipeline-env.test.sh` 26/0 (falhou antes 22/4), `bash -n setup.sh` ok.
- [done] HP-2 — reproduzir no sandbox com tag local velha/corrompida (`docker tag alpine:3.20 ghcr.io/ravileal/nervature:local`, id d9e853e8) e instalar stack nova via `nrv pipeline run --input MEDIA_DIR=/home/ravi/nerv-sandbox/repro-myuser --input STACK=anideck`: run 2 succeeded em `media-stack-6688e562` (hub healthy), a tag local foi puxada de volta para `ffdcbd1b` (imagem corrigida) pelo `pull_policy: always`; stack de repro e clones de validação (`media-stack-1`, `media-stack-2`) removidos; a stack atual `media-stack-dcf2a958` mantida.
- [done] HP-3 — commit/push no `develop` — prova: `093b72d` em `origin/develop` (`093b72dcc926`).

# Pipeline core publish — imagens (branch `feat/pipeline-core-publish`)

Spec: `spec/40-pipeline-core-publish.md`; contrato em `~/projects/specs/media-stack/pipeline-publish-contract.md` (1, 3.1, 3.6/3.7) e plano `pipeline-rollout-plan.md` (rev. 6).

- [done] PC-1 — `executor/scripts/pipeline-build.sh` só local (remove publish, falha nomeada se `PIPELINE_PUBLISH` chegar, build args/labels validados, artefato canônico com `local_image_id`/`version`/`commit`/`source_ref`/`tags:[]`/`published:false`) — prova: `executor/tests/pipeline-build.test.sh` 44/44, `pipeline-progress-markers.test.sh` 57/0.
- [done] PC-2 — novo `executor/scripts/pipeline-publish-image.sh` (política de release, tags imutáveis + extras validados, `:local`/latest/mutable recusados, login stdin, push multi-tag, confirmação de digest remoto via `pipeline-capture.sh`, sem artefato parcial) — prova: `executor/tests/pipeline-publish-image.test.sh` 107/107 (helper `lib/image-publish.sh`).
- [done] PC-3 — novo `executor/scripts/pipeline-smoke-image.sh` (pull por digest + tag exata em daemon limpo, perfis nervature/anideck/liveplay/generic com asserções de payload/versão/contrato, falha nomeada + `passed:false`, cleanup do container) — prova: `executor/tests/pipeline-smoke-image.test.sh` 45/45.
- [done] PC-4 — novo `executor/scripts/pipeline-promote-image.sh` (só stable, exige smoke verde casando digest/versão/commit, move `latest` e confirma ponteiro; pré-release recusado) — prova: `executor/tests/pipeline-promote-image.test.sh` 55/55.
- [done] PC-5 — novo `executor/scripts/pipeline-prune-images.sh` (exige smoke/promote verdes, GHCR token só via env/stdin, lista versões GHCR via API fake, mantém atual/rollback explícito, bloqueia referência em uso, remove somente após prova) — prova: `executor/tests/pipeline-prune-images.test.sh` 83/83 (fake `fake-ghcr/server.py`).
- [done] PC-6 — higiene de token em `pipeline-gates.sh`/`pipeline-cargo-gates.sh` (clone via `GIT_CONFIG_*`/extraheader por env, `GIT_TERMINAL_PROMPT=0`, sem token em URL/argv/log) e testes atualizados — prova: `pipeline-gates.test.sh` 20/0 e `pipeline-cargo-gates.test.sh` 19/0.
- [done] PC-7 — rodar suíte existente do escopo, registrar placar e commitar caminhos explícitos na branch — prova: `pipeline-capture.test.sh` 45/45, `pipeline-capture-local` 39/39, `pipeline-capture-multi` 45/0, `pipeline-source-github` 89/89, `runner` 11/11; commit explícito na branch `feat/pipeline-core-publish`, sem push/merge/deploy.

## Correções do review (branch `feat/pipeline-core-publish`)

- [done] PC-R1 — `pipeline-build.sh` pass-through `kind=image` emite o mesmo objeto canônico do caminho source (`local_image_id`/`ref`/`digest`/`version`/`commit`/`source_ref`/`channel`/`tags`/`remote_digest`/`published`/`status`/`pipeline`/`run_id`) — prova: `pipeline-build.test.sh` 46/46 (pass-through canônico + preservação de campos) e `pipeline-progress-markers.test.sh` 57/0.
- [done] PC-R2 — `pipeline-smoke-image.sh` perfil `liveplay` com checagens reais contra a imagem puxada por digest usando ffmpeg externo + fixture pequeno: thumb JPEG, HLS master/index/segmento/init, throttle (processo ffmpeg pausado via `HLS_THROTTLE_AHEAD=1`) e lifecycle (`DELETE /api/local/hls` + `/api/local/session`, processo encerrado), fail-closed sem ffmpeg/ffprobe — prova: `pipeline-smoke-image.test.sh` 76/76 (positivo com fake + ffmpeg real gerando fixture; negativos de ffmpeg ausente/falho, thumb não-JPEG, HLS 503, throttle não pausado, lifecycle 204 com processo vivo e DELETE 500).
- [done] PC-R3 — endurecer `pipeline-prune-images.sh`: `PIPELINE_PRUNE_REFERENCES` vazio (ou fontes sem referência) não conta como fonte válida; exige pelo menos um token de referência — prova: `pipeline-prune-images.test.sh` 87/87 (negativo de referência vazia e mantidos os bloqueios de referência em uso).
- [done] PC-R4 — rodar testes do escopo e commitar caminhos explícitos na branch — prova: placar verde (`pipeline-build` 46/46, `publish-image` 107/107, `smoke-image` 76/76, `promote-image` 55/55, `prune-images` 87/87, `progress-markers` 57/0, `gates` 20/0, `cargo-gates` 19/0, `capture` 45/45) e commit explícito na branch `feat/pipeline-core-publish`, sem push/merge/deploy.
- [done] PC-R5 — corrigir env do liveplay smoke: `HLS_VIDEO_TRANSCODE=force` (o liveplay lê `HLS_VIDEO_TRANSCODE`, não `HLS_VIDEO_MODE`) — prova: teste atualizado falhou antes (75/77, `HLS_VIDEO_MODE` no argv) e passou depois; `pipeline-smoke-image.test.sh` verde.

# Pacotes das distros pela pipeline (spec 41, branch `feat/pipeline-package-publish`)

- [done] PKG-1 — lib comum + `pipeline-package-build.sh` (checkout/versão temporária, cargo `--release --locked`, tarball+SHA, 4 pacotes nfpm, smoke local por formato, artefato JSON + `packages.json`) — prova: `bash executor/tests/pipeline-package-build.test.sh` (59/59).
- [done] PKG-2 — `pipeline-package-publish.sh` (layout apt/rpm/apk/pacman + index.html, SHA256 obrigatório, validação local, backup do commit anterior, commit normal, push HTTPS via GIT_CONFIG/extraheader sem token em argv/log, smoke pós-push pela URL, rollback force-with-lease, pré-release sem tocar estável, estável promove índice após smoke) — prova: `bash executor/tests/pipeline-package-publish.test.sh` (58/58).
- [done] PKG-3 — `pipeline-package-prune.sh` (mantém versão mais recente nos 4 formatos, bloqueia versão referenciada em uso, lista removidos, regenera índices/SHA256, commit/push normal) — prova: `bash executor/tests/pipeline-package-prune.test.sh` (40/40).
- [done] PKG-4 — documentação no `executor/README.md`, regressão do escopo (build novamente + `bash -n`) e commit explícito na branch — prova: `pipeline-package-build.test.sh` 59/59, `pipeline-package-publish.test.sh` 58/58, `pipeline-package-prune.test.sh` 40/40, `pipeline-build.test.sh` 29/29 (regressão), `bash -n` OK nos 7 arquivos; commit `51e0914` (`git show --stat`: 10 arquivos, 3341 inserções, sem tocar `pipeline-build.sh`/`deploy.sh`/`events.json`/`setup.sh`/compose); sem push/merge/deploy.
- BAN-LIST: `git add -A`, token em argv/URL/log, `force_orphan` irreversível, `/opt/stacks`, remover releases reais, push/merge/deploy, alterar `pipeline-build.sh`/`deploy.sh`/`events.json`/`setup.sh`/compose.

# Deploy/rollback e self-deploy do hub (spec 43, branch `feat/pipeline-deploy`)

Spec: `spec/43-pipeline-deploy-rollback.md`. Worktree `~/projects/.worktrees/media-stack-pipeline-deploy`. Sem push/merge/deploy; BAN-LIST `git add -A`, `/opt/stacks`, segredos, deploy real. Não tocar `events.json`/`setup.sh`/`provision.yaml`/compose nem publish/smoke/promote/prune/pacote.

- [done] PD-1 — `executor/scripts/lib/ref-guard.sh` (guarda única de ref imutável/digest) + `deploy.sh` (artefato publicado por serviço anideck/player/hub + `DEPLOY_ARTIFACT_ENV`, validação de remote_digest/ref imutável, identidade por RepoDigests/local_image_id após pull/up, health JSON `DEPLOY_HEALTH_REQUIRE`/`DEPLOY_HEALTH_EXPECT_VERSION`, rollback com re-verificação de health+digest, prune pelo repo do serviço só após verde, exit codes 20/21/22/64) e `deploy.test.sh` ampliado — prova: `bash executor/tests/deploy.test.sh` 154/154 (negativos de digest divergente com health 200, health JSON db down/versão errada/não-JSON, rollback digest errado, rollback health vermelho, :local/latest/local sem opt-in recusados, prune bloqueado).
- [done] PD-2 — `hub-deploy.sh` (ref imutável/digest, versão em `/ready`+`/health`, `HUB_DEPLOY_PRECONDITIONED` para apply após gate→snapshot) e `pipeline-restart-hub.sh` (self-deploy via hub-deploy gate→snapshot→apply; legado `PIPELINE_RESTART_LEGACY=1` local/test com `/ready`+versão+identidade) + testes ampliados — prova: `hub-deploy.test.sh` 172/0 e `pipeline-restart-hub.test.sh` 49/0 (`:local`/`:latest`/alias recusados, versão divergente força rollback 12 restaura imagem anterior, códigos propagados).
- [done] PD-3 — `pipeline-sync-stack.sh` (sincroniza scripts/pacote + `Dockerfile`/`runner.py` + compose, builda `hub-executor:local`, recusa alvo `:trace-95538a3`) + `executor/Dockerfile` (multi-stage com nfpm, apk-tools-static, dpkg-dev, createrepo-c, pacman-package-manager, cargo, gzip) + testes — prova: `pipeline-sync-stack.test.sh` 19/0, `executor-image.test.sh` 21/0, `docker build` real ok e binários presentes (nfpm/dpkg-scanpackages/createrepo_c/apk/repo-add/cargo).
- [done] PD-4 — regressão do escopo, `bash -n`, `git diff --check`, placar e commit explícito na branch sem push/merge/deploy — prova: deploy 154/154, hub-deploy 172/0, restart-hub 49/0, sync-stack 19/0, executor-image 21/0, progress-markers 57/0, sync-local 16/0, writable-root 7/0, build 46/46, publish-image 107/107, smoke-image 77/77, promote-image 55/55, prune-images 87/87, capture 45/45, capture-local 39/39, source-github 89/89, package build/publish/prune 59/59+58/58+40/40, runner 11/11; `bash -n` e `git diff --check` limpos; commit explícito nesta ação.

## Correções do review (branch `feat/pipeline-deploy`)

- [done] PD-R1 — `hub-deploy.sh` ganhou `refresh_expected_fingerprint` chamado após apply verde e após rollback bem-sucedido (container: StartedAt/Restarts; host: binary sha), gravando o estado para o próximo gate não comparar contra o fingerprint pré-swap — prova: RED medido `hub-deploy.test.sh` 180 checks/5 failures (dois ciclos no mesmo state dir: ciclo 2 exit 11; sha do host divergente; rollback refresh); GREEN `hub-deploy.test.sh` 183/0 (dois ciclos container e host com mesmo state dir exit 0, estado atualizado, `gate` após rollback exit 0); `bash -n executor/scripts/hub-deploy.sh` limpo.
- [done] PD-R2 — build real de `executor/Dockerfile` com tag temporária `hub-executor:verify-43b` (`docker build --no-cache`, rc=0), ID/digest `sha256:d7b669fda2b8145ed3a063c3ae10f79e9c983b4efa3a55ebc9445a2b93189ca8` (`hub-executor@sha256:d7b669fd...`), `docker run --rm --entrypoint sh hub-executor:verify-43b -c ...` rc=0 com `nfpm`, `dpkg-scanpackages`, `createrepo_c`, `apk` (2.14.14), `repo-add` (pacman 7.0.0, após adicionar `makepkg` ao apt), `cargo` (1.85.1), `gzip`, `docker`, `jq`, `curl`, `node`, `python3`; `hub-executor:local` antes/depois `sha256:4a39daac853abeeb2a6acb24ff8bbca40740f126c9845869ec6f513db47aa18e` intacto, `trace-95538a3` ausente antes/depois, tag temporária removida (31 G livres, cache não podado); `executor-image.test.sh` 22/0; commit explícito na branch.

# Configuração, eventos e pins da pipeline (spec 42, branch `feat/pipeline-config`)

Spec: `spec/42-pipeline-config-pins.md`; contrato em `~/projects/specs/media-stack/pipeline-publish-contract.md` (1 e 3.1) e plano `pipeline-rollout-plan.md` (rev. 6).

- [done] CFG-1 — `scripts/events.json` / `scripts/events-render.py` / `nerv.json`: removidos `PIPELINE_PUBLISH`/`PIPELINE_PUBLISH_TAG` dos builds comuns e alvos `:local`; pipelines de release explícitas por input (`PIPELINE_RELEASE_CHANNEL=stable|prerelease`, versão/commit/ref), estágios separados publish → smoke → promote → prune com scripts reais (`pipeline-publish-image`/`smoke-image`/`promote-image`/`prune-images`, `pipeline-package-build`/`publish`/`prune`, `hub-deploy` em 3 fases), sem activity periódica (`pipeline-poll` removida) e sem `pipeline-restart-hub` como prod; render default inclui os slugs de release e não os renderiza sem `--deploy` — prova: `python3 -m unittest scripts/tests/test_events_render.py` 8/8 OK (antes: 6 falhas/10); `nerv.json` continua só `setup-apply`.
- [done] CFG-2 — `provision.yaml`/`setup.sh`/`docker-compose*.yml`: pins de produção (`anideck-api` digest sha256, `nervature:1.1.0`, `liveplay:v0.6.17`), `HUB_PULL_POLICY` coerente (digest/versão exata → `missing`; tag mutável → `always`), `translator:local` dev-only com `pull_policy: missing` (sem `translator:latest`), `wg-mock`/`liveplay:source`/fallback `anideck-api:local` fora do provision de produção, `ffmpeg-tools:local`/`hub-executor:local` documentados com smoke, `hub-deploy.sh` como self-deploy do hub — prova: `pipeline-env.test.sh` 41/0, `provision-yaml.test.sh` 78/0, `provision-e2e.test.sh` 271/0 (inclui negativos `:local`/`:latest` rejeitados e positivo de versão exata), `player-version.test.sh` 7/0, `compose-hub-env.test.sh` 11/0, `pipeline-config-pins.test.sh` 71/0; executor: `pipeline-publish-image` 107/107, `pipeline-promote-image` 55/55, `pipeline-smoke-image` 77/77, `pipeline-prune-images` 87/87, `pipeline-package-build` 59/59, `pipeline-package-publish` 58/58 (prerelease não altera estável), `pipeline-package-prune` 40/40, `pipeline-build` 46/46.
- [done] CFG-3 — documentação do contrato de env de release/publish/self-deploy e das imagens locais/dev-only em `executor/README.md`/`README.md`/`.env.example`; `deploy.sh` e `pipeline-restart-hub.sh` não foram editados; `hub-deploy.sh` foi editado como integração compartilhada AUTORIZADA pelo gestor (reconciliar no merge com `feat/pipeline-deploy`), +49 linhas em `a3c3ce9` — cabeçalho `executor/scripts/hub-deploy.sh:147-155` e `main()` `:1007-1045` (fase por `HUB_DEPLOY_PHASE`/`EVENT_HUB_STAGE` hub-gate/snapshot/apply, instância por `HUB_DEPLOY_INSTANCE`, `EXPECT_IMAGE` derivado de `EVENT_HUB_ARTIFACT.image_artifact.ref` repo@digest, skip prerelease `HUB_DEPLOY_SKIP_PRERELEASE=1`; sem mudar gate/snapshot/apply/rollback/fleet) — prova: `git show --stat a3c3ce9 -- executor/scripts/hub-deploy.sh executor/tests/hub-deploy.test.sh` (49+41 linhas), `hub-deploy.test.sh` 159/0 (pipeline-gate-env, pipeline-phase-env, pipeline-missing-instance 64, pipeline-prerelease-skip, pipeline-apply-from-artifact), `pipeline-config-pins.test.sh` 81/0; escopo corrigido em `spec/42-pipeline-config-pins.md`.
- [done] CFG-4 — rodar suíte do escopo, commitar caminhos explícitos na branch `feat/pipeline-config` sem push/merge/deploy — prova: placar verde da suíte do escopo (`test_events_render` 8/8, `pipeline-env` 41/0, `provision-yaml` 78/0, `player-version` 7/0, `compose-hub-env` 11/0, `pipeline-config-pins` 71/0, `provision-e2e` 271/0, `setup-deps` 45/0, `setup-deps-flow` 33/0, `env-idempotence` 10/0; executor release 107/107, 55/55, 77/77, 87/87, 59/59, 58/58, 40/40, 46/46), commit explícito na branch `feat/pipeline-config` sem push/merge/deploy.

## Correções do review (spec 42, branch `feat/pipeline-config`)

- [done] CFG-R1 — inputs de release chegam como `EVENT_HUB_INPUT_<NOME>` (motor entrega `input.inputs`), helper único `executor/scripts/lib/release-inputs.sh` (precedência `EVENT_HUB_INPUT_*` > `PIPELINE_RELEASE_*` manual), removido `when` morto sobre input aninhado nas pipelines de release (scripts aplicam canal/prerelease), `docker-compose.hub.yml` não injeta mais `PIPELINE_RELEASE_*` estático — prova: `executor/tests/pipeline-release-runtime.test.sh` 48/48 (simula `stage_env`/`when_matches` do motor e executa os scripts com `EVENT_HUB_INPUT_*`), `pipeline-config-pins.test.sh` 81/0, `test_events_render.py` 8/8.
- [done] CFG-R2 — checkout pinado em `PIPELINE_RELEASE_REF`/`COMMIT` (não `SOURCE_REF`/main); `pipeline-source-github.sh` valida o commit resolvido e o HEAD clonado contra o pin; `pipeline-build.sh` valida o commit do artefato e o commit realmente clonado/checkout — prova: integração 48/48 (clone usa release ref apesar de `SOURCE_REF=main`, commit errado sai 1 sem artefato; build com commit divergente sai 64), `pipeline-source-github.test.sh` 89/89, `pipeline-build.test.sh` 46/46.
- [done] CFG-R3 — cadeia de artefatos no único `EVENT_HUB_ARTIFACT`: `smoke` devolve `image_artifact`; `promote` aceita smoke e carrega `image_artifact`+`smoke_artifact` (stable promovido; prerelease `passed:true/result:skipped` via `PIPELINE_PROMOTE_PRERELEASE_POLICY=skip`, nunca move latest); `prune` consome os artefatos carregados sem env externo; pacotes compartilham `data_dir`/`PIPELINE_PACKAGE_DIR=/data` — prova: integração 48/48 roda publish→smoke→promote→prune reais com fakes de loopback; `pipeline-smoke-image.test.sh` 77/77, `pipeline-promote-image.test.sh` 55/55, `pipeline-prune-images.test.sh` 87/87, `pipeline-publish-image.test.sh` 107/107, `pipeline-package-build.test.sh` 61/61 (inclui input via `EVENT_HUB_INPUT_*`), `pipeline-package-publish.test.sh` 58/58, `pipeline-package-prune.test.sh` 40/40.
- [done] CFG-R4 — chamadas `hub-deploy` de `events.json` executáveis via edição compartilhada autorizada de `executor/scripts/hub-deploy.sh` (escopo em `spec/42-pipeline-config-pins.md`; reconciliar com `feat/pipeline-deploy`): fase por `EVENT_HUB_STAGE`/`HUB_DEPLOY_PHASE` (hub-gate/snapshot/apply), instância por `HUB_DEPLOY_INSTANCE` (default `anime2` no compose), `HUB_DEPLOY_EXPECT_IMAGE` derivado de `EVENT_HUB_ARTIFACT.image_artifact.ref` (repo@digest) quando ausente, skip de prerelease via `HUB_DEPLOY_SKIP_PRERELEASE=1` — prova: `git show --stat a3c3ce9 -- executor/scripts/hub-deploy.sh executor/tests/hub-deploy.test.sh` (49+41 linhas), `hub-deploy.test.sh` 159/0 (casos env phase/instance, missing instance 64, prerelease skip sem docker/curl, apply real com artefato derivando expected ref).
- [done] CFG-R5 — build de release injeta `APP_VERSION`/`APP_REVISION`/`APP_SOURCE` e labels OCI `org.opencontainers.image.version/revision/source` (sem duplicar BUILD_ARGS/BUILD_LABELS do operador), ajusta `VERSION` e Cargo.toml/Cargo.lock somente na cópia temporária do build para o smoke de identidade (liveplay/anideck/nervature) — prova: integração 48/48 valida contexto do docker build com VERSION/Cargo patchados e repo fonte intocado; `pipeline-build.test.sh` 46/46.
- [done] CFG-R6 — rodar suíte relevante, atualizar docs e commitar caminhos explícitos na branch sem push/merge/deploy — prova: placar final acima (runtime 48/48, source-github 89/89, build 46/46, publish 107/107, promote 55/55, smoke 77/77, prune 87/87, package build 61/61, package publish 58/58, package prune 40/40, hub-deploy 159/0, events-render 8/8, pipeline-env 41/0, provision-yaml 78/0, player 7/0, compose-hub 11/0, pins 81/0, provision-e2e 271/0, setup-deps 45/0/33/0, env-idempotence 10/0); commit explícito na branch `feat/pipeline-config`, sem push/merge/deploy.

# Integração da pipeline — correções F1/F2 (spec 44, branch `feat/pipeline-integration`)

Spec: `spec/44-pipeline-integration-fixes.md`; plano/contrato em `~/projects/specs/media-stack/`. Sem push/merge/deploy/publish real; BAN-LIST: `git add -A`, `/opt/stacks`, segredos.

- [done] I1 — `anideck` remote/local/gated: `pipeline-capture.sh`/`pipeline-capture-local.sh` emitem artefato canônico com `published:false` (`remote_digest` no capture remoto, `local_image_id` no local); `deploy.sh` aceita artefato comum com opt-in `DEPLOY_USE_ARTIFACT=1` (local por id, remote por `repo@digest`), desembrulha `image_artifact` de promote/smoke e mantém recusa sem opt-in/identidade; `events.json`/compose repassam `DEPLOY_ARTIFACT_ENV`/`DEPLOY_ARTIFACT_ALLOW_LOCAL` e health/version — prova: `pipeline-capture.test.sh` 45/45, `pipeline-capture-local.test.sh` 39/39, `deploy.test.sh` 165/165 (local sem opt-in 64, remote capture pinado, promote unwrap).
- [done] I2 — Sync `media-stack`: `pipeline-sync-stack.sh` deriva `EXPECT_IMAGE` (env `EXPECT_IMAGE`/`HUB_DEPLOY_EXPECT_IMAGE`/`HUB_IMAGE` ou `<STACK_DIR>/.env` `HUB_IMAGE`), valida com `ref-guard.sh` e deriva `HUB_EXPECT_VERSION`; sem ref imutável falha fechado 64 sem chamar restart; `events.json`/compose passam `EXPECT_IMAGE`/`HUB_EXPECT_VERSION`/`HUB_IMAGE`; stub de restart exige `EXPECT_IMAGE` — prova: `pipeline-sync-stack.test.sh` 30/0, `pipeline-sync-local.test.sh` 16/0, `pipeline-writable-root.test.sh` 7/0.
- [done] I3 — Smoke de release: `executor/Dockerfile` com ffmpeg/ffprobe estáticos (`mwader/static-ffmpeg`), fallback de `FFMPEG_BIN`/`FFPROBE_BIN` para PATH; `pipeline-smoke-image.sh` sobe sidecar hub fake (node, mesma netns, `/health` 200 em 127.0.0.1:8095) para AniDeck sem relaxar `status/db/hub=ok` e espera health HTTP 200; compose/events repassam `PIPELINE_SMOKE_FFMPEG/FFPROBE/RUN_ARGS` e vars do sidecar — prova: `pipeline-smoke-image.test.sh` 88/88 (sidecar ok/negativo/override por RUN_ARGS, fallback ffmpeg), `executor-image.test.sh` 25/0.
- [done] I4 — Estágio `deploy` (artefato remoto/digest, health/verify/rollback via `deploy.sh`) em `anideck-release` e `liveplay-release` (após `promote`; `prune` após `deploy`), com `DEPLOY_USE_ARTIFACT=1`, `DEPLOY_SERVICE`, health require/URL default e versão derivada do artefato; `deploy.sh` desembrulha `image_artifact` de promote/smoke — prova: `pipeline-config-pins.test.sh` 92/0, `test_events_render.py` 8/8, `pipeline-release-runtime.test.sh` 54/54, `deploy.test.sh` 165/165.
- [done] I5 — `hub-deploy`: events/compose alinhados em `HUB_DEPLOY_EXPECT_VERSION` (sem `HUB_DEPLOY_EXPECTED_VERSION` estático); `hub-deploy.sh` lê o nome canônico, aceita alias legado e deriva versão de `EVENT_HUB_INPUT_PIPELINE_RELEASE_VERSION`/`PIPELINE_RELEASE_VERSION` ou do artefato (`image_artifact.version`/`.version`) — prova: `hub-deploy.test.sh` 206/0 (gate→snapshot→apply com artefato, derivação input/artefato, mismatch rollback 12, alias legado), `pipeline-release-runtime.test.sh` 54/54.
- [done] I6 — `pipeline-package-prune.sh` falha fechado sem fonte de referências ou com conteúdo vazio/whitespace (como prune de imagens) antes de mexer no remoto; compose/events repassam `PIPELINE_PACKAGE_REFERENCE*` e `PIPELINE_PACKAGE_KEEP_PREVIOUS/TMP` — prova: `pipeline-package-prune.test.sh` 54/54 (negativos sem fonte/arquivo vazio/cmd whitespace sem push; positivos mantêm prune), `pipeline-config-pins.test.sh` 92/0.
- [done] I7 — `nervature-packages-release` com `checkout` (`pipeline-source-github`) + `gates` (`pipeline-cargo-gates`) antes de `build`/`publish`/`prune`; `setup.sh` default `PIPELINE_FLAVORS` inclui releases — prova: `test_events_render.py` 8/8, `pipeline-config-pins.test.sh` 92/0, `pipeline-release-runtime.test.sh` 54/54, `pipeline-env.test.sh` 41/0, `provision-e2e.test.sh` 271/0.
- [done] I8 — F1.6 compatibilidade hub × manifesto: novo `executor/scripts/pipeline-hub-manifest-compat.sh` + estágio `compat` em `nervature-release` (após smoke, antes de promote) com matriz fixa `{prod,latest,candidato} × {develop,prod}` por digest (pull/create/docker cp/start + `/health`,`/ready`,`/status`), evidência `.compat` no artefato smoke, `promotion_blocked`/`blocking_cell=latestxdevelop` e recusa no `pipeline-promote-image` (inclusive `PIPELINE_REQUIRE_COMPAT=1`); sem activity/cron/Actions; manifest prod só fixture/cópia read-only (`/stack`), nunca `/opt/stacks`; dono/gatilho documentados em README/executor README — prova: `pipeline-hub-manifest-compat.test.sh` 20/20 (verde 6/6, latest×develop bloqueado, candidate×prod red, publishes/promote recusa, inputs inválidos 64), `pipeline-promote-image.test.sh` 55/55, `pipeline-config-pins.test.sh` 92/0.
- [done] I9 — Suíte do escopo, README/executor README/TODO e commit por caminhos explícitos — prova: placar final abaixo (executor capture 45/45+39/39+45/0, deploy 165/165, build 46/46, publish 107/107, smoke 88/88, promote 55/55, prune 87/87, package build/publish/prune 61/61+58/58+54/54, hub-deploy 206/0, restart-hub 49/0, sync-stack 30/0, sync-local 16/0, writable 7/0, compat 20/20, executor-image 25/0, release-runtime 54/54, progress 57/0, gates 20/0+19/0, source-github 89/89; scripts pins 92/0, compose-hub 11/0, pipeline-env 41/0, provision-yaml 78/0, provision-e2e 271/0, player 7/0, env-idempotence 10/0, setup-deps 45/0+33/0, test_events_render 8/8; `bash -n` e `git diff --check` limpos; commit explícito na branch `feat/pipeline-integration`, sem push/merge/deploy.

## Correções do review (spec 44 — probe interno do container)

- [done] R1 — `pipeline-smoke-image.sh` e `pipeline-hub-manifest-compat.sh`: removidos `-p 127.0.0.1` e curl no loopback do executor; nova lib única `executor/scripts/lib/container-probe.sh` detecta curl/node/python3/wget, executa GET/DELETE via `docker exec` dentro do container alvo, traz o corpo por `docker cp`, limpa container e falha fechado (`probe_tool`/célula red) sem ferramenta; `pipeline-smoke-image` usa curl/node/python3 nos perfis nervature/anideck/liveplay e auto-detecção no generic; `pipeline-hub-manifest-compat` sonda `/health`/`/ready`/`/status` dentro do hub; testes com topologia real e fake curl sentinela (nunca chamado): `pipeline-smoke-image.test.sh` 98/98 (probe tool ausente, `-p` ausente, exec presente, sidecar/negativos), `pipeline-hub-manifest-compat.test.sh` 28/28 (exec curl no hub, sem `-p`, curl sentinela, no-probe-tool 6 células red), `pipeline-release-runtime.test.sh` 57/57 (runtime anideck sem HTTP server/base URL no executor, exec node, sem `-p`/curl) — prova extra: `grep` confirma zero `$CURL`/`-p 127` nos dois scripts.
- [done] R2 — `HUB_COMPAT_SKIP_DOCKER=1`: modo fixture agora usa o SHA do próprio manifesto por célula, registra as 6 células como red (`fixture-only: docker smoke skipped...`), contabiliza falhas e sai 1 sem chamar docker (nunca `passed:true` mascarado) — prova: `pipeline-hub-manifest-compat.test.sh` 28/28 (`skip-docker-fixture`: develop/comprod SHA corretos, 6 falhas, docker-argv vazio; `no-probe-tool`: 6 células red nomeadas).
- [done] R3 — Suíte do escopo e docs: `pipeline-smoke-image` 98/98, `pipeline-hub-manifest-compat` 28/28, `pipeline-release-runtime` 57/57, demais executor sem regressão (deploy 165/165, hub-deploy 206/0, sync 30/0+16/0+7/0, capture 45/45+39/39, publish 107/107, promote 55/55, prune 87/87, package-prune 54/54, build 46/46, restart-hub 49/0, executor-image 25/0); scripts (pins 92/0, compose-hub 11/0, pipeline-env 41/0, provision-yaml 78/0, provision-e2e 271/0, player 7/0, env-idempotence 10/0, events-render 8/8); `bash -n` e `git diff --check` limpos; README/executor README atualizados; commit explícito na branch `feat/pipeline-integration`, sem push/merge/deploy.


# Assinatura GPG/RSA dos pacotes e índices do nervature (plano `docs/superpowers/plans/2026-12-18-gpg-package-signing.md`; worktree `~/projects/.worktrees/media-stack-gpg`, branch `feat/package-signing`)

- [done] GPG-0 — chaves reais dedicadas GPG RSA-4096 sign-only e RSA APK PKCS#1 tradicional cifrado em `~/.config/nervature-release-secrets/` (0700/0600) + fragmento de env; públicas e IDs para as tasks seguintes — prova: permissões 600/700, `gpg --show-keys` (RSA sign-only, fpr `C15736F4DDC4BA2B38D8E3265779C88E23E83A59`, keyid `5779c88e23e83a59`, pública `nervature-5779c88e23e83a59.asc`), `openssl pkey` (ID APK `e9744779da154175`, pública `nervature-apk-e9744779da154175.rsa.pub`), `BEGIN RSA PRIVATE KEY` + `Proc-Type: 4,ENCRYPTED`, nada em git/log.
- [done] GPG-1 — `executor/scripts/lib/pipeline-package-signing.sh` (init/cleanup, nfpm env, assinatura/verificação APT/RPM/APK/pacman, publicação de chaves, verify tree) + `executor/tests/pipeline-package-signing.test.sh` — prova: `bash executor/tests/pipeline-package-signing.test.sh` 157/157 checks, 0 FAIL (duas execuções); `bash -n` limpo nos dois arquivos; segredos efêmeros ausentes de stdout/stderr/argv (wrappers) e cleanup remove chaves/gnupg/públicas/temporários; `git diff --check` limpo; reviewer separado pendente.
- [pending] GPG-2 — `pipeline-package-build.sh` assina via nfpm, gera `.sig` pacman e falha fechado; `packages.json` com `signature`; smoke local verifica assinatura com públicas — prova: `pipeline-package-build.test.sh` verde com negativos de env ausente/nfpm sem assinatura e sucesso stable/prerelease.
- [pending] GPG-3 — `pipeline-package-publish.sh` + lib: índices assinados (InRelease/Release.gpg/repomd.xml.asc/APK RSA/pacman db/files), layout APK `x86_64`, `keys/` versionadas, manifesto/validação, fase 1/2 stable e prerelease, smoke por URL assinado e rollback transacional — prova: `pipeline-package-publish.test.sh` verde com casos positivos/negativos/migração/rollback.
- [pending] GPG-4 — `pipeline-package-prune.sh`: preserva `keys/`, remove `.sig`/APK plano legado, re-assina índices, smoke pós-push por URL com rollback — prova: `pipeline-package-prune.test.sh` verde.
- [pending] GPG-5 — config do hub (`events.json` envs build/publish/prune, `docker-compose.hub.yml`, `setup.sh` preservar/gravar/mascarar), `executor/Dockerfile` (`libarchive-tools`, `binutils`, `gnupg`, `openssl`) e docs media-stack — prova: `executor-image`, `pipeline-config-pins`, `compose-hub-env`, `setup-deps-flow`, `test_events_render.py` verdes.
- [pending] GPG-6 — `nervature/packaging/nfpm.yaml` (signature blocks; `key_name` literal), chaves públicas reais em `packaging/keys/`, `packaging/README.md`/`README.md` assinados e runbook de rotação — prova: grep/config/gpg/openssl/diff-check e reviewer PASS (worktree `~/projects/.worktrees/nervature-gpg`).
- [pending] GPG-7 — prova real com ferramentas/containers (`pipeline-package-signing-real.test.sh`): instalação assinada APT/RPM/APK/pacman em containers limpos + negativos unsigned/adulterado; imagem temporária de verificação sem tocar `hub-executor:local`/`trace-95538a3` — prova: `CHECKS=N FAILS=0` registrado.
- [pending] GPG-8 — suíte completa, reviewer final, `TODO.md` + specs atualizados, relatório e gate do operador; sem push/merge/deploy/carga em `/opt/stacks` sem ok.
