# Journey Watch — Implementation Plan

> **For agentic workers:** use `superpowers:subagent-driven-development` or `superpowers:executing-plans`. Steps use `- [ ]`.

**Goal:** prove, in one run, that a click on "Assistir" reaches a playing video with a Portuguese subtitle cue — asserting each hop of the event journey and naming the hop that broke.

**Architecture:** a Testcontainers environment (`DockerComposeEnvironment`) boots the stack isolated per run, driving the real compose files so the topology keeps a single owner; a Playwright browser inside the runner clicks the real button, and every assertion is made on what the browser and the network actually observed, not on log lines. Each hop reports `{hop, ok, detail, ms}`; the first failing hop ends the run with a readable diagnosis. `--reuse` is an opt-in fast path for the local loop; isolation stays the default.

**Tech Stack:** Node + `testcontainers` (`DockerComposeEnvironment`), `mcr.microsoft.com/playwright` for the browser, the stack's own compose files and nginx routes.

**Spec:** this file (there is no separate spec doc; the requirements came from the owner in the session of 2026-12-03).

## Global Constraints

- Never touch `/opt/stacks/plex`. The run boots/uses a clone whose `STACK_DIR` is not the prod dir; refuse if it is, unless `JOURNEY_ALLOW_PROD=1`.
- No host dependencies: no node, no ffmpeg, no playwright installed on the host. Everything inside the container.
- The container is ephemeral: `docker compose run --rm`, no service left up, no healthcheck, no restart policy.
- Opt-in by env (`JOURNEY=1`), never part of the default boot.
- Portuguese copy in reports is fine; code, flags, filenames and env names in English.
- Exit code 0 only when every hop passed; non-zero names the hop.

## Hops under assertion

| # | Hop | Observation |
| --- | --- | --- |
| 1 | Abrir a série | `GET /api/v1/series/2` answered, page painted the play button |
| 2 | Clicar Assistir | `GET /api/v1/episodes/:id/playback` answered with `playerUrl` |
| 3 | Player abre | iframe/rota do player carregou e expôs `<video>` |
| 4 | Vídeo toca | `currentTime` avançou > 0.4 s sem `error` no elemento |
| 5 | Legenda existe | trilha de legenda presente no player para o stream |
| 6 | Legenda é PT-BR | o cue renderizado está em português (faixa `por`/título `PT-BR` ou texto traduzido) |
| 7 | Evento publicado | o hub registrou a entrega correlata (`subtitle.status`) **desta execução**: carimbo ≥ o boot do run (`JOURNEY_RUN_STARTED_AT`); evento de run anterior reprova nomeando o carimbo dele |

### Browser and codecs (measured in `playwright:v1.56.0-noble`)

| engine | `MediaSource.isTypeSupported` | hop do vídeo |
| --- | --- | --- |
| chromium | `avc1.42E01E=não`, `mp4a.40.2=não` | para no hop 3 (`readyState 0`: o MSE não recebe o init) |
| firefox | `avc1.42E01E=mse`, `mp4a.40.2=mse` | hop 4 verde, `currentTime` avança ~1.5 s em 1.5 s |

`JOURNEY_BROWSER=auto` (default) mede os dois antes do primeiro hop e usa o que decodifica; o
workflow fixa `firefox`, que é o engine medido no CI.

## File Structure

- `docker-compose.journey.yml` — profile `journey`, service `journey`, mounts e network.
- `scripts/journey-watch.mjs` — driver: hops, asserções, relatório, exit code.
- `scripts/journey-lib/hops.mjs` — definição declarativa dos hops (nome, seletor, asserção).
- `scripts/journey-lib/report.mjs` — formatação da saída e do resumo final.
- `TASK-JOURNEY-WATCH.md` — este plano, versionado junto do código.
- `README.md` — seção curta: como rodar os dois modos.

---

### Task 1: Ambiente isolado por execução

**Files:**
- Create: `scripts/journey-lib/env.mjs`
- Modify: `README.md`

**Interfaces:**
- Produces: `startStack({ fresh = true, reuse = false }) -> { baseUrl, stop() }`. `fresh` sobe o ambiente e derruba no fim; `reuse` reaproveita o que já está de pé e não derruba. `baseUrl` é a origem pública do flavor (`http://anime.localhost` ou a porta exposta pelo ambiente).

- [ ] **Step 1: subir o ambiente e provar a espera**

`DockerComposeEnvironment` com os compose files reais do flavor anime, `.withWaitStrategy('nginx', Wait.forHttp('/health').forStatusCode(200))` e a mesma espera no `hub`. Rode e confirme que `startStack` só resolve depois das duas respostas.

- [ ] **Step 2: provar isolamento**

Rode duas vezes com `fresh` e confirme, no segundo run, que o banco do tracker está vazio antes do clique (nenhum item do run anterior). Esse é o requisito que motivou a escolha.

- [ ] **Step 3: modo rápido**

`reuse` não sobe nada, apenas resolve `baseUrl` e valida que o ambiente responde; documente que o estado entre runs é preservado.

- [ ] **Step 4: commit**

`git commit -m "feat(journey): boot an isolated stack per run"`

---

### Task 2: Smoke da jornada com asserção por salto

**Files:**
- Create: `scripts/journey-watch.mjs`, `scripts/journey-lib/hops.mjs`, `scripts/journey-lib/report.mjs`

**Interfaces:**
- Produces: `runHops(page, hops) -> {passed, failed, results[]}`; relatório imprime `HOP 3/7 player-abre ... ok 412ms` e, na falha, `JOURNEY FAIL hop 3 (player-abre): <detalhe>` seguido das últimas entregas do hub.

- [ ] **Step 1: escrever o hop 1 e fazê-lo falhar**

Abra `JOURNEY_BASE_URL/series/2`, espere o botão de play. Rode com a stack parada e confirme a mensagem de falha nomeando o hop.

- [ ] **Step 2: implementar os hops 1–4**

Coletar a resposta de `/playback` por `page.on('response')`, seguir `playerUrl`, esperar `<video>`, medir `currentTime` em dois instantes.

- [ ] **Step 3: implementar os hops 5–7**

Trilha de legenda presente, cue em PT-BR (faixa `por`/título `PT-BR` ou texto que não seja o inglês do fixture), e entrega correlata no hub.

- [ ] **Step 4: rodar na stack quente**

Run: `docker compose --profile journey run --rm journey`
Expected: `JOURNEY PASS 7/7` com o tempo por hop.

- [ ] **Step 5: quebrar de propósito e conferir o diagnóstico**

Pare o serviço `translator`, rode de novo.
Expected: `JOURNEY FAIL hop 6 (legenda-ptbr)` — e **não** timeout genérico.

- [ ] **Step 6: commit**

`git commit -m "feat(journey): assert every hop from the click to the cue"`

---

### Task 3: Guarda de produção e documentação

**Files:**
- Modify: `scripts/journey-watch.mjs`, `README.md`, `BACKLOG.md`

- [ ] **Step 1: recusar prod por default**

Se `STACK_DIR` resolver para `/opt/stacks/plex` e `JOURNEY_ALLOW_PROD` não for `1`, sair com `JOURNEY FAIL: refusing to drive prod`.

- [ ] **Step 2: documentar os dois usos**

Stack quente (smoke, segundos) e stack fria (clone descartável, minutos), com os comandos exatos.

- [ ] **Step 3: registrar o que fica de fora**

`BACKLOG.md`: aquisição (torrent local semeado) como tier 2 — só depois que o smoke estiver verde em uso real.

---

### Task 3: Recorte de serviços para a jornada

**Files:**
- Modify: `scripts/journey-lib/env.mjs`, `TASK-JOURNEY-WATCH.md`

**Interfaces:**
- Produces: `JOURNEY_SERVICES` — a lista fechada de serviços que a jornada precisa (`anime-tracker`, `hub`, `nginx`, `player`, `transmitter`/`transmission`, `translator`), passada ao `up(...)` do `DockerComposeEnvironment` (a lista vazia sobe o flavor inteiro e é o
  que `JOURNEY_ALL_SERVICES=1` usa).

- [x] **Step 1: medir o custo com e sem o recorte**

Suba uma vez com todos os serviços do flavor e uma vez só com `JOURNEY_SERVICES`; registre tempo de boot e pico de disco. Plex e Jellyfin não participam da jornada.

O flavor (os sete compose files que a jornada encadeia) renderiza **sete** serviços: `nginx`, `hub`,
`anime-tracker`, `player`, `translator`, `transmission` e `plex`. O recorte é esse conjunto menos o
Plex — não há Sonarr nem Seerr no flavor anime (eles vivem no profile `series`). O opt-in que sobe o
conjunto inteiro é `JOURNEY_ALL_SERVICES=1` (nunca o default), e a medição abaixo veio dele.

Medido nesta máquina (12 vCPU, imagens já no cache local, fixture de 29,8 MB, uma execução de cada,
`docker stats --no-stream` amostrado a cada 1,5 s durante o run inteiro e `du -sb` no run dir + nos
volumes do projeto):

| | serviços | boot (nginx+hub) | run total | pico de RAM | disco em runtime |
| --- | --- | --- | --- | --- | --- |
| flavor inteiro (`JOURNEY_ALL_SERVICES=1`) | 7 | 7,8 s | 25,1 s | 984 MiB | 80 MB |
| recorte (`JOURNEY_SERVICES`) | 6 | 7,9 s | 24,4 s | 719 MiB | 76 MB |

O boot não muda porque Plex não está na espera (o `up` só espera `nginx` e `hub`); o custo dele
aparece no pico de RAM (~220 MiB com o `/config` recém-criado), nos ~4 MB de `/config` no disco e,
num runner frio, no pull de uma imagem de 564 MB. As imagens do recorte somam ~6,6 GB em disco
(3,7 GB delas são o Playwright, que roda o navegador nos dois casos); o Plex é +564 MB que a jornada
não usa. O Plex também publica a 32400, que numa máquina com o stack de produção de pé colide — o
recorte elimina essa dependência de host.

- [x] **Step 2: provar que a jornada continua completa**

Rode o journey com o recorte e confirme `JOURNEY PASS` nos 7 hops — se algum hop depender de serviço cortado, ele entra na lista e o motivo é documentado.

Nenhum hop depende de serviço cortado: com o recorte o run fecha `JOURNEY PASS 7/7` (o Plex não
aparece em hop nenhum — o clique vai do nginx ao tracker, o player fala com o transmission e o cue
com o translator, e o evento é do hub). A lista fechada ficou `nginx, hub, anime-tracker, player,
translator, transmission`; `transmission` fica porque o player resolve o torrent por ele.

- [ ] **Step 3: commit**

`git commit -m "feat(journey): boot only the services the journey needs"`

---

### Task 4: Publicar a imagem da api (repo do anime-tracker)

**Files:**
- Create (no repo `anime-tracker`): `.github/workflows/image.yml`
- Modify (no repo `media-stack`): documentação do `ANIME_IMAGE`

**Interfaces:**
- Produces: `ghcr.io/ravileal/anime-tracker-api:latest` e `:<sha>` publicados a cada push na `main`; o `media-stack` consome via repository variable `ANIME_IMAGE`.

- [ ] **Step 1: workflow com permissão de pacote**

`permissions: contents: read, packages: write`; build de `apps/api/Dockerfile`; login em `ghcr.io` com `GITHUB_TOKEN`; tags `latest` + `${{ github.sha }}`; cache de build.

- [ ] **Step 2: provar que o pacote nasce público/legível pelo runner**

Após o primeiro run, conferir que o pacote existe em `ghcr.io/ravileal/anime-tracker-api` e ajustar a visibilidade — se ficar privado, o runner do `media-stack` precisa de `GHCR_TOKEN` como secret.

- [ ] **Step 3: amarrar no CI do stack**

Definir `ANIME_IMAGE` como repository variable no `media-stack`, para o job `e2e-anime` deixar de ficar skipped.

- [ ] **Step 4: commit**

`git commit -m "ci: publish the api image so the stack CI can run the anime lane"`

---

## Review Focus


- Stack fria (build + boot) faz o run demorar minutos; o teste não deve medir isso. Ver Task 3.
- Player servindo HLS com `Range` parcial: o `<video>` pode avançar sem cue se o manifesto ainda não trouxe a faixa. Task 2, hop 5.
- Legendas traduzidas "em tempo real" chegam por `POST /translate` durante a reprodução: o hop 6 tem orçamento de tempo explícito, senão vira flake.
- Firewall/portas: a stack real não expõe 8481; o teste entra por `anime.localhost` via nginx. Task 2, hop 1.
