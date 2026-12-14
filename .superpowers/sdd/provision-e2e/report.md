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
