# Spec — real-up como gate executado da lane E2E de provisionamento

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Base: `6f3177c` (branch `feat/provision-e2e-realup`, worktree `/home/ravi/projects/.worktrees/media-provision-e2e-realup`).

## Por quê

A lane atual prova artefatos e `compose config`, mas o modo que sobe o processo (`E2E_REAL_UP=1`) nunca rodou como gate — foi assim que um hub em restart loop por imagem errada no registro só apareceu num run real no hub. Esta lane deve funcionar como alarme de execução: se qualquer dependência do stack não sobe (imagem errada/ausente, bind irresolúvel, Warp quebrado, healthcheck morto), ela reprova nomeando o serviço — o conserto pode ser no nervature, o alarme toca aqui antes do run gated.

## Contrato

1. **Gate executado:** o modo `provision` do `scripts/ci-local.sh` passa a rodar a lane com `E2E_REAL_UP=1` por padrão para o flavor `anideck` (o caminho que exercita hub+anideck+nginx+vpn+transmission). `plex`/`jellyfin` seguem com real-up opt-in por flavor via env (custo de imagem), documentado — config-only continua cobrindo os três.
2. **Disco com guarda:** antes do `up`, medir espaço livre no filesystem do temp/workdir; abaixo do mínimo nomeado (sugestão inicial: 10 GB, configurável por env), abortar nomeado sem criar container.
3. **Saúde nomeada por serviço:** após o `up -d` do projeto descartável, esperar cada serviço com deadline nomeado por serviço (ex. 180 s) e asserções concretas: hub responde na rota do nginx, anideck responde 200 na raiz via nginx, transmission responde no seu endpoint web/API — cada timeout/falha nomeia o serviço e imprime a cauda do log dele no stderr da lane.
4. **Teardown sempre:** trap de saída derruba o projeto (`down --remove-orphans`) mesmo em falha; ao fim, assertar zero containers do projeto e portas alocadas livres. `E2E_KEEP=1` continua escapando o teardown explicitamente (documentado).
5. **Determinismo:** `E2E_WARP_CONF_FIXTURE` continua sendo o caminho dos casos de contrato; o gate real pode registrar Warp de verdade (rede) ou reusar fixture quando setada — documente qual foi usado na execução medida desta rodada.

## Owner paths

- `scripts/e2e-provision.sh`, `scripts/ci-local.sh`
- `scripts/tests/provision-e2e.test.sh`
- `TODO.md`, `.superpowers/sdd/provision-e2e-realup/report.md`

## Ban-list

- Sem push/merge/publish/deploy; não tocar nervature, `setup.sh`, scripts de executor, `/opt/stacks`, projeto `anime2`, portas de produção ou mídia real.
- Nunca deixar container/porta do projeto descartável para trás, mesmo em falha ou Ctrl-C (trap).
- Não despachar subagents.

## Aceite

- Contrato da lane verde medido incluindo o caso do gate (modo `ci-local provision` roda real-up do anideck por padrão; flavor inválido e disco-insuficiente reprovam nomeados em teste).
- Uma execução REAL do gate (anideck) verde medida nesta rodada: serviços saudáveis nomeados, URLs 200 conferidas, teardown conferido (zero containers, portas livres), consumo de disco registrado — ou, se o ambiente impedir (rede/disco), o bloqueio nomeado com evidência e a lane pronta para rodar, sem alegar cobertura que não teve.
