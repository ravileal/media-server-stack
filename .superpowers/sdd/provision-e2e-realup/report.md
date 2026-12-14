# Report — provision-e2e-realup (branch `feat/provision-e2e-realup`, base `6f3177c`)

Lane E2E de provisionamento virou gate executado: o modo `provision` do
`scripts/ci-local.sh` roda o flavor `anideck` com `E2E_REAL_UP=1` por padrão
(plex/jellyfin seguem opt-in explícito por `E2E_REAL_UP=1`). A lane mede o
disco pré-up, sobe o projeto descartável, espera a saúde nomeada de cada
serviço com deadline e cauda de log na falha, e sempre derruba o projeto com
asserção de teardown (zero containers + portas livres), salvo `E2E_KEEP=1`.

## O que mudou

- `scripts/ci-local.sh`: `run_provision` decide `real_up=1` para `anideck` e
  `real_up=0` para `plex`/`jellyfin` quando `E2E_REAL_UP` não vem setado;
  repassa `E2E_FLAVOR`, `E2E_KEEP`, `E2E_PROVISION_KEEP`,
  `E2E_WARP_CONF_FIXTURE`, `E2E_PROVISION_TMP`, `E2E_PROVISION_UP_MIN_DISK_KB`
  e `E2E_PROVISION_HEALTH_TIMEOUT` para dentro do `as_ci` (uid 1001).
- `scripts/e2e-provision.sh`:
  - guarda de disco pré-up em `E2E_PROVISION_UP_MIN_DISK_KB` (default
    10485760 KiB = 10 GiB): mede o filesystem do temp/workdir e aborta nomeada
    antes do `up`, sem criar container;
  - saúde nomeada por serviço, cada sonda com deadline próprio
    (`E2E_PROVISION_HEALTH_TIMEOUT`, default 180 s): nginx na porta, hub
    `/health` via nginx (`Host: hub.localhost`), anideck `200` na raiz via
    nginx (`Host: anime.localhost`), transmission `/transmission/web/` via
    nginx (`Host: transmission.localhost`), vpn pelo healthcheck do gluetun;
    timeout/falha nomeia o serviço e imprime as últimas 60 linhas do log dele
    no stderr; falha do `up -d` lista os serviços fora do ar e imprime o log;
  - teardown único (`teardown_project`) usado no caminho normal e no trap:
    `docker compose down -v --remove-orphans`, assert de zero containers do
    projeto e portas alocadas livres; `E2E_KEEP=1` escapa explicitamente
    (não derruba, preserva o temp e loga o comando de down manual);
  - `hub-data/backups` nasce pré-criado `0777`: o hub roda como root e criava
    o diretório root-owned, o que impedia o `rm -rf` do temp pelo uid 1001
    (achado na primeira execução real: o run passou 47/0 mas o cleanup
    deixou 2 backups e virou exit 1).
- `scripts/tests/provision-e2e.test.sh`: cobre estáticos novos, disco
  insuficiente nomeado sem container, caminho real-up com stubs de docker/curl
  (sem container real) provando saúde nomeada + teardown assertado + falha de
  up nomeando hub + cauda de log + teardown em falha, skip de teardown com
  `E2E_KEEP=1`, pré-criação `0777` de `hub-data/backups`, e o gate do
  `ci-local provision` (anideck real-up default; plex/jellyfin opt-in).
- `TODO.md`: seção PERU1 atualizada.

## Medido nesta rodada

| Prova | Comando | Resultado |
|---|---|---|
| Contrato provision-e2e (GREEN) | `TMPDIR=/var/tmp bash scripts/tests/provision-e2e.test.sh` | **exit 0 — 178 checks, 0 failed** |
| Contrato provision-yaml | `bash scripts/tests/provision-yaml.test.sh` | **exit 0 — 67 checks, 0 failed** |
| RED do contrato contra a base (`6f3177c` lane/ci-local) | mesma suíte numa cópia com scripts da base | **exit 1 — 178 checks, 28 failed** (exatamente os checks novos de gate/disco/saúde/teardown/KEEP) |
| Gate real (1ª execução) | `E2E_PROVISION_TMP=/var/tmp bash scripts/ci-local.sh provision` | **exit 1** — 47/0 no gate, mas cleanup falhou por backups root-owned do hub |
| Gate real (2ª execução, após fix) | `E2E_PROVISION_TMP=/var/tmp bash scripts/ci-local.sh provision` | **exit 0 — 47 checks, 0 failed, binds=14, modo=real-up, 47 s** |
| `bash -n` / `git diff --check` | lane, ci-local, teste | limpos |

### Gate real anideck (2ª execução, uid 1001)

- Comando: `E2E_PROVISION_TMP=/var/tmp bash scripts/ci-local.sh provision`;
  `E2E_FLAVOR` default `anideck`, `real-up 1`; projeto descartável
  `pe2e-1797266241-2099574-11617`.
- WARP: **registro real** via rede (`registering a WARP identity` /
  `vpn/warp.conf written`; fixture não usada); não houve pull de imagem (as
  cinco imagens já estavam locais: `ghcr.io/ravileal/nervature:local`,
  `ghcr.io/ravileal/anideck-api:latest`, `nginx:latest`,
  `lscr.io/linuxserver/transmission:latest`, `qmcgaw/gluetun:latest`).
- Disco: `/var/tmp` com 26.667.544 KiB livres antes e 26.663.244 KiB depois
  (−4.300 KiB ≈ 4,2 MiB líquidos); a lane mediu 26.664.872 KiB livres no
  pré-up (>= piso 10.485.760 KiB) e logou consumo do run de 4,7 M.
- Serviços saudáveis nomeados (todos 200 no endpoint): `nginx` porta 56091
  respondendo; `vpn` gluetun healthcheck healthy; `hub` rota via nginx
  (`Host: hub.localhost`, `/health`) 200; `anideck` raiz via nginx
  (`Host: anime.localhost`, `/`) 200; `transmission` endpoint web via nginx
  (`Host: transmission.localhost`, `/transmission/web/`) 200.
- Teardown: `docker compose down -v --remove-orphans` exit 0; assert de zero
  containers do projeto; portas 44871/56091/58491 livres; temp removido; fora
  da lane, rechecagem confirmou 0 containers do projeto, as três portas
  livres, nenhum `/var/tmp/pe2e-run.*` sobrando e contagem total de containers
  do host 72 antes / 72 depois.

## Estados e transições cobertos pelo contrato

- Config-only (default da lane) nos três flavors: verde sem container.
- Gate anideck default (`ci-local provision`): decide real-up 1; plex/jellyfin
  default 0 e opt-in por env.
- Disco pré-up insuficiente: aborta nomeado antes do up, zero containers do
  projeto, sem resumo de up verde.
- Up real (stub) feliz: disco, up, saúde nomeada dos quatro serviços via
  nginx, teardown chamado com `down -v --remove-orphans`, zero containers,
  portas livres, temp removido.
- Up falho (stub, hub `restarting`): reprova nomeando `hub:restarting`,
  imprime cauda do log do hub, teardown roda mesmo em falha.
- `E2E_KEEP=1`: pula teardown explicitamente (negativa: não chama down nem
  asserta zero containers), preserva temp, loga comando manual, e o
  `hub-data/backups` preservado está `0777`.

## Concerns

- `/tmp` do host está com ~592 MiB livres (tmpfs 97% cheio), abaixo até do
  piso pré-cópia de 1 GiB; a execução real usou `E2E_PROVISION_TMP=/var/tmp`
  (26 GiB livres), repassado pelo `ci-local.sh`. Sem esse override a lane
  aborta nomeada no piso pré-cópia (comportamento esperado).
- `E2E_WARP_CONF_FIXTURE` continua sendo só do contrato (fixture dummy não
  estabelece túnel) — o gate real usa registro WARP real.
- O gate real rodou com imagens locais já presentes; cenário de imagem errada
  no registro é coberto pela falha nomeada do `up`/saúde (stub) e será pego
  quando o ambiente precisar de pull.

## Fix round 1 (review)

1. `E2E_PROVISION_HEALTH_TIMEOUT` aceita qualquer inteiro positivo (`scripts/e2e-provision.sh:135-136,1068-1128`) — valores >180 furam o teto do spec. Rejeitar nomeadamente acima de 180 com caso de contrato.
2. Higiene de escopo: o spec `docs/superpowers/specs/2026-12-13-provision-e2e-realup.md` (doc do gestor que acompanha a frente) entra como artefato documental acompanhante nomeado aqui no report — nenhum código fora dos owners.

## Fix round 1 — o que mudou e o medido

1. **Teto de 180s no timeout de saude.** `scripts/e2e-provision.sh` agora
   valida `E2E_PROVISION_HEALTH_TIMEOUT` na faixa `1..180` antes de qualquer
   temp/up: valor acima de 180 sai `RECUSADO` (exit 2) nomeando o teto de
   180s; o header documenta a faixa e o default 180. RED medido antes do fix:
   `E2E_PROVISION_HEALTH_TIMEOUT=181` em config-only saia 0. Depois do fix:
   `181` sai 2 com `RECUSADO: E2E_PROVISION_HEALTH_TIMEOUT='181' acima do teto
   de 180s (use 1..180)`, sem criar temp/container; `180` (fronteira) segue
   aceito. O contrato ganhou o caso 2d (181 recusado com antes/depois de
   `pe2e-run.*` iguais e sem `RESULTADO`; 180 aceito em config-only) e a
   needle estatica do teto.
2. **Higiene de escopo no report.** Registrado: o arquivo
   `docs/superpowers/specs/2026-12-13-provision-e2e-realup.md` e' artefato
   documental acompanhante do gestor, fora dos owner paths de codigo; ele foi
   preservado intacto (sem apagar, sem reescrever historico) e nenhum codigo
   fora dos owners foi tocado nesta rodada.

Medido nesta rodada de fix (gate real verde anterior nao foi reexecutado,
conforme instrucao; contrato cobre o caso novo):

| Prova | Comando | Resultado |
|---|---|---|
| RED do teto (antes do fix) | `E2E_PROVISION_HEALTH_TIMEOUT=181` config-only | exit 0 (bug reproduzido) |
| Teto 181 (depois do fix) | `E2E_PROVISION_TMP=/var/tmp E2E_NO_VPN=1 E2E_PROVISION_HEALTH_TIMEOUT=181 bash scripts/e2e-provision.sh` | **exit 2** — `RECUSADO ... acima do teto de 180s` |
| Lane config-only (fronteira 180) | `E2E_PROVISION_TMP=/var/tmp E2E_NO_VPN=1 E2E_PROVISION_HEALTH_TIMEOUT=180 bash scripts/e2e-provision.sh` | **exit 0 — checks=33 failed=0 binds=13 modo=config-only** |
| Contrato provision-e2e | `TMPDIR=/var/tmp bash scripts/tests/provision-e2e.test.sh` | **exit 0 — 181 checks, 0 failed** |
| Contrato provision-yaml | `bash scripts/tests/provision-yaml.test.sh` | **exit 0 — 67 checks, 0 failed** |
| `bash -n` / `git diff --check` | lane e teste | limpos |

## Fix round 3 (re-review)

1. Valor numérico enorme pode estourar o limite inteiro do Bash em `[ "$HEALTH_TIMEOUT" -gt 180 ]` e seguir sem recusa nomeada. Comparar sem overflow: normalizar zeros à esquerda, rejeitar por comprimento (>3 dígitos) ou valor seguro ≤999.

## Fix round 3 — o que mudou e o medido

1. **Teto sem overflow.** `scripts/e2e-provision.sh` valida primeiro que
   `E2E_PROVISION_HEALTH_TIMEOUT` e' so' digitos, normaliza zeros a esquerda
   via regex (`^0*(.*)$`; vazio vira `0`) e recusa com exit 2 nomeando o teto
   de 180s antes de qualquer temp/up quando o normalizado e' `0`, tem mais de
   3 digitos (reprova por tamanho) ou, com ate 3 digitos (<=999, seguro), e'
   maior que 180. Nenhuma comparacao aritmetica roda sobre o valor bruto:
   `HEALTH_TIMEOUT` recebe o valor normalizado ao final. RED antes do fix:
   `9999999999999999999999` em config-only emitia `integer expected` e saia
   0. Depois: exit 2 com `RECUSADO ... acima do teto de 180s`, sem temp criado.
2. **Contrato 2d ampliado.** Loop de recusa cobre `181`, o valor gigante
   `9999999999999999999999` e `000181` (exit 2 nomeando teto, sem
   `integer expected`, sem `RESULTADO`, contagem de `pe2e-run.*` inalterada);
   aceites cobrem `180` e `000180` (exit 0 config-only).

| Prova | Comando | Resultado |
|---|---|---|
| RED do overflow (antes do fix) | `E2E_PROVISION_HEALTH_TIMEOUT=9999999999999999999999` config-only | exit 0 com `integer expected` (bug reproduzido) |
| Valor gigante (depois do fix) | `E2E_PROVISION_TMP=/var/tmp E2E_NO_VPN=1 E2E_PROVISION_HEALTH_TIMEOUT=9999999999999999999999 bash scripts/e2e-provision.sh` | **exit 2** — `RECUSADO ... acima do teto de 180s` |
| Lane config-only (`000180` normalizado) | `E2E_PROVISION_TMP=/var/tmp E2E_NO_VPN=1 E2E_PROVISION_HEALTH_TIMEOUT=000180 bash scripts/e2e-provision.sh` | **exit 0 — checks=33 failed=0 binds=13 modo=config-only** |
| Contrato provision-e2e | `TMPDIR=/var/tmp bash scripts/tests/provision-e2e.test.sh` | **exit 0 — 184 checks, 0 failed** |
| Contrato provision-yaml | `bash scripts/tests/provision-yaml.test.sh` | **exit 0 — 67 checks, 0 failed** |
| `bash -n` / `git diff --check` | lane e teste | limpos |
