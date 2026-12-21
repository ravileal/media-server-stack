# Report — provision-e2e (branch `feat/provision-e2e`, base `6a1cfcf`)

Lane de domínio do provision no media-stack: prova, numa cópia temporária e
descartável do repo, que os artefatos pré-up do flavor AniDeck/headless
existem com o tipo certo antes de qualquer `docker compose up`. O motor no
hub nervature segue genérico — nenhum arquivo de nervature foi tocado, nem
`setup.sh` (leitura apenas).

## O que entrou

- `scripts/e2e-provision.sh` (novo) — a lane em shell. Justificativa da
  forma: os renders do setup já são python/sed orquestrados em shell
  (`setup.sh` §5b/§6) e esta lane é pré-up/config-only — não precisa de
  Testcontainers, `npm ci` nem imagem nenhuma para pegar o erro. Do harness
  `.mjs` ela reusa o desenho de isolamento (tempdir próprio, projeto
  `pe2e-<id>`, portas efêmeras sondadas, teardown no trap, recusa de
  produção), sem alterá-lo.
- `scripts/tests/provision-e2e.test.sh` (novo) — contrato leve: recusas de
  produção dinâmicas, RED nomeado, GREEN config-only, modo no `ci-local`.
- `scripts/ci-local.sh` — só o modo novo `provision` (+ repasse de
  `E2E_NO_VPN`/`E2E_REAL_UP`); `journey`/`cases`/`anime`/`all` intactos.
- `TODO.md` (PE2E1 por etapa), este report e a spec do gestor.

## Como a lane funciona

1. **Cópia limpa** do working tree para `$TMP/pe2e-run.XXXXXX/stack` via tar,
   excluindo `.git` e tudo que um clone limpo não tem (`.env`, `events.json`,
   `proxy.json`, `nginx/*.generated|player|lan|headless.conf`,
   `transmission/config`, `vpn`, `hub-data`, `anime-data`, dirs do §7) — os
   asserts "antes" provam que nada foi herdado.
2. **Renders pelos mesmos scripts do setup**, na cópia: `events-render.py`
   (`--stack headless --with translator --with anideck --anime --without
   sonarr`), cópia de `proxy.json` de `scripts/` (incondicional: o hub monta
   o arquivo mesmo com `PROXY=0`, como já registra o `journey-lib/env.mjs`),
   `warp-register.py` idempotente quando há VPN, `settings.json` do template
   com whitelist substituída (§6), e a cadeia do nginx §5b completa —
   `player-render-conf.py` → `lan-domain-render.py` (domínio sintético
   `e2e.local`, sufixo derivado de `NAME_PREFIX` como no setup) →
   `headless-render-conf.py` → sed do netns (`transmission:9091` → `vpn:9091`).
   O conf do flavor nunca é editado (assert por `cmp`).
3. **Asserts nomeados**: arquivos regulares (`events.json`, `proxy.json`,
   `transmission/config/settings.json`, `nginx/nginx.generated.conf`,
   `vpn/warp.conf`), diretórios (`hub-data`, `anime-data`,
   `transmission/config`, `vpn`, `MEDIA_DIR`/`DOWNLOAD_DIR` dentro do temp),
   conteúdo (JSON válido, whitelist sem placeholder, upstream certo por
   modo, exatamente 1 `listen 80 default_server`, nomes `.e2e.local`, rota
   `player.localhost`, forma WireGuard do warp).
4. **`docker compose config -q`** com o fileset do flavor na ordem do setup
   (base → headless → hub → anime → ffmpeg → translator → player →
   nginx-conf → vpn-gluetun → vpn-netns), projeto `pe2e-<id>` e `.env` mínimo
   gerado no temp; depois parse dos binds do `config --format json`:
   todo bind sob o run tem de existir com o tipo certo (arquivo `.json`/
   `.conf`/`.sh` vs diretório).
5. **Teardown no trap** desde o `mktemp`: remove o temp (e, no modo real-up,
   `down -v --remove-orphans` + volumes por label + auditoria), mesmo em
   falha. Consumo medido e impresso (`du -sh` antes da limpeza); piso de
   disco nomeado aborta antes de copiar.
6. **Recusas (exit 2, antes de criar temp)**: checkout/projeto sob
   `/opt/stacks`, qualquer `*anime2*` em `COMPOSE_PROJECT_NAME`, ou
   `MEDIA_DIR`/`DOWNLOAD_DIR`/`ANIME_DATA`/`HUB_DATA` apontando para
   `/opt/stacks/.../anime2`.

Flavor fixado da lane: `STACK=headless ANIME=1 HUB=1 PTBR_SUBS=1 PLAYER=1`
(o deploy completo que o overlay headless promete), VPN gluetun por default.

## Medido (exit codes e contagens reais)

| Prova | Comando | Resultado |
|---|---|---|
| RED do contrato (antes da lane) | `bash scripts/tests/provision-e2e.test.sh` | exit 1 — 38 checks, 31 failed (lane ausente nomeada) |
| RED nomeado `events.json` | `E2E_NO_VPN=1 E2E_PROVISION_SIMULATE_MISSING=events.json bash scripts/e2e-provision.sh` | exit 1 — checks=27 failed=3, nomeando `/stack/events.json` |
| RED nomeado `transmission/config` | idem com `=transmission/config` | exit 1 — checks=27 failed=5, nomeando `transmission/config/settings.json` e o diretório |
| RED nomeado `nginx.generated.conf` | idem com `=nginx/nginx.generated.conf` | exit 1 — checks=27 failed=6, nomeando o path |
| GREEN default (warp+netns) | `bash scripts/e2e-provision.sh` | **exit 0 — checks=31 failed=0 binds=17**; warp registrado, upstream `vpn:9091`, `config -q` exit 0 |
| GREEN via ci-local (uid 1001) | `E2E_NO_VPN=1 bash scripts/ci-local.sh provision` | **exit 0 — checks=27 failed=0 binds=16** |
| Contrato da lane | `bash scripts/tests/provision-e2e.test.sh` | **exit 0 — 38 checks, 0 failed** (recusas exit 2, RED e GREEN internos inclusos) |
| Regressão vizinha | `bash scripts/tests/compose-hub-env.test.sh` | exit 0 — 5 checks, 0 failed |
| Sintaxe | `bash -n` nos 3 arquivos | limpo |

Teardown provado nos modos executados: em todo run (inclusive os RED) o trap
removeu o temp — `ls -d /tmp/pe2e-run.*` vazio ao fim das rodadas — e o
consumo por run config-only foi de **2,9M**, removido na limpeza. Disco do
host antes/depois sem mudança (`/tmp` 2,4G livres, raiz 32G livres).

## Modo real-up: opt-in NÃO executado nesta rodada

`E2E_REAL_UP=1` está implementado (up do projeto descartável com teto nomeado
`E2E_PROVISION_UP_TIMEOUT` default 900s; saúde do nginx por
`Host: anime.localhost`, do hub e do anideck pelo healthcheck declarado, teto
`E2E_PROVISION_HEALTH_TIMEOUT` default 300s por serviço; `down -v` garantido
no trap com auditoria de containers do projeto), mas **não foi executado**:
exige build/pull de seis imagens (hub, anideck, player, translator com modelo
Argos, gluetun, transmission) num host a 90% de disco, e o custo/tempo não
coube nesta rodada com teardown provado. Nenhuma cobertura de up é alegada —
o que está provado é o pré-up completo (renders + binds + config) e o
teardown do temp nos modos config-only, inclusive em falha. Sem a flag, a
lane declara no output que parou no config-only.

## Concerns

- O modo default chama `scripts/warp-register.py` (rede para a API do
  Cloudflare) — sem rede ele falha nomeando `vpn/warp.conf` e o relatório
  aponta `E2E_NO_VPN=1` como o modo offline documentado.
- O parse de binds usa `docker compose config --format json` (Compose ≥2;
  aqui v5.8.1) — num Compose antigo o passo falha nomeando a si mesmo, sem
  passar em silêncio.
- As portas são efêmeras sondadas e liberadas antes do config (mesmo desenho
  do journey) — uma corrida teórica entre a sonda e o uso é aceita no modo
  config-only; no real-up ela apareceria como falha nomeada do `up`.
- `ANIME_DIR` default (`~/projects/AniDeck`, o do setup) só é interpolado no
  `.env` para o `config` — nenhum build acontece no modo provado.
- Nada de push/merge/publish/deploy; `setup.sh`, nervature e imagens
  `hub-executor:*` intocados (`git diff --stat` só nos paths do contrato).

## Fix round 1 (review)

1. Critical: `TMPDIR`/`E2E_PROVISION_TMP` sem recusa para `/opt/stacks`/`anime2` — `mktemp` escreveria ali antes do teardown. Validar o pai resolvido antes de criar o temp.
2. Important: lane deriva `LAN_DOMAIN_SUFFIX` do projeto descartável; o contrato (espelhar o engine) exige `""` explícito.
3. Important: parser de binds só imprime a contagem observada; pinar a lista esperada (17 binds com tipos) e falhar nomeando divergência.

## Fix round 1 — o que mudou e o medido

1. **Guarda do pai do temp (Critical).** O pai efetivo (`E2E_PROVISION_TMP`,
   senão `TMPDIR`, senão `/tmp`) é canonicalizado com `realpath -m` (fallback
   `os.path.realpath`) e recusado com exit 2 se resolvido para `/opt/stacks`
   ou qualquer nível abaixo — antes de qualquer `mktemp`, disco ou cópia. O
   contrato cobre os três caminhos (`E2E_PROVISION_TMP=/opt/stacks/anime2`,
   via `..`, e `TMPDIR=/opt/stacks/anime2`), todos exit 2 nomeando a recusa e
   com a contagem de `pe2e-run.*` em `/opt/stacks/anime2` inalterada
   (antes/depois iguais). RED pré-fix medido sem tocar produção: com o pai
   sendo um symlink em `/tmp` apontando para um alvo de teste, a lane antiga
   criava o temp sob ele e saía 0 — a guarda nova fecha essa classe (o
   `realpath -m` resolve o symlink antes de testar o prefixo).
2. **`LAN_DOMAIN_SUFFIX=""` explícito.** A derivação a partir do projeto
   descartável saiu; o render lan-domain recebe o sufixo vazio, como o
   engine. As asserções existentes foram ajustadas para os nomes exatos sem
   sufixo (`anime.e2e.local`, `player.e2e.local`) — o bloco explícito
   `anime2.*` do template continua legítimo e não é confundido com sufixo.
3. **Binds pinados.** A lista esperada exata (path relativo ao run + tipo +
   multiplicidade entre services — `media`×4, `downloads`×3, resto ×1;
   `stack/vpn` soma o 17º bruto com VPN) é comparada por igualdade de
   `Counter` com o fileset resolvido: faltando, extra ou tipo errado reprova
   nomeando o path (`DIVERGE ...`). O contrato prova a divergência das duas
   formas: removendo `proxy.json` da cópia da lane e removendo o volume
   `proxy.json` do `docker-compose.hub.yml` numa cópia de teste do repo
   (lane da cópia reprova nomeando `DIVERGE faltando stack/proxy.json`).

Medido nesta rodada (nada de up real):

| Prova | Comando | Resultado |
|---|---|---|
| RED pré-fix (sonda symlink em `/tmp`) | lane antiga com pai via symlink | exit 0 criando temp sob o pai (guarda ausente) |
| GREEN default (warp+netns) | `bash scripts/e2e-provision.sh` | **exit 0 — checks=32 failed=0 binds=17** |
| GREEN sem VPN | `E2E_NO_VPN=1 bash scripts/e2e-provision.sh` | **exit 0 — checks=28 failed=0 binds=16** |
| RED bind (artefato) | `E2E_NO_VPN=1 E2E_PROVISION_SIMULATE_MISSING=proxy.json ...` | exit 1 — `DIVERGE faltando stack/proxy.json (file) esperado x1 observado x0` |
| RED bind (fileset) | contrato, caso 4c (cópia sem o volume) | exit 1 na lane da cópia — `DIVERGE faltando stack/proxy.json` |
| Contrato | `bash scripts/tests/provision-e2e.test.sh` | **exit 0 — 48 checks, 0 failed** |

Teardown limpo em todas as rodadas (nenhum `/tmp/pe2e-run.*` sobrando);
consumo 2,9M/run. `E2E_REAL_UP=1` segue opt-in não executado.

## Fix round 2 (re-review)

1. Guarda do pai ok na lane, mas o próprio teste de contrato cria cópia sob `${TMPDIR}` sem validar (`scripts/tests/provision-e2e.test.sh:61-83`) — com TMPDIR em /opt/stacks/anime2 o teste escreve lá. Aplicar a mesma guarda no teste e cobrir pai via symlink e pai inexistente.
2. Binds pinados: extras com mesmo path/tipo (multiplicidade maior, ex. `media` 5x em vez de 4) são ignorados (`scripts/e2e-provision.sh:493-502`) — comparar multiconjuntos path+tipo.

## Fix round 2 — o que mudou e o medido

1. **Guarda compartilhada no teste.** A canonicalização/recusa do pai do temp
   saiu da lane para `scripts/e2e-provision-guard.sh` (só funções:
   `pe2e_canonical_tmp_parent`, `pe2e_tmp_parent_is_forbidden`), consumida
   via `source` pela lane **e** pelo teste — uma lógica só, sem duplicar. O
   teste aplica a guarda ao próprio `${TMPDIR:-/tmp}` antes de qualquer
   `mktemp`: com `TMPDIR` proibido sai 2 nomeando `RECUSADO` sem criar cópia
   (provado por recursão contando `pe2e-contract-copy.*` em
   `/opt/stacks/anime2` antes/depois). Casos novos na lane: pai via symlink
   (componente existente linkando para `/opt/stacks/anime2`, com sufixo
   inexistente) e pai inexistente sob `/opt/stacks/anime2` — ambos exit 2
   nomeando a recusa, com nada criado no destino proibido (o inexistente
   continua inexistente).
2. **Binds como multiconjunto.** A comparação agora é por `(path, tipo)` com
   contagens esperado×observado: faltando, extra, tipo errado e
   multiplicidade maior/menor reprovam nomeando path e contagens
   (`DIVERGE multiplicidade maior media (dir) esperado x4 observado x5`).
   RED pré-fix medido antes do fix: fileset de teste com `media` montado 5×
   passava na lane antiga com exit 0 (binds=17 brutos) — o extra de mesmo
   path/tipo era ignorado pela varredura antiga.

Medido nesta rodada (nada de up real):

| Prova | Comando | Resultado |
|---|---|---|
| RED pré-fix multiplicidade | cópia com mount `media` extra no hub, lane antiga | exit 0 — checks=28 failed=0 binds=17 (bug: extra ignorado) |
| GREEN default (warp+netns) | `bash scripts/e2e-provision.sh` | **exit 0 — checks=32 failed=0 binds=17** |
| GREEN sem VPN | `E2E_NO_VPN=1 bash scripts/e2e-provision.sh` | **exit 0 — checks=28 failed=0 binds=16** |
| RED multiplicidade maior | contrato, caso 4d (`media`×5 na cópia) | exit 1 — `DIVERGE multiplicidade maior media (dir) esperado x4 observado x5` |
| RED multiplicidade menor | contrato, caso 4e (`media`×3 na cópia) | exit 1 — `DIVERGE multiplicidade menor media (dir) esperado x4 observado x3` |
| Contrato | `bash scripts/tests/provision-e2e.test.sh` | **exit 0 — 56 checks, 0 failed** |

Teardown limpo em todas as rodadas (nenhum `pe2e-run.*`, `pe2e-contract-copy.*`
ou `pe2e-linkcase.*` sobrando, nem em `/opt/stacks/anime2`).
`E2E_REAL_UP=1` segue opt-in não executado.
